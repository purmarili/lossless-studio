// Exporting the edit as an animated GIF.
//
// The engines only make videos, so this goes in three steps:
//  1. the engine renders the edit as a small video inside the app (exactly what a video export
//     would show: cuts, speed, colour, text, transitions, frame shape),
//  2. the frames are read back at the GIF's frame rate and packed by [GifFileWriter],
//  3. the file is saved to the gallery.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'editor.dart';
import 'engine.dart';
import 'eta.dart';
import 'gif.dart';
import 'model.dart';
import 'sheets.dart' show exportFileName;
import 'spec.dart';
import 'store.dart';
import 'text_paint.dart';

/// What a GIF export needs to know.
class GifJob {
  final String spec, name;
  final int width, height, fps, durationMs;
  final bool loop;
  const GifJob({
    required this.spec, required this.name, required this.width, required this.height,
    required this.fps, required this.durationMs, required this.loop,
  });
}

/// The job for [p] as a GIF [width] wide.
Future<GifJob> buildGifJob(Project p, {required int width, required int fps, required bool loop}) async {
  final (cw, ch) = p.canvas('original');
  final (w, h) = gifSize(width, cw, ch);
  final (rw, rh) = gifRenderSize(w, h);
  final dir = await Store.tempDir('texts');
  final texts = [for (final t in p.texts) await renderTextPng(t, rw, dir)];
  // A generous bit rate: the video is only read back, its size does not matter. The iPhone's
  // encoder chooses its own (highest) rate.
  final rate = Platform.isIOS ? 0 : recommendedMaxBitrate(rw, rh, hevc: false);
  return GifJob(
    spec: buildSpec(p, rw, rh, texts: texts, original: false, bitrate: rate),
    name: exportFileName(p, 'gif'),
    width: w, height: h, fps: fps, durationMs: p.durationMs, loop: loop,
  );
}

Future<void> exportGif(EditorScreenState ed, {required int width, required int fps, required bool loop}) async {
  final job = await buildGifJob(ed.project, width: width, fps: fps, loop: loop);
  if (!ed.mounted) return;
  await showDialog<void>(
    context: ed.context,
    barrierDismissible: false,
    builder: (_) => GifExportDialog(job: job),
  );
}

/// Result of [GifExport.run].
class GifResult {
  final String uri; // in the gallery
  final int frames, bytes;
  const GifResult(this.uri, this.frames, this.bytes);
}

class GifCancelled implements Exception {}

/// Runs the three steps. [onProgress] gets 0..1 over all of them, and whether the engine had
/// to start the video again (iPhone, when the app left the screen).
class GifExport {
  final GifJob job;
  final void Function(double progress, {bool restarted}) onProgress;
  /// Called with the finished file before it is saved to the gallery (for the tests).
  final void Function(String path)? onFile;
  bool _cancelled = false;
  Completer<String>? _videoDone;
  GifFileWriter? _writer;

  // Shares of the progress bar: rendering the video, choosing colours, packing frames.
  static const _video = 0.45, _palette = 0.05;
  static const _samples = 24;

  GifExport(this.job, this.onProgress, {this.onFile});

  Future<void> cancel() async {
    _cancelled = true;
    final video = _videoDone;
    if (video != null && !video.isCompleted) {
      video.completeError(GifCancelled());
      await Engine.cancelExport();
    }
  }

  Future<GifResult> run() async {
    String? gifPath;
    try {
      final video = await _renderVideo();
      _check();
      final dir = await Store.tempDir('gif');
      for (final old in Directory(dir).listSync()) {
        try {
          old.deleteSync(recursive: true);
        } catch (_) {}
      }
      gifPath = '$dir/${job.name}';
      final (frames, bytes) = await _pack(video, gifPath);
      _check();
      onFile?.call(gifPath);
      final uri = await Engine.saveImage(Uri.file(gifPath).toString(), job.name);
      onProgress(1);
      await Engine.exportEnd(finished: true);
      return GifResult(uri, frames, bytes);
    } on GifCancelled {
      await _writer?.close();
      await Engine.exportEnd();
      rethrow;
    } catch (e) {
      await _writer?.close();
      await Engine.exportEnd(error: _message(e));
      rethrow;
    } finally {
      // On Android the gallery has its own copy; on the iPhone the file backs Play and Share
      // until the next export clears the folder.
      if (gifPath != null && !Platform.isIOS) {
        try {
          File(gifPath).deleteSync();
        } catch (_) {}
      }
    }
  }

  void _check() {
    if (_cancelled) throw GifCancelled();
  }

  static String _message(Object e) => e is StateError ? e.message : '$e';

  /// Step 1. Returns the video's URI.
  Future<String> _renderVideo() {
    final done = _videoDone = Completer<String>();
    late final StreamSubscription sub;
    sub = Engine.events.listen((e) {
      switch (e['type']) {
        case 'exportProgress':
          onProgress((e['progress'] as num).toDouble() * _video, restarted: e['restarted'] == true);
        case 'exportDone':
          if (!done.isCompleted) done.complete(e['uri'] as String);
        case 'exportError':
          if (!done.isCompleted) done.completeError(StateError((e['message'] as String?) ?? 'Export failed'));
      }
    });
    Engine.export(job.spec, job.name.replaceAll(RegExp(r'\.gif$'), '.mp4'), toFile: true).catchError((Object e) {
      if (!done.isCompleted) done.completeError(e);
    });
    return done.future.whenComplete(sub.cancel);
  }

  /// A frame of the video. Reading can fail for a moment (the iPhone, while the app is off
  /// the screen), so it is tried a few times.
  Future<Uint8List> _frame(String video, int index) async {
    final t = gifFrameTimeMs(index, job.fps, job.durationMs);
    for (var attempt = 0;; attempt++) {
      _check();
      try {
        return await Engine.frame(video, t, job.width, job.height);
      } catch (_) {
        if (attempt >= 4) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      }
    }
  }

  /// Steps 2: colours from sample frames, then every frame. Returns (frames stored, bytes).
  Future<(int, int)> _pack(String video, String path) async {
    final n = gifFrameCount(job.durationMs, job.fps);
    final writer = _writer = await GifFileWriter.open(path, job.width, job.height, loopForever: job.loop);
    try {
      final samples = math.min(n, _samples);
      for (var i = 0; i < samples; i++) {
        // Spread over the whole video, so every scene has a say in the palette.
        final index = samples == n ? i : ((i + 0.5) * n / samples).floor();
        await writer.addSample(await _frame(video, index));
        _note(_video + _palette * (i + 1) / samples);
      }
      for (var i = 0; i < n; i++) {
        await writer.addFrame(await _frame(video, i), gifDelayCs(i, job.fps));
        _note(_video + _palette + (1 - _video - _palette) * (i + 1) / n * 0.99);
      }
      _check();
      final result = await writer.finish();
      _writer = null;
      return result;
    } finally {
      await Engine.frameClose();
    }
  }

  var _noted = -1;
  void _note(double p) {
    onProgress(p);
    final percent = (p * 100).floor();
    if (percent != _noted) {
      _noted = percent;
      Engine.exportNote(p).catchError((_) {});
    }
  }
}

class GifExportDialog extends StatefulWidget {
  final GifJob job;
  const GifExportDialog({super.key, required this.job});
  @override
  State<GifExportDialog> createState() => _GifExportDialogState();
}

class _GifExportDialogState extends State<GifExportDialog> {
  double _progress = 0;
  GifResult? _result;
  String? _error;
  bool _restarted = false;
  late final GifExport _export;
  final _watch = Stopwatch()..start();
  final _eta = Eta();
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _result == null && _error == null) setState(() {});
    });
    _export = GifExport(widget.job, (p, {bool restarted = false}) {
      if (!mounted) return;
      setState(() {
        _progress = p;
        if (restarted) _restarted = true;
        _eta.add(_watch.elapsedMilliseconds, p);
      });
    });
    _export.run().then((r) {
      if (mounted) setState(() => _result = r);
    }).catchError((Object e) {
      if (mounted && e is! GifCancelled) setState(() => _error = e is StateError ? e.message : '$e');
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = _result;
    final secs = _watch.elapsed.inSeconds;
    final left = _eta.remainingSeconds(_watch.elapsedMilliseconds);
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(_error != null
            ? 'Export failed'
            : (r != null ? (Platform.isIOS ? 'Saved to Photos' : 'Saved to your gallery') : 'Making the GIF…')),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (_error != null)
            Text(_error!, key: const ValueKey('gif-error'))
          else if (r != null) ...[
            Row(children: [
              const Icon(Icons.check_circle, color: Colors.greenAccent),
              const SizedBox(width: 8),
              Expanded(child: Text(widget.job.name, style: const TextStyle(fontSize: 13))),
            ]),
            const SizedBox(height: 8),
            Text(
              '${widget.job.width}×${widget.job.height} · ${formatBytes(r.bytes)} · '
              '${widget.job.loop ? 'repeats forever' : 'plays once'}',
              key: const ValueKey('gif-done'),
              style: const TextStyle(color: Colors.white70),
            ),
          ] else ...[
            LinearProgressIndicator(value: _progress > 0 ? _progress : null),
            const SizedBox(height: 10),
            Text(
              '${(_progress * 100).round()}%  ·  ${clock(secs)} elapsed'
              '${left == null ? '' : '  ·  about ${clock(left)} left'}',
              key: const ValueKey('export-progress'),
              style: const TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 4),
            Text(
              Platform.isIOS
                  ? 'Keep the app open until this finishes. The screen stays on.'
                  : 'You can leave the app while this finishes.',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
            if (_restarted) ...[
              const SizedBox(height: 8),
              const Text(
                'The export was interrupted when the app left the screen, so it started again from the beginning.',
                style: TextStyle(color: Colors.orangeAccent, fontSize: 12),
              ),
            ],
          ],
        ]),
        actions: [
          if (r == null && _error == null)
            TextButton(
              onPressed: () {
                _export.cancel();
                Navigator.pop(context);
              },
              child: const Text('Cancel'),
            ),
          if (r != null) ...[
            TextButton(
              onPressed: () => Engine.open(r.uri, mime: 'image/gif').catchError((Object e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No app on this phone can open a GIF')));
                }
              }),
              child: const Text('Open'),
            ),
            TextButton(onPressed: () => Engine.share(r.uri, mime: 'image/gif'), child: const Text('Share')),
          ],
          if (r != null || _error != null) FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
        ],
      ),
    );
  }
}
