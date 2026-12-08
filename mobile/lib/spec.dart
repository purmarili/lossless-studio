// Turns a Project into the engine's JSON description (read by EditGraph.kt on Android and
// Spec.swift on iOS). All timing is worked out here, on the shared output timeline, so both
// engines only follow instructions and the preview always matches the export.

import 'dart:convert';
import 'dart:math' as math;

import 'model.dart';

/// Piecewise-linear gain curve sampled from [gain] at [times] (output ms), clipped to [a, b].
List<List<num>> _curve(double Function(int t) gain, Iterable<int> times, int a, int b) {
  final ts = <int>{a, b, for (final t in times) if (t > a && t < b) t}.toList()..sort();
  return [for (final t in ts) [t, double.parse(gain(t).toStringAsFixed(4))]];
}

/// 0..1 ramp: 0 before [from], 1 after [to].
double _ramp(int t, int from, int to) => to <= from ? (t >= to ? 1 : 0) : ((t - from) / (to - from)).clamp(0.0, 1.0);

/// Volume factor of a fade in over [fi] ms from [start] and a fade out over [fo] ms up to [end].
/// No fade means full volume right up to the edge (a zero-length ramp must not count as a fade).
double _fades(int t, int start, int end, int fi, int fo) =>
    math.min(fi <= 0 ? 1.0 : _ramp(t, start, start + fi), fo <= 0 ? 1.0 : 1 - _ramp(t, end - fo, end));

/// [bitrate]: video bits per second for a re-encoded export (0 = the engine's own choice).
String buildSpec(Project p, int w, int h,
    {List<Map<String, dynamic>> texts = const [], bool original = false, int bitrate = 0}) {
  final segs = p.segments;
  final starts = p.starts();
  final total = p.durationMs;
  final layered = p.hasTransitions;

  // Voice-over ranges, for ducking music.
  final voices = [for (final a in p.audios) if (a.isVoice) (a.startMs, a.endMs(total))];
  double duckAt(int t) {
    var g = 1.0;
    for (final (s, e) in voices) {
      const ramp = 250;
      if (t > s - ramp && t < e + ramp) {
        final inside = math.min(_ramp(t, s - ramp, s), 1 - _ramp(t, e, e + ramp));
        g = math.min(g, 1 - 0.75 * inside);
      }
    }
    return g;
  }

  final segments = <Map<String, dynamic>>[];
  final transitions = <Map<String, dynamic>>[];
  final blacks = <Map<String, dynamic>>[];
  final zooms = <Map<String, dynamic>>[];

  for (var i = 0; i < segs.length; i++) {
    final s = segs[i];
    final start = starts[i], end = start + s.lengthMs;
    final layer = layered ? i % 2 : 0;
    final tIn = p.transitionAfter(i - 1), tOut = p.transitionAfter(i);

    // Sound: volume, clip fades, and a crossfade wherever a transition overlaps.
    // A time-lapse plays without its own sound; music and voice-overs are separate items.
    final vol = (s.muted || s.isTimelapse) ? 0.0 : s.volume;
    final fi = math.max(s.audioFadeInMs, tIn), fo = math.max(s.audioFadeOutMs, tOut);
    final gain = _curve((t) => vol * _fades(t, start, end, fi, fo),
        [start + fi, end - fo], start, end);

    segments.add({
      'uri': s.media.uri, 'image': s.isImage, 'in': s.inMs, 'out': s.outMs, 'media': s.media.durationMs,
      'start': start, 'layer': layer, 'speed': s.speed, 'volume': vol, 'muted': s.muted, 'gain': gain,
      'brightness': s.brightness, 'contrast': s.contrast, 'saturation': s.saturation, 'warmth': s.warmth,
      'rotate': s.rotate, 'flip': s.flip, 'fill': s.fill, 'bg': (!s.fill && p.background == 'blur') ? 'blur' : 'black',
      'blur': s.blur, 'sharpen': s.sharpen, 'vignette': s.vignette, ...pixelSpec(s.pixels, w, h), 'fx': s.fx, 'fxAmount': s.fxAmount, 'denoise': s.denoise, 'stab': s.stab,
      'view360': s.view360?.toJson(),
    });

    if (s.fadeInMs > 0) blacks.add({'start': start, 'end': start + math.min(s.fadeInMs, s.lengthMs), 'from': 1.0, 'to': 0.0, 'white': false});
    if (s.fadeOutMs > 0) blacks.add({'start': end - math.min(s.fadeOutMs, s.lengthMs), 'end': end, 'from': 0.0, 'to': 1.0, 'white': false});
    if (!s.zoom.isNone) zooms.add({'start': start, 'end': end, ...s.zoom.toJson()});

    if (tOut > 0) {
      final ts = starts[i + 1], te = ts + tOut;
      transitions.add({'start': ts, 'end': te, 'type': s.transition, 'from': layer});
      if (s.transition == 'black' || s.transition == 'white') {
        final mid = ts + tOut ~/ 2, white = s.transition == 'white';
        blacks.add({'start': ts, 'end': mid, 'from': 0.0, 'to': 1.0, 'white': white});
        blacks.add({'start': mid, 'end': te, 'from': 1.0, 'to': 0.0, 'white': white});
      }
    }
  }

  // Overlays: sized here in output pixels.
  final overlays = <Map<String, dynamic>>[];
  for (final o in p.overlays) {
    if (o.startMs >= total) continue;
    final len = math.min(o.lengthMs, total - o.startMs);
    var ow = (o.size * w / 2).round() * 2;
    var oh = (ow / o.aspect / 2).round() * 2;
    ow = math.max(2, ow);
    oh = math.max(2, oh);
    overlays.add({
      'uri': o.media.uri, 'image': o.isImage, 'start': o.startMs, 'in': o.inMs, 'out': o.inMs + len,
      'media': o.media.durationMs, 'x': o.x, 'y': o.y, 'w': ow, 'h': oh, 'opacity': o.opacity,
      'volume': o.muted ? 0.0 : o.volume,
    });
  }

  // Audio items, expanded into pieces (looping music repeats) with their volume curves.
  final audios = <Map<String, dynamic>>[];
  for (final a in p.audios) {
    final end = a.endMs(total);
    if (end <= a.startMs || a.media.durationMs <= 0) continue;
    final piece = math.min(a.pieceMs, math.max(1, a.media.durationMs - a.inMs));
    final fi = a.fadeInMs, fo = a.fadeOutMs;
    double gainAt(int t) =>
        a.volume * _fades(t, a.startMs, end, fi, fo) * (a.duck ? duckAt(t) : 1);
    final edges = [a.startMs + fi, end - fo, for (final (s, e) in voices) ...[s - 250, s, e, e + 250]];
    final pieces = <Map<String, dynamic>>[];
    for (var at = a.startMs; at < end; at += piece) {
      final len = math.min(piece, end - at);
      pieces.add({'start': at, 'in': a.inMs, 'out': a.inMs + len, 'gain': _curve(gainAt, edges, at, at + len)});
      if (!a.loop) break;
    }
    audios.add({'uri': a.media.uri, 'media': a.media.durationMs, 'pieces': pieces, 'denoise': a.denoise});
  }

  return jsonEncode({
    'w': w, 'h': h, 'original': original, 'duration': total, 'bitrate': bitrate,
    'segments': segments, 'transitions': transitions, 'blacks': blacks, 'zooms': zooms,
    'overlays': overlays, 'audios': audios, 'texts': texts,
  });
}

/// Engine overlay spec for a rendered text PNG (see text_paint.dart).
Map<String, dynamic> textSpec(TextItem t, String png, double widthFrac) => {
      'png': png, 'start': t.startMs, 'end': t.endMs, 'x': t.x, 'y': t.y, 'wf': widthFrac,
      'animIn': t.animIn, 'animOut': t.animOut, 'animMs': t.animMs,
    };

/// How a pixelated clip is sent to the engines: the grid for the output frame.
Map<String, dynamic> pixelSpec(int pixels, int w, int h) {
  if (pixels <= 0) return const {'pixCols': 0, 'pixRows': 0};
  final (cols, rows) = pixelGrid(pixels, w, h);
  return {'pixCols': cols, 'pixRows': rows};
}
