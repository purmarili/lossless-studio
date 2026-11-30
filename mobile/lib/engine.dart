// Bridge to the native video engine (Android: Media3, see android/.../Engine.kt).

import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';

import 'model.dart';

class Engine {
  static const _m = MethodChannel('lossless_studio/engine');
  static const _e = EventChannel('lossless_studio/events');

  static final Stream<Map<String, dynamic>> events =
      _e.receiveBroadcastStream().map((e) => Map<String, dynamic>.from(e as Map)).asBroadcastStream();

  static Future<List<MediaInfo>> pickMedia() async {
    final r = await _m.invokeMethod<List>('pickMedia');
    return [for (final m in r ?? const []) MediaInfo.fromMap(m as Map)];
  }

  static Future<MediaInfo?> pickAudio() async {
    final r = await _m.invokeMethod<List>('pickAudio');
    return (r == null || r.isEmpty) ? null : MediaInfo.fromMap(r.first as Map);
  }

  /// iOS copies picked media into the app; this removes copies no project uses any more.
  static Future<void> cleanupMedia(Iterable<String> keep) =>
      _m.invokeMethod('cleanupMedia', {'keep': keep.toList()});

  static Future<MediaInfo> probe(String uri) async =>
      MediaInfo.fromMap((await _m.invokeMethod<Map>('probe', {'uri': uri}))!);

  static Future<List<Uint8List?>> thumbnails(String uri, bool image, List<int> timesMs,
      {int maxWidth = 160, int maxHeight = 160}) async {
    final r = await _m.invokeMethod<List>('thumbnails',
        {'uri': uri, 'image': image, 'timesMs': timesMs, 'maxWidth': maxWidth, 'maxHeight': maxHeight});
    return [for (final b in r ?? const []) b as Uint8List?];
  }

  /// The exact frame at [timeMs] of a clip, as a photo clip.
  static Future<MediaInfo> freezeFrame(String uri, int timeMs) async =>
      MediaInfo.fromMap((await _m.invokeMethod<Map>('freezeFrame', {'uri': uri, 'timeMs': timeMs}))!);

  /// Shake analysis of a clip: {zoom, t[], x[], y[]}. Progress arrives as 'stabProgress' events.
  static Future<Map<String, dynamic>> stabilize(String uri) async =>
      (jsonDecode((await _m.invokeMethod<String>('stabilize', {'uri': uri}))!) as Map).cast<String, dynamic>();

  /// A backwards copy of [inMs, outMs] (picture only). Progress arrives as 'reverseProgress' events.
  static Future<MediaInfo> reverse(String uri, int inMs, int outMs) async =>
      MediaInfo.fromMap((await _m.invokeMethod<Map>('reverse', {'uri': uri, 'inMs': inMs, 'outMs': outMs}))!);

  // Auto captions ---------------------------------------------------------------------------------
  static Future<bool> captionModelReady(String model) async =>
      (await _m.invokeMethod<bool>('captions.hasModel', {'model': model})) ?? false;
  static Future<bool> downloadCaptionModel(String model) async =>
      (await _m.invokeMethod<bool>('captions.download', {'model': model})) ?? false;

  /// Returns JSON [{start, end, text}] on the output timeline.
  static Future<String> transcribe(List<Map<String, dynamic>> sources, String model, String language) async =>
      (await _m.invokeMethod<String>('captions.run', {'sources': jsonEncode(sources), 'model': model, 'language': language}))!;
  static Future<void> cancelCaptions() => _m.invokeMethod('captions.cancel');

  // Voice-over ----------------------------------------------------------------------------------
  static Future<bool> voicePermission() async => (await _m.invokeMethod<bool>('voice.permission')) ?? false;
  static Future<void> voiceStart() => _m.invokeMethod('voice.start');
  static Future<MediaInfo?> voiceStop() async {
    final r = await _m.invokeMethod<Map>('voice.stop');
    return r == null ? null : MediaInfo.fromMap(r);
  }

  static Future<void> voiceCancel() => _m.invokeMethod('voice.cancel');
  static Future<void> previewVolume(double v) => _m.invokeMethod('preview.volume', {'volume': v});

  // Preview -------------------------------------------------------------------------------------
  static Future<int> previewTexture() async => (await _m.invokeMethod<int>('preview.texture'))!;
  static Future<void> previewSet(String spec, int w, int h, int positionMs, {bool play = false}) =>
      _m.invokeMethod('preview.set', {'project': spec, 'w': w, 'h': h, 'positionMs': positionMs, 'play': play});
  static Future<void> play() => _m.invokeMethod('preview.play');
  static Future<void> pause() => _m.invokeMethod('preview.pause');
  static Future<void> seek(int ms) => _m.invokeMethod('preview.seek', {'ms': ms});
  static Future<void> scrubbing(bool on) => _m.invokeMethod('preview.scrubbing', {'on': on});

  // Export ----------------------------------------------------------------------------------------
  /// Returns ('copy' | 'smart_trim' | 'encode', reason).
  static Future<(String, String)> plan(String spec) async {
    final r = (await _m.invokeMethod<Map>('plan', {'project': spec}))!;
    return (r['mode'] as String, (r['reason'] ?? '') as String);
  }

  static Future<void> export(String spec, String name) =>
      _m.invokeMethod('export', {'project': spec, 'name': name});
  static Future<void> cancelExport() => _m.invokeMethod('cancelExport');
  static Future<void> share(String uri) => _m.invokeMethod('share', {'uri': uri});
  static Future<void> open(String uri) => _m.invokeMethod('open', {'uri': uri});
}

/// Filmstrip thumbnails, cached by clip and time (rounded to [stepMs]).
class Thumbs {
  static final _cache = <String, Uint8List?>{};
  static final _pending = <String, Future<void>>{};
  static const stepMs = 500;

  static String key(String uri, int ms) => '$uri@${(ms ~/ stepMs) * stepMs}';
  static Uint8List? get(String uri, int ms) => _cache[key(uri, ms)];
  static bool has(String uri, int ms) => _cache.containsKey(key(uri, ms));

  /// Loads any missing thumbnails for [timesMs]; completes when they are cached.
  static Future<void> load(String uri, bool image, List<int> timesMs) {
    final missing = <int>{
      for (final t in timesMs)
        if (!_cache.containsKey(key(uri, t))) (image ? 0 : (t ~/ stepMs) * stepMs)
    }.toList();
    if (missing.isEmpty) return Future.value();
    final batchKey = '$uri#${missing.join(',')}';
    return _pending[batchKey] ??= () async {
      try {
        final r = await Engine.thumbnails(uri, image, missing);
        for (var i = 0; i < missing.length; i++) {
          _cache[key(uri, missing[i])] = i < r.length ? r[i] : null;
        }
        if (image) {
          for (final t in timesMs) {
            _cache[key(uri, t)] = r.isEmpty ? null : r.first;
          }
        }
      } catch (_) {
        for (final t in missing) {
          _cache[key(uri, t)] = null;
        }
      } finally {
        _pending.remove(batchKey);
      }
    }();
  }
}
