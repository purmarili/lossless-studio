// The edit: clips on the main track, picture-in-picture overlays, text, and audio.
// Times are milliseconds. JSON stays backwards compatible: every new field is optional.

import 'dart:convert';
import 'dart:math' as math;

import 'gif.dart' show gifRates;

int _id = DateTime.now().microsecondsSinceEpoch;
String newId() => (_id++).toRadixString(36);

double _d(Object? v, [double def = 0]) => (v as num?)?.toDouble() ?? def;
int _i(Object? v, [int def = 0]) => (v as num?)?.toInt() ?? def;

class MediaInfo {
  final String uri, name, kind; // kind: video | image | audio
  final int durationMs, width, height, rotation;
  final bool hasAudio, hdr;
  final String? videoMime, audioMime;
  final double fps;
  final int bitrate; // bits per second, 0 when unknown

  MediaInfo({
    required this.uri,
    required this.name,
    required this.kind,
    this.durationMs = 0,
    this.width = 0,
    this.height = 0,
    this.rotation = 0,
    this.hasAudio = false,
    this.hdr = false,
    this.videoMime,
    this.audioMime,
    this.fps = 30,
    this.bitrate = 0,
  });

  bool get isImage => kind == 'image';

  factory MediaInfo.fromMap(Map m) => MediaInfo(
        uri: m['uri'] as String,
        name: (m['name'] ?? 'media') as String,
        kind: (m['kind'] ?? 'video') as String,
        durationMs: _i(m['durationMs']),
        width: _i(m['width']),
        height: _i(m['height']),
        rotation: _i(m['rotation']),
        hasAudio: m['hasAudio'] == true,
        hdr: m['hdr'] == true,
        videoMime: m['videoMime'] as String?,
        audioMime: m['audioMime'] as String?,
        fps: _d(m['fps'], 30),
        bitrate: _i(m['bitrate']),
      );

  Map<String, dynamic> toJson() => {
        'uri': uri, 'name': name, 'kind': kind, 'durationMs': durationMs,
        'width': width, 'height': height, 'rotation': rotation, 'hasAudio': hasAudio,
        'hdr': hdr, 'videoMime': videoMime, 'audioMime': audioMime, 'fps': fps, 'bitrate': bitrate,
      };
}

const photoDefaultMs = 3000;
const minClipMs = 100;

/// Zoom / pan over a clip ("Ken Burns"); a static one is a crop. Scale >= 1, pan -1..1 of the
/// room the zoom leaves (0 = centred).
class Zoom {
  double s0, x0, y0, s1, x1, y1;
  Zoom({this.s0 = 1, this.x0 = 0, this.y0 = 0, this.s1 = 1, this.x1 = 0, this.y1 = 0});
  bool get isNone => s0 == 1 && s1 == 1 && x0 == 0 && y0 == 0 && x1 == 0 && y1 == 0;
  Map<String, dynamic> toJson() => {'s0': s0, 'x0': x0, 'y0': y0, 's1': s1, 'x1': x1, 'y1': y1};
  factory Zoom.fromJson(Map m) => Zoom(
      s0: _d(m['s0'], 1), x0: _d(m['x0']), y0: _d(m['y0']), s1: _d(m['s1'], 1), x1: _d(m['x1']), y1: _d(m['y1']));
}

/// How a 360° (equirectangular) clip becomes a normal picture, like the desktop app's reframe:
/// where to look (yaw left/right, pitch up/down, roll tilt), how wide, or a tiny planet.
class View360 {
  String mode; // flat | wide | planet
  double yaw, pitch, roll, fov; // degrees
  View360({this.mode = 'flat', this.yaw = 0, this.pitch = 0, this.roll = 0, this.fov = 100});
  Map<String, dynamic> toJson() => {'mode': mode, 'yaw': yaw, 'pitch': pitch, 'roll': roll, 'fov': fov};
  factory View360.fromJson(Map m) => View360(
      mode: (m['mode'] as String?) ?? 'flat', yaw: _d(m['yaw']), pitch: _d(m['pitch']), roll: _d(m['roll']),
      fov: _d(m['fov'], 100));
}

const view360Modes = <String, String>{'flat': 'Normal view', 'wide': 'Wide (fisheye look)', 'planet': 'Tiny planet'};

const transitionNames = <String, String>{
  'none': 'None', 'crossfade': 'Dissolve', 'black': 'Fade to black', 'white': 'Flash',
  'slideLeft': 'Slide left', 'slideRight': 'Slide right', 'slideUp': 'Slide up', 'zoom': 'Zoom',
};

/// Colour presets for the Adjust tool: brightness, contrast, saturation, warmth.
const looks = <String, List<double>>{
  'none': [0, 0, 0, 0],
  'vivid': [0.02, 0.12, 0.35, 0.05],
  'warm': [0.02, 0.05, 0.1, 0.5],
  'cool': [0, 0.05, 0, -0.5],
  'film': [0.03, -0.1, -0.25, 0.25],
  'bw': [0, 0.15, -1, 0],
  'noir': [-0.05, 0.4, -1, 0],
  'fade': [0.08, -0.25, -0.3, 0],
  'punch': [0, 0.3, 0.2, 0],
};
const lookNames = <String, String>{
  'none': 'Original', 'vivid': 'Vivid', 'warm': 'Warm', 'cool': 'Cool', 'film': 'Film',
  'bw': 'B&W', 'noir': 'Noir', 'fade': 'Faded', 'punch': 'Punch',
};

/// Styles: one per clip, drawn by the engines (FxEffect in Effects.kt, Compositor.swift).
const styles = <String, String>{
  'none': 'Original', 'glitch': 'Glitch', 'vhs': 'VHS', 'grain': 'Film grain', 'poster': 'Poster',
  'sketch': 'Sketch', 'negative': 'Negative', 'mirror': 'Mirror',
};

/// Styles that have no strength to set.
const stylesWithoutAmount = {'none', 'negative', 'mirror'};

/// Pixelate: the whole picture is made of this many pixels (1 = one colour, 4 = 2 x 2 ...).
const maxPixels = 65536;
const pixelPresets = [1, 4, 8, 16, 32, 64, 128, 256, 1024, 4096];

/// The grid (columns, rows) for a picture of [n] pixels in a [w] x [h] frame: the split of n
/// into columns x rows whose pixels are closest to square. A number that cannot be split well
/// (7 = 7 x 1) gives strips. The desktop app uses the same rule (pixel_grid in project.py).
(int, int) pixelGrid(int n, int w, int h) {
  n = n.clamp(1, maxPixels).toInt();
  w = math.max(1, w);
  h = math.max(1, h);
  for (; n >= 1; n--) {
    (int, int)? best;
    var bestErr = double.infinity;
    for (var cols = 1; cols <= n; cols++) {
      if (n % cols != 0) continue;
      final rows = n ~/ cols;
      if (cols > w || rows > h) continue;
      final err = math.log((w / cols) / (h / rows)).abs();
      // On a tie: more columns for a wide picture, more rows for a tall one.
      if (err < bestErr - 1e-9 || ((err - bestErr).abs() <= 1e-9 && w >= h)) {
        best = (cols, rows);
        bestErr = err;
      }
    }
    if (best != null) return best;
  }
  return (1, 1);
}

/// Clip speeds. Above [timelapseSpeed] a clip is a time-lapse: its own sound is left out (it would
/// only be noise), and music and voice-overs keep their normal speed over the shortened picture.
const minSpeed = 0.25, maxSpeed = 200.0, timelapseSpeed = 8.0;

/// The shortest a clip may get on the timeline when it is sped up (ms).
const minSpedUpMs = 200;

class Segment {
  String id;
  MediaInfo media;
  int inMs, outMs; // source range (photos: 0..duration)
  double speed = 1, volume = 1;
  bool muted = false;
  double brightness = 0, contrast = 0, saturation = 0, warmth = 0; // -1..1
  String look = 'none';
  int rotate = 0; // clockwise degrees
  bool flip = false;
  bool fill = false; // crop to fill the frame instead of bars
  double blur = 0, sharpen = 0, vignette = 0; // 0..1
  int pixels = 0; // pixelate: the picture is made of this many pixels (see pixelGrid), 0 = off
  String fx = 'none'; // style, see [styles]
  double fxAmount = 0.5; // 0..1, how strong the style is
  double denoise = 0; // speech noise reduction 0..1
  Map<String, dynamic>? stab; // shake correction from Engine.stabilize ({zoom, t, x, y})
  View360? view360; // set when a 360° clip is shown as a normal picture
  int fadeInMs = 0, fadeOutMs = 0; // picture from / to black
  int audioFadeInMs = 0, audioFadeOutMs = 0;
  Zoom zoom = Zoom();
  String transition = 'none'; // into the next clip
  int transitionMs = 500;
  Map<String, dynamic>? reversedFrom; // {media, in, out} when this clip is a reversed copy

  Segment(this.media, {String? id, int? inMs, int? outMs})
      : id = id ?? newId(),
        inMs = inMs ?? 0,
        outMs = outMs ?? (media.isImage ? photoDefaultMs : media.durationMs);

  bool get isImage => media.isImage;
  bool get isReversed => reversedFrom != null;
  bool get isTimelapse => !isImage && speed > timelapseSpeed + 1e-6;

  /// The highest speed that still leaves [minSpedUpMs] of this clip on the timeline.
  double get speedLimit => math.max(1.0, math.min(maxSpeed, (outMs - inMs) / minSpedUpMs));
  int get lengthMs => isImage ? outMs - inMs : ((outMs - inMs) / speed).round();
  int get maxOutMs => isImage ? 60000 : media.durationMs;
  bool get hasLook => brightness != 0 || contrast != 0 || saturation != 0 || warmth != 0;
  bool get hasEffects =>
      flip || blur > 0 || sharpen > 0 || vignette > 0 || pixels > 0 || fx != 'none' || fadeInMs > 0 || fadeOutMs > 0 || !zoom.isNone || stab != null || view360 != null;

  /// A 360° clip (equirectangular: twice as wide as it is high).
  bool get is360 => !isImage && media.height > 0 && (media.width / media.height - 2).abs() < 0.02;

  /// Source time for a time inside this segment (0..lengthMs).
  int srcAt(int localMs) => isImage ? inMs + localMs : inMs + (localMs * speed).round();

  /// Display size after the clip's own rotation.
  (int, int) get displaySize {
    final v = view360;
    if (v != null) {
      // About the detail the camera really has, at most 4K (as the desktop app).
      final lens = math.max(media.width, media.height) / 4;
      if (v.mode == 'planet') {
        final sz = lens.clamp(720, 2160).round() ~/ 2 * 2;
        return (sz, sz);
      }
      final h = (lens * 0.75).clamp(720, 2160).round() ~/ 2 * 2;
      return ((h * 16 / 9).round() ~/ 2 * 2, h);
    }
    final swap = rotate % 180 != 0;
    return swap ? (media.height, media.width) : (media.width, media.height);
  }

  void applyLook(String name) {
    final v = looks[name] ?? looks['none']!;
    look = name;
    brightness = v[0];
    contrast = v[1];
    saturation = v[2];
    warmth = v[3];
  }

  Segment clone({bool sameId = false}) => Segment.fromJson(toJson())..id = sameId ? id : newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'media': media.toJson(), 'in': inMs, 'out': outMs, 'speed': speed,
        'volume': volume, 'muted': muted, 'brightness': brightness, 'contrast': contrast,
        'saturation': saturation, 'warmth': warmth, 'look': look, 'rotate': rotate, 'flip': flip,
        'fill': fill, 'blur': blur, 'sharpen': sharpen, 'vignette': vignette, 'pixels': pixels, 'fx': fx, 'fxAmount': fxAmount, 'denoise': denoise, 'stab': stab,
        'view360': view360?.toJson(), 'fadeIn': fadeInMs, 'fadeOut': fadeOutMs, 'audioFadeIn': audioFadeInMs, 'audioFadeOut': audioFadeOutMs,
        'zoom': zoom.toJson(), 'transition': transition, 'transitionMs': transitionMs,
        'reversedFrom': reversedFrom,
      };

  factory Segment.fromJson(Map m) => Segment(MediaInfo.fromMap(m['media'] as Map),
      id: m['id'] as String?, inMs: _i(m['in']), outMs: _i(m['out']))
    ..speed = _d(m['speed'], 1).clamp(minSpeed, maxSpeed).toDouble()
    ..volume = _d(m['volume'], 1)
    ..muted = m['muted'] == true
    ..brightness = _d(m['brightness'])
    ..contrast = _d(m['contrast'])
    ..saturation = _d(m['saturation'])
    ..warmth = _d(m['warmth'])
    ..look = (m['look'] as String?) ?? 'none'
    ..rotate = _i(m['rotate'])
    ..flip = m['flip'] == true
    ..fill = m['fill'] == true
    ..blur = _d(m['blur'])
    ..sharpen = _d(m['sharpen'])
    ..vignette = _d(m['vignette'])
    ..pixels = _i(m['pixels']).clamp(0, maxPixels).toInt()
    ..fx = styles.containsKey(m['fx']) ? m['fx'] as String : 'none'
    ..fxAmount = _d(m['fxAmount'], 0.5).clamp(0.0, 1.0).toDouble()
    ..denoise = _d(m['denoise'])
    ..stab = (m['stab'] as Map?)?.cast<String, dynamic>()
    ..view360 = m['view360'] is Map ? View360.fromJson(m['view360'] as Map) : null
    ..fadeInMs = _i(m['fadeIn'])
    ..fadeOutMs = _i(m['fadeOut'])
    ..audioFadeInMs = _i(m['audioFadeIn'])
    ..audioFadeOutMs = _i(m['audioFadeOut'])
    ..zoom = m['zoom'] is Map ? Zoom.fromJson(m['zoom'] as Map) : Zoom()
    ..transition = (m['transition'] as String?) ?? 'none'
    ..transitionMs = _i(m['transitionMs'], 500)
    ..reversedFrom = (m['reversedFrom'] as Map?)?.cast<String, dynamic>();
}

/// Picture-in-picture: a video or photo layered over the main track.
class OverlayItem {
  String id;
  MediaInfo media;
  int startMs, inMs, outMs;
  double x = 0.5, y = 0.5; // centre, fraction of the frame
  double size = 0.45; // width, fraction of the frame width
  double opacity = 1, volume = 1;
  bool muted = false;

  OverlayItem(this.media, {required this.startMs, String? id, int? inMs, int? outMs})
      : id = id ?? newId(),
        inMs = inMs ?? 0,
        outMs = outMs ?? (media.isImage ? photoDefaultMs : media.durationMs);

  bool get isImage => media.isImage;
  int get lengthMs => outMs - inMs;
  int get endMs => startMs + lengthMs;
  int get maxOutMs => isImage ? 60000 : media.durationMs;

  /// Display aspect (width / height) of the overlay media.
  double get aspect {
    final swap = media.rotation % 180 != 0;
    final w = swap ? media.height : media.width, h = swap ? media.width : media.height;
    return (w > 0 && h > 0) ? w / h : 16 / 9;
  }

  OverlayItem clone() => OverlayItem.fromJson(toJson())..id = newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'media': media.toJson(), 'start': startMs, 'in': inMs, 'out': outMs,
        'x': x, 'y': y, 'size': size, 'opacity': opacity, 'volume': volume, 'muted': muted,
      };

  factory OverlayItem.fromJson(Map m) => OverlayItem(MediaInfo.fromMap(m['media'] as Map),
      id: m['id'] as String?, startMs: _i(m['start']), inMs: _i(m['in']), outMs: _i(m['out']))
    ..x = _d(m['x'], 0.5)
    ..y = _d(m['y'], 0.5)
    ..size = _d(m['size'], 0.45)
    ..opacity = _d(m['opacity'], 1)
    ..volume = _d(m['volume'], 1)
    ..muted = m['muted'] == true;
}

/// Music or a voice-over on the audio track.
class AudioItem {
  String id;
  MediaInfo media;
  String kind; // music | voice
  int startMs, inMs, outMs;
  double volume;
  int fadeInMs = 0, fadeOutMs = 0;
  bool loop;
  bool duck = false; // lower this (music) while a voice-over plays
  double denoise = 0;

  AudioItem(this.media, {required this.kind, this.startMs = 0, String? id, int? inMs, int? outMs, double? volume, bool? loop})
      : id = id ?? newId(),
        inMs = inMs ?? 0,
        outMs = outMs ?? media.durationMs,
        volume = volume ?? (kind == 'music' ? 0.8 : 1),
        loop = loop ?? kind == 'music';

  bool get isVoice => kind == 'voice';
  int get pieceMs => math.max(1, outMs - inMs);

  /// Where it ends on the timeline (looping music runs to the end of the video).
  int endMs(int projectMs) => loop ? projectMs : math.min(projectMs, startMs + pieceMs);

  AudioItem clone() => AudioItem.fromJson(toJson())..id = newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'media': media.toJson(), 'kind': kind, 'start': startMs, 'in': inMs, 'out': outMs,
        'volume': volume, 'fadeIn': fadeInMs, 'fadeOut': fadeOutMs, 'loop': loop, 'duck': duck, 'denoise': denoise,
      };

  factory AudioItem.fromJson(Map m) => AudioItem(MediaInfo.fromMap(m['media'] as Map),
      kind: (m['kind'] as String?) ?? 'music', id: m['id'] as String?, startMs: _i(m['start']),
      inMs: _i(m['in']), outMs: m['out'] == null ? null : _i(m['out']),
      volume: _d(m['volume'], 0.8), loop: m['loop'] == true)
    ..fadeInMs = _i(m['fadeIn'])
    ..fadeOutMs = _i(m['fadeOut'])
    ..duck = m['duck'] == true
    ..denoise = _d(m['denoise']);
}

const textStyles = ['outline', 'plain', 'box', 'banner', 'neon'];
const textColors = [
  0xFFFFFFFF, 0xFF000000, 0xFFFFD60A, 0xFFFF453A, 0xFF32D74B, 0xFF0A84FF, 0xFFBF5AF2, 0xFFFF9F0A,
];
const textAnimations = <String, String>{
  'none': 'None', 'fade': 'Fade', 'pop': 'Pop', 'slideUp': 'Slide up', 'slideDown': 'Slide down',
  'slideLeft': 'Slide left', 'slideRight': 'Slide right', 'zoom': 'Zoom',
};

class TextItem {
  String id;
  String text;
  int startMs, endMs;
  double x = 0.5, y = 0.8; // centre, fraction of the frame
  double size = 0.07; // font size, fraction of frame width
  int color = 0xFFFFFFFF;
  String style = 'outline';
  bool bold = true;
  String animIn = 'none', animOut = 'none';
  int animMs = 400;
  bool isCaption = false; // made by auto captions (replaced when captions are made again)

  TextItem(this.text, {required this.startMs, required this.endMs, String? id}) : id = id ?? newId();

  TextItem clone() => TextItem.fromJson(toJson())..id = newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'text': text, 'start': startMs, 'end': endMs, 'x': x, 'y': y,
        'size': size, 'color': color, 'style': style, 'bold': bold,
        'animIn': animIn, 'animOut': animOut, 'animMs': animMs, 'caption': isCaption,
      };

  factory TextItem.fromJson(Map m) => TextItem(m['text'] as String,
      id: m['id'] as String?, startMs: _i(m['start']), endMs: _i(m['end']))
    ..x = _d(m['x'], 0.5)
    ..y = _d(m['y'], 0.8)
    ..size = _d(m['size'], 0.07)
    ..color = _i(m['color'], 0xFFFFFFFF)
    ..style = (m['style'] as String?) ?? 'outline'
    ..bold = m['bold'] != false
    ..animIn = (m['animIn'] as String?) ?? 'none'
    ..animOut = (m['animOut'] as String?) ?? 'none'
    ..animMs = _i(m['animMs'], 400)
    ..isCaption = m['caption'] == true;
}

/// How an animated text looks at [timeMs]: opacity, scale and offset (fractions of the frame).
({double opacity, double scale, double dx, double dy}) textAnimAt(TextItem t, int timeMs) {
  var opacity = 1.0, scale = 1.0, dx = 0.0, dy = 0.0;
  final len = math.max(1, t.endMs - t.startMs);
  final d = math.min(t.animMs, len ~/ 2).toDouble();
  void apply(String kind, double p /* 0 = hidden .. 1 = shown */) {
    final e = 1 - math.pow(1 - p.clamp(0.0, 1.0), 3).toDouble(); // ease out
    switch (kind) {
      case 'fade':
        opacity *= e;
      case 'pop':
        opacity *= math.min(1, p * 3);
        scale *= p >= 1 ? 1 : 0.4 + 0.6 * e + 0.12 * math.sin(math.pi * e);
      case 'zoom':
        opacity *= e;
        scale *= 1.6 - 0.6 * e;
      case 'slideUp':
        opacity *= e;
        dy += 0.12 * (1 - e);
      case 'slideDown':
        opacity *= e;
        dy -= 0.12 * (1 - e);
      case 'slideLeft':
        opacity *= e;
        dx += 0.15 * (1 - e);
      case 'slideRight':
        opacity *= e;
        dx -= 0.15 * (1 - e);
    }
  }

  if (d > 0) {
    if (t.animIn != 'none') apply(t.animIn, (timeMs - t.startMs) / d);
    if (t.animOut != 'none') apply(t.animOut, (t.endMs - timeMs) / d);
  }
  return (opacity: opacity, scale: scale, dx: dx, dy: dy);
}

/// Frame shapes offered in the Canvas tool: name -> width / height (null = like the first clip).
const aspects = <String, double?>{
  'original': null, '9:16': 9 / 16, '16:9': 16 / 9, '1:1': 1, '4:5': 4 / 5, '3:4': 3 / 4,
};
const resolutions = <String, int?>{'original': null, '2160': 2160, '1080': 1080, '720': 720};

class Project {
  String id;
  String name;
  DateTime updated;
  List<Segment> segments = [];
  List<OverlayItem> overlays = [];
  List<TextItem> texts = [];
  List<AudioItem> audios = [];
  String aspect = 'original';
  String resolution = 'original';
  String background = 'black'; // black | blur (behind clips that don't fill the frame)
  String quality = 'auto'; // export quality, see [qualities]
  double customMbps = 0; // video bit rate for quality 'custom' (0 = not chosen yet)
  String format = 'video'; // what the last export made: video | gif
  int gifWidth = 480; // see gif.dart
  int gifFps = 15;
  bool gifLoop = true; // repeat forever, or play once

  Project({String? id, required this.name, DateTime? updated})
      : id = id ?? newId(),
        updated = updated ?? DateTime.now();

  /// Overlap with the next clip (the transition), clamped to half of either clip.
  int transitionAfter(int i) {
    if (i < 0 || i >= segments.length - 1) return 0;
    final s = segments[i];
    if (s.transition == 'none') return 0;
    return math.min(s.transitionMs, math.min(s.lengthMs, segments[i + 1].lengthMs) ~/ 2);
  }

  bool get hasTransitions => [for (var i = 0; i < segments.length - 1; i++) transitionAfter(i)].any((t) => t > 0);

  List<int> starts() {
    final out = <int>[];
    var t = 0;
    for (var i = 0; i < segments.length; i++) {
      out.add(t);
      t += segments[i].lengthMs - transitionAfter(i);
    }
    return out;
  }

  int get durationMs {
    if (segments.isEmpty) return 0;
    return starts().last + segments.last.lengthMs;
  }

  int startOf(int index) => index <= 0 ? 0 : starts()[math.min(index, segments.length - 1)];

  /// The segment under [ms] and the time inside it.
  (int, int) locate(int ms) {
    final st = starts();
    for (var i = 0; i < segments.length; i++) {
      final end = st[i] + segments[i].lengthMs - transitionAfter(i);
      if (ms < end || i == segments.length - 1) return (i, (ms - st[i]).clamp(0, segments[i].lengthMs));
    }
    return (-1, 0);
  }

  (int, int) get baseSize {
    for (final s in segments) {
      final (w, h) = s.displaySize;
      if (w > 0 && h > 0 && !s.isImage) return (w, h);
    }
    for (final s in segments) {
      final (w, h) = s.displaySize;
      if (w > 0 && h > 0) {
        final k = 1920 / math.max(w, h); // photos only: a 1080p-class frame
        return ((w * k).round(), (h * k).round());
      }
    }
    return (1080, 1920);
  }

  /// Output frame size for [res] (defaults to the project's setting). Even numbers.
  (int, int) canvas([String? res]) {
    final (bw, bh) = baseSize;
    final r = resolutions[res ?? resolution];
    final ar = aspects[aspect];
    if (ar == null && r == null) return (bw & ~1, bh & ~1);
    final ratio = ar ?? bw / bh;
    final short = r ?? math.min(bw, bh);
    int even(double v) => (v / 2).round() * 2;
    return ratio < 1 ? (even(short.toDouble()), even(short / ratio)) : (even(short * ratio), even(short.toDouble()));
  }

  Map<String, dynamic> toJson() => {
        'version': 2, 'id': id, 'name': name, 'updated': updated.toIso8601String(),
        'segments': segments.map((s) => s.toJson()).toList(),
        'overlays': overlays.map((o) => o.toJson()).toList(),
        'texts': texts.map((t) => t.toJson()).toList(),
        'audios': audios.map((a) => a.toJson()).toList(),
        'aspect': aspect, 'resolution': resolution, 'background': background,
        'quality': quality, 'customMbps': customMbps,
        'format': format, 'gifWidth': gifWidth, 'gifFps': gifFps, 'gifLoop': gifLoop,
      };

  factory Project.fromJson(Map m) {
    final p = Project(
        id: m['id'] as String, name: m['name'] as String, updated: DateTime.tryParse(m['updated'] as String? ?? ''))
      ..segments = [for (final s in (m['segments'] as List? ?? [])) Segment.fromJson(s as Map)]
      ..overlays = [for (final o in (m['overlays'] as List? ?? [])) OverlayItem.fromJson(o as Map)]
      ..texts = [for (final t in (m['texts'] as List? ?? [])) TextItem.fromJson(t as Map)]
      ..audios = [for (final a in (m['audios'] as List? ?? [])) AudioItem.fromJson(a as Map)]
      ..aspect = (m['aspect'] as String?) ?? 'original'
      ..resolution = (m['resolution'] as String?) ?? 'original'
      ..background = (m['background'] as String?) ?? 'black'
      ..quality = qualities.containsKey(m['quality']) ? m['quality'] as String : 'auto'
      ..customMbps = _d(m['customMbps'])
      ..format = m['format'] == 'gif' ? 'gif' : 'video'
      ..gifWidth = m['gifWidth'] is num && (m['gifWidth'] as num) >= 2 ? (m['gifWidth'] as num).toInt() : 480
      ..gifFps = gifRates.contains(m['gifFps']) ? m['gifFps'] as int : 15
      ..gifLoop = m['gifLoop'] != false;
    final old = m['music']; // version 1 had a single music track
    if (old is Map && p.audios.isEmpty) {
      p.audios.add(AudioItem(MediaInfo.fromMap(old['media'] as Map),
          kind: 'music', inMs: _i(old['in']), volume: _d(old['volume'], 0.8), loop: old['loop'] != false));
    }
    return p;
  }

  String encode() => jsonEncode(toJson());

  /// The edit itself, without the "last saved" time: what undo steps store and compare.
  String content() => jsonEncode(toJson()..remove('updated'));
  Project copy() => Project.fromJson(jsonDecode(encode()) as Map);
}

String formatTime(int ms, {bool tenths = false}) {
  final s = ms ~/ 1000;
  final mm = (s ~/ 60).toString().padLeft(2, '0');
  final ss = (s % 60).toString().padLeft(2, '0');
  return tenths ? '$mm:$ss.${(ms % 1000) ~/ 100}' : '$mm:$ss';
}

// Export size -----------------------------------------------------------------------------------

/// Export quality choices. 'auto' is what the apps always did: the standard rate for the
/// frame size, or the original's rate when that is higher (up to twice the standard).
const qualities = <String, String>{
  'auto': 'Automatic', 'small': 'Smaller file', 'balanced': 'Balanced', 'high': 'High', 'custom': 'Custom',
};

/// The standard rate for a [w] x [h] picture: bits per second at 30 frames a second.
int _standardBitrate(int w, int h, bool hevc) => (w * h * 30 * (hevc ? 0.10 : 0.14)).round();

/// Bits per second the phones use when they re-encode a [w] x [h] video (the same rule as the
/// Android exporter; the iPhone's encoder picks its own rate, which is close to this).
int encodeBitrate(int w, int h, {required bool hevc, int sourceBitrate = 0}) {
  final target = _standardBitrate(w, h, hevc);
  return math.max(target, math.min(sourceBitrate, target * 2)).clamp(2000000, 120000000);
}

/// The recommended upper limit: more than this makes the file bigger without a visible gain.
int recommendedMaxBitrate(int w, int h, {required bool hevc}) =>
    (_standardBitrate(w, h, hevc) * 2).clamp(2000000, 120000000);

/// The highest rate the Custom choice offers.
int customMaxBitrate(int w, int h, {required bool hevc}) =>
    (_standardBitrate(w, h, hevc) * 4).clamp(4000000, 120000000);

/// Video bits per second for an export [quality] (see [qualities]).
int qualityBitrate(String quality, double customMbps, int w, int h, {required bool hevc, int sourceBitrate = 0}) {
  final std = _standardBitrate(w, h, hevc);
  final rate = switch (quality) {
    'small' => std ~/ 2,
    'balanced' => std,
    'high' => std * 2,
    'custom' when customMbps > 0 => (customMbps * 1e6).round(),
    _ => encodeBitrate(w, h, hevc: hevc, sourceBitrate: sourceBitrate),
  };
  return rate.clamp(1000000, 120000000);
}

/// What the exporters look at to choose a format: is it H.265, and the first video's bit rate.
(bool hevc, int sourceBitrate) exportSource(Project p) {
  final videos = [for (final s in p.segments) if (!s.isImage) s];
  final hevc = videos.any((s) => s.media.videoMime == 'video/hevc' || s.media.hdr);
  return (hevc, videos.isEmpty ? 0 : videos.first.media.bitrate);
}

/// Roughly how many bytes the exported file will have. [lossless]: the clips are copied, so
/// the size follows from the originals; otherwise from the video bit rate ([bitrate], or the
/// automatic one when it is not given).
int estimateExportBytes(Project p, int w, int h, {required bool lossless, int? bitrate}) {
  final (hevc, source) = exportSource(p);
  final encoded = (bitrate ?? encodeBitrate(w, h, hevc: hevc, sourceBitrate: source)) + 192000;
  if (!lossless) return (encoded / 8 * p.durationMs / 1000).round();
  var bytes = 0.0;
  for (final s in p.segments) {
    final rate = s.media.bitrate > 0 ? s.media.bitrate + 192000 : encoded;
    bytes += rate / 8 * (s.outMs - s.inMs) / 1000;
  }
  return bytes.round();
}

/// Free space an export of [bytes] needs: the file is written inside the app first and then
/// saved to the gallery, so for a moment it exists twice.
int exportSpaceNeeded(int bytes) => (bytes * 2.1).round();

/// 950 -> "950 bytes", 1500000 -> "1.5 MB", 23400000000 -> "23 GB".
String formatBytes(int bytes) {
  if (bytes < 1000) return '$bytes bytes';
  var v = bytes / 1000;
  for (final unit in const ['KB', 'MB', 'GB']) {
    if (v < 999.5 || unit == 'GB') return '${v < 9.95 ? v.toStringAsFixed(1) : v.round()} $unit';
    v /= 1000;
  }
  return '';
}

// Clips that lie the other way ---------------------------------------------------------------------

/// Video clips that are turned the other way than most of the video: landscape among portrait
/// clips or the reverse. Only what is already known about the files is used (no decoding).
/// Empty when there are fewer than three videos or the mix is fairly even (over 35 %), since
/// then it is probably meant. Photos, square clips and 360° clips are not counted.
List<Segment> turnedOtherWay(List<Segment> segments) {
  final wide = <Segment>[], tall = <Segment>[];
  for (final s in segments) {
    if (s.isImage || s.view360 != null || s.is360) continue;
    final (w, h) = s.displaySize;
    if (w <= 0 || h <= 0) continue;
    final a = w / h;
    if (a > 1.05) wide.add(s);
    if (a < 1 / 1.05) tall.add(s);
  }
  final all = wide.length + tall.length;
  final few = wide.length < tall.length ? wide : tall;
  if (all < 3 || few.isEmpty || wide.length == tall.length || few.length > all * 0.35) return const [];
  return few;
}

// Info ------------------------------------------------------------------------------------------

String _codecName(String? mime) => switch (mime) {
      null || '' => '',
      'video/avc' => 'H.264',
      'video/hevc' => 'H.265 (HEVC)',
      'video/dolby-vision' => 'Dolby Vision',
      'video/prores' => 'ProRes',
      'video/av01' => 'AV1',
      'video/x-vnd.on2.vp9' => 'VP9',
      'audio/mp4a-latm' => 'AAC',
      'audio/mpeg' => 'MP3',
      'audio/opus' => 'Opus',
      'audio/flac' => 'FLAC',
      'audio/raw' || 'audio/lpcm' => 'PCM (uncompressed)',
      _ => mime.split('/').last.toUpperCase(),
    };

String _rate(int bitsPerSecond) => bitsPerSecond >= 1000000
    ? '${(bitsPerSecond / 1e6).toStringAsFixed(bitsPerSecond < 10000000 ? 1 : 0)} Mbit/s'
    : '${(bitsPerSecond / 1000).round()} kbit/s';

/// What the Info sheet shows about a file: (label, value) rows. [details] is what the engine
/// reports now (see Engine.details; may be empty when the file cannot be read any more).
/// [usedMs] is the part of the file that is used and [timelineMs] how long that lasts in the
/// video. Rows that are not known are left out.
List<(String, String)> infoRows(MediaInfo m, Map<String, dynamic> details, {int? usedMs, int? timelineMs, double speed = 1}) {
  int n(String k) => _i(details[k]);
  final rows = <(String, String)>[('Name', m.name)];
  final gif = m.name.toLowerCase().endsWith('.gif') && !m.isImage;
  rows.add(('Type', m.isImage ? 'Photo' : (m.kind == 'audio' ? 'Sound' : (gif ? 'Video (made from a GIF)' : 'Video'))));
  if (m.kind != 'audio' && m.width > 0 && m.height > 0) rows.add(('Resolution', '${m.width} × ${m.height}'));
  if (!m.isImage && m.durationMs > 0) rows.add(('Length', formatTime(m.durationMs, tenths: true)));
  if (timelineMs != null) {
    final part = !m.isImage && usedMs != null && (usedMs - m.durationMs).abs() > 50 ? ' (${formatTime(usedMs, tenths: true)} of the file)' : '';
    final fast = (speed - 1).abs() > 1e-6 ? ' at ${speed.toStringAsFixed(speed < 10 ? 2 : 0).replaceFirst(RegExp(r'\.?0+$'), '')}×' : '';
    rows.add(('In this video', '${formatTime(timelineMs, tenths: true)}$part$fast'));
  }
  if (m.kind == 'video') {
    rows.add(('Frame rate', '${m.fps.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')} fps'));
    final codec = _codecName(m.videoMime);
    if (codec.isNotEmpty) rows.add(('Video format', m.hdr ? '$codec, HDR' : codec));
    if (m.rotation != 0) rows.add(('Recorded rotated', '${m.rotation}°'));
  }
  if (!m.isImage) {
    final codec = _codecName((details['audioMime'] as String?) ?? m.audioMime);
    if (m.hasAudio || m.kind == 'audio') {
      final hz = n('sampleRate'), ch = n('channels');
      rows.add(('Sound', [
        if (codec.isNotEmpty) codec,
        if (hz > 0) '${(hz / 1000).toStringAsFixed(hz % 1000 == 0 ? 0 : 1)} kHz',
        if (ch > 0) (ch == 1 ? 'mono' : (ch == 2 ? 'stereo' : '$ch channels')),
      ].join(', ')));
    } else {
      rows.add(('Sound', 'None'));
    }
    final rate = n('bitrate') > 0 ? n('bitrate') : m.bitrate;
    if (rate > 0) rows.add(('Bit rate', _rate(rate)));
  }
  if (n('size') > 0) rows.add((m.isImage ? 'Size in the app' : 'File size', formatBytes(n('size'))));
  return [for (final r in rows) if (r.$2.isNotEmpty) r];
}
