// Bridge to the native video engine (Android: Media3, see android/.../Engine.kt).

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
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

  /// Imports a file by path, as the pickers do for a picked item (used by the automated tests).
  static Future<MediaInfo> importPath(String path, {bool image = false}) async =>
      MediaInfo.fromMap((await _m.invokeMethod<Map>('importPath', {'path': path, 'image': image}))!);

  static Future<MediaInfo?> pickAudio() async {
    final r = await _m.invokeMethod<List>('pickAudio');
    return (r == null || r.isEmpty) ? null : MediaInfo.fromMap(r.first as Map);
  }

  /// iOS copies picked media into the app; this removes copies no project uses any more.
  static Future<void> cleanupMedia(Iterable<String> keep) =>
      _m.invokeMethod('cleanupMedia', {'keep': keep.toList()});

  static Future<MediaInfo> probe(String uri) async =>
      MediaInfo.fromMap((await _m.invokeMethod<Map>('probe', {'uri': uri}))!);

  /// Everything the phone can tell about a file, as the engine reports it (for the Info sheet):
  /// the [MediaInfo] fields plus size (bytes), sampleRate and channels.
  static Future<Map<String, dynamic>> details(String uri) async =>
      Map<String, dynamic>.from((await _m.invokeMethod<Map>('probe', {'uri': uri}))!);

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

  /// [toFile]: the video is only a step (a GIF is made from it): it is not saved to the gallery,
  /// 'exportDone' carries the file's URI, and the export lasts until [exportEnd].
  static Future<void> export(String spec, String name, {bool toFile = false}) =>
      _m.invokeMethod('export', {'project': spec, 'name': name, 'toFile': toFile});

  /// One frame of a video file as raw RGBA, scaled to [w] x [h].
  static Future<Uint8List> frame(String uri, int timeMs, int w, int h) async =>
      (await _m.invokeMethod<Uint8List>('frame', {'uri': uri, 'timeMs': timeMs, 'w': w, 'h': h}))!;
  static Future<void> frameClose() => _m.invokeMethod('frameClose');

  /// Saves a picture file (a GIF) to the gallery or Photos. Returns what [share] and [open] take.
  static Future<String> saveImage(String uri, String name) async =>
      (await _m.invokeMethod<String>('saveImage', {'uri': uri, 'name': name}))!;

  /// Progress of the part of an export that runs in Dart (shown in Android's notification).
  static Future<void> exportNote(double progress) => _m.invokeMethod('exportNote', {'progress': progress});

  /// Ends an export started with `toFile`: [finished] when it worked, [error] when it failed.
  static Future<void> exportEnd({bool finished = false, String? error}) =>
      _m.invokeMethod('exportEnd', {'finished': finished, 'error': error});

  /// Free storage on the phone in bytes, or -1 when it cannot be told.
  static Future<int> freeBytes() async {
    try {
      final r = await _m.invokeMethod<Map>('storage');
      return (r?['free'] as num?)?.toInt() ?? -1;
    } catch (_) {
      return -1;
    }
  }

  static Future<void> cancelExport() => _m.invokeMethod('cancelExport');
  static Future<void> share(String uri, {String mime = 'video/mp4'}) =>
      _m.invokeMethod('share', {'uri': uri, 'mime': mime});
  static Future<void> open(String uri, {String mime = 'video/mp4'}) =>
      _m.invokeMethod('open', {'uri': uri, 'mime': mime});
}

/// Filmstrip thumbnails, cached by clip and time (rounded to [stepMs]).
class Thumbs {
  static final _cache = <String, Uint8List>{};
  static final _tries = <String, int>{}; // attempts that returned no picture
  static final _loading = <String, Future<void>>{};
  static final _images = <String>{}; // photos have one picture for every time
  static const stepMs = 500;
  static const _maxTries = 4;
  static const _chunk = 4;

  /// Changes whenever new thumbnails arrive, so strips can repaint as they fill in.
  static final ValueNotifier<int> version = ValueNotifier(0);

  static String key(String uri, int ms) => _images.contains(uri) ? '$uri@0' : '$uri@${(ms ~/ stepMs) * stepMs}';
  static Uint8List? get(String uri, int ms) => _cache[key(uri, ms)];

  /// True when there is nothing more to load for this time (loaded, or given up on).
  static bool has(String uri, int ms) {
    final k = key(uri, ms);
    return _cache.containsKey(k) || (_tries[k] ?? 0) >= _maxTries;
  }

  /// Loads any missing thumbnails for [timesMs]; completes when they are cached.
  /// A frame the phone could not decode is tried again a few times before giving up:
  /// decoders are busy while a clip is being added or the preview is starting.
  static Future<void> load(String uri, bool image, List<int> timesMs) {
    if (image) _images.add(uri);
    final want = <int>{for (final t in timesMs) image ? 0 : (t ~/ stepMs) * stepMs};
    final waits = <Future<void>>{};
    final todo = <int>[];
    for (final t in want) {
      final k = key(uri, t);
      if (has(uri, t)) continue;
      final running = _loading[k];
      if (running != null) {
        waits.add(running);
      } else {
        todo.add(t);
      }
    }
    todo.sort();
    for (var i = 0; i < todo.length; i += _chunk) {
      final part = todo.sublist(i, math.min(i + _chunk, todo.length));
      final f = _fetch(uri, image, part);
      for (final t in part) {
        _loading[key(uri, t)] = f;
      }
      waits.add(f);
    }
    return waits.isEmpty ? Future.value() : Future.wait(waits);
  }

  static Future<void> _fetch(String uri, bool image, List<int> times) async {
    var failed = 0;
    try {
      List<Uint8List?> r = const [];
      try {
        r = await Engine.thumbnails(uri, image, times);
      } catch (_) {}
      for (var i = 0; i < times.length; i++) {
        final k = key(uri, times[i]);
        final bytes = i < r.length ? r[i] : null;
        if (bytes != null && bytes.isNotEmpty) {
          _cache[k] = bytes;
          _tries.remove(k);
        } else {
          failed = math.max(failed, _tries[k] = (_tries[k] ?? 0) + 1);
        }
      }
      // Wait a little before these are asked for again.
      if (failed > 0) await Future.delayed(Duration(milliseconds: 300 * failed));
    } finally {
      for (final t in times) {
        _loading.remove(key(uri, t));
      }
      version.value++;
    }
  }
}
