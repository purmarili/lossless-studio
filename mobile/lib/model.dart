// The edit: clips on the main track, text, and music. Times are milliseconds.

import 'dart:convert';
import 'dart:math' as math;

int _id = DateTime.now().microsecondsSinceEpoch;
String newId() => (_id++).toRadixString(36);

class MediaInfo {
  final String uri, name, kind; // kind: video | image | audio
  final int durationMs, width, height, rotation;
  final bool hasAudio, hdr;
  final String? videoMime, audioMime;
  final double fps;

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
  });

  bool get isImage => kind == 'image';

  factory MediaInfo.fromMap(Map m) => MediaInfo(
        uri: m['uri'] as String,
        name: (m['name'] ?? 'media') as String,
        kind: (m['kind'] ?? 'video') as String,
        durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        width: (m['width'] as num?)?.toInt() ?? 0,
        height: (m['height'] as num?)?.toInt() ?? 0,
        rotation: (m['rotation'] as num?)?.toInt() ?? 0,
        hasAudio: m['hasAudio'] == true,
        hdr: m['hdr'] == true,
        videoMime: m['videoMime'] as String?,
        audioMime: m['audioMime'] as String?,
        fps: (m['fps'] as num?)?.toDouble() ?? 30,
      );

  Map<String, dynamic> toJson() => {
        'uri': uri, 'name': name, 'kind': kind, 'durationMs': durationMs,
        'width': width, 'height': height, 'rotation': rotation, 'hasAudio': hasAudio,
        'hdr': hdr, 'videoMime': videoMime, 'audioMime': audioMime, 'fps': fps,
      };
}

const photoDefaultMs = 3000;
const minClipMs = 100;

class Segment {
  String id;
  MediaInfo media;
  int inMs, outMs; // source range (photos: 0..duration)
  double speed = 1, volume = 1;
  bool muted = false;
  double brightness = 0, contrast = 0, saturation = 0, warmth = 0; // -1..1
  int rotate = 0; // clockwise degrees
  bool fill = false; // crop to fill the frame instead of black bars

  Segment(this.media, {String? id, int? inMs, int? outMs})
      : id = id ?? newId(),
        inMs = inMs ?? 0,
        outMs = outMs ?? (media.isImage ? photoDefaultMs : media.durationMs);

  bool get isImage => media.isImage;
  int get lengthMs => isImage ? outMs - inMs : ((outMs - inMs) / speed).round();
  int get maxOutMs => isImage ? 60000 : media.durationMs;
  bool get hasLook => brightness != 0 || contrast != 0 || saturation != 0 || warmth != 0;

  /// Source time for a time inside this segment (0..lengthMs).
  int srcAt(int localMs) => isImage ? inMs + localMs : inMs + (localMs * speed).round();

  /// Display size after the clip's own rotation.
  (int, int) get displaySize {
    final swap = rotate % 180 != 0;
    return swap ? (media.height, media.width) : (media.width, media.height);
  }

  Segment clone({bool sameId = false}) => Segment.fromJson(toJson())..id = sameId ? id : newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'media': media.toJson(), 'in': inMs, 'out': outMs, 'speed': speed,
        'volume': volume, 'muted': muted, 'brightness': brightness, 'contrast': contrast,
        'saturation': saturation, 'warmth': warmth, 'rotate': rotate, 'fill': fill,
      };

  factory Segment.fromJson(Map m) => Segment(MediaInfo.fromMap(m['media'] as Map),
      id: m['id'] as String?, inMs: (m['in'] as num).toInt(), outMs: (m['out'] as num).toInt())
    ..speed = (m['speed'] as num?)?.toDouble() ?? 1
    ..volume = (m['volume'] as num?)?.toDouble() ?? 1
    ..muted = m['muted'] == true
    ..brightness = (m['brightness'] as num?)?.toDouble() ?? 0
    ..contrast = (m['contrast'] as num?)?.toDouble() ?? 0
    ..saturation = (m['saturation'] as num?)?.toDouble() ?? 0
    ..warmth = (m['warmth'] as num?)?.toDouble() ?? 0
    ..rotate = (m['rotate'] as num?)?.toInt() ?? 0
    ..fill = m['fill'] == true;

  /// Engine format (see EditGraph.kt).
  Map<String, dynamic> spec() => {
        'uri': media.uri, 'image': isImage, 'in': inMs, 'out': outMs, 'media': media.durationMs,
        'speed': speed, 'volume': volume, 'muted': muted, 'brightness': brightness,
        'contrast': contrast, 'saturation': saturation, 'warmth': warmth, 'rotate': rotate, 'fill': fill,
      };
}

const textStyles = ['outline', 'plain', 'box', 'banner', 'neon'];
const textColors = [
  0xFFFFFFFF, 0xFF000000, 0xFFFFD60A, 0xFFFF453A, 0xFF32D74B, 0xFF0A84FF, 0xFFBF5AF2, 0xFFFF9F0A,
];

class TextItem {
  String id;
  String text;
  int startMs, endMs;
  double x = 0.5, y = 0.8; // centre, fraction of the frame
  double size = 0.07; // font size, fraction of frame width
  int color = 0xFFFFFFFF;
  String style = 'outline';
  bool bold = true;

  TextItem(this.text, {required this.startMs, required this.endMs, String? id}) : id = id ?? newId();

  TextItem clone() => TextItem.fromJson(toJson())..id = newId();

  Map<String, dynamic> toJson() => {
        'id': id, 'text': text, 'start': startMs, 'end': endMs, 'x': x, 'y': y,
        'size': size, 'color': color, 'style': style, 'bold': bold,
      };

  factory TextItem.fromJson(Map m) => TextItem(m['text'] as String,
      id: m['id'] as String?, startMs: (m['start'] as num).toInt(), endMs: (m['end'] as num).toInt())
    ..x = (m['x'] as num).toDouble()
    ..y = (m['y'] as num).toDouble()
    ..size = (m['size'] as num).toDouble()
    ..color = (m['color'] as num).toInt()
    ..style = m['style'] as String
    ..bold = m['bold'] == true;
}

class Music {
  MediaInfo media;
  int inMs = 0;
  double volume = 0.8;
  bool loop = true;
  Music(this.media);

  Map<String, dynamic> toJson() => {'media': media.toJson(), 'in': inMs, 'volume': volume, 'loop': loop};
  factory Music.fromJson(Map m) => Music(MediaInfo.fromMap(m['media'] as Map))
    ..inMs = (m['in'] as num?)?.toInt() ?? 0
    ..volume = (m['volume'] as num?)?.toDouble() ?? 0.8
    ..loop = m['loop'] != false;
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
  List<TextItem> texts = [];
  Music? music;
  String aspect = 'original';
  String resolution = 'original';

  Project({String? id, required this.name, DateTime? updated})
      : id = id ?? newId(),
        updated = updated ?? DateTime.now();

  int get durationMs => segments.fold(0, (a, s) => a + s.lengthMs);

  int startOf(int index) {
    var t = 0;
    for (var i = 0; i < index; i++) {
      t += segments[i].lengthMs;
    }
    return t;
  }

  /// The segment under [ms] and the time inside it.
  (int, int) locate(int ms) {
    var t = 0;
    for (var i = 0; i < segments.length; i++) {
      final len = segments[i].lengthMs;
      if (ms < t + len || i == segments.length - 1) return (i, (ms - t).clamp(0, len));
      t += len;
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

  bool get isOriginalFrame => aspect == 'original' && resolution == 'original';

  int get musicEndMs {
    final m = music;
    if (m == null) return 0;
    return m.loop ? durationMs : math.min(durationMs, m.media.durationMs - m.inMs);
  }

  Map<String, dynamic> toJson() => {
        'version': 1, 'id': id, 'name': name, 'updated': updated.toIso8601String(),
        'segments': segments.map((s) => s.toJson()).toList(),
        'texts': texts.map((t) => t.toJson()).toList(),
        'music': music?.toJson(), 'aspect': aspect, 'resolution': resolution,
      };

  factory Project.fromJson(Map m) => Project(
      id: m['id'] as String, name: m['name'] as String, updated: DateTime.tryParse(m['updated'] as String? ?? ''))
    ..segments = [for (final s in (m['segments'] as List? ?? [])) Segment.fromJson(s as Map)]
    ..texts = [for (final t in (m['texts'] as List? ?? [])) TextItem.fromJson(t as Map)]
    ..music = m['music'] == null ? null : Music.fromJson(m['music'] as Map)
    ..aspect = (m['aspect'] as String?) ?? 'original'
    ..resolution = (m['resolution'] as String?) ?? 'original';

  String encode() => jsonEncode(toJson());
  Project copy() => Project.fromJson(jsonDecode(encode()) as Map);

  /// Engine format. [texts] are already-rendered PNGs (export only).
  String spec(int w, int h, {List<Map<String, dynamic>> texts = const [], bool original = false}) {
    final m = music;
    final dur = durationMs;
    return jsonEncode({
      'w': w, 'h': h, 'original': original,
      'segments': segments.map((s) => s.spec()).toList(),
      'texts': texts,
      'music': m == null || dur == 0
          ? null
          : {
              'uri': m.media.uri, 'in': m.inMs, 'media': m.media.durationMs,
              'out': m.loop ? m.media.durationMs : math.min(m.media.durationMs, m.inMs + dur),
              'volume': m.volume, 'loop': m.loop,
            },
    });
  }
}

String formatTime(int ms, {bool tenths = false}) {
  final s = ms ~/ 1000;
  final mm = (s ~/ 60).toString().padLeft(2, '0');
  final ss = (s % 60).toString().padLeft(2, '0');
  return tenths ? '$mm:$ss.${(ms % 1000) ~/ 100}' : '$mm:$ss';
}
