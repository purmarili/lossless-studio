// Runs the real native engine on a phone, emulator or simulator:
//
//   flutter test integration_test/engine_test.dart -d <device>
//
// It imports a small video and a photo the way the pickers do, then checks thumbnails (the
// timeline strip), the lossless plan, and real exports. Nothing here needs a person: on the
// iPhone simulator, grant saving to Photos first (see .github/workflows/mobile.yml).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lossless_studio/engine.dart';
import 'package:lossless_studio/gif.dart';
import 'package:lossless_studio/gif_export.dart';
import 'package:lossless_studio/model.dart';
import 'package:lossless_studio/spec.dart';
import 'package:path_provider/path_provider.dart';

import 'fixtures.dart';

bool isJpeg(Uint8List? b) => b != null && b.length > 200 && b[0] == 0xFF && b[1] == 0xD8;

/// Exports [p] and returns the 'exportDone' event; fails on 'exportError' or after 4 minutes.
Future<Map<String, dynamic>> export(Project p, String name, {int bitrate = 0}) async {
  final (w, h) = p.canvas();
  final spec = buildSpec(p, w, h, original: p.aspect == 'original' && p.resolution == 'original', bitrate: bitrate);
  final done = Completer<Map<String, dynamic>>();
  var lastProgress = -1.0;
  final sub = Engine.events.listen((e) {
    if (e['type'] == 'exportProgress') lastProgress = (e['progress'] as num).toDouble();
    if (e['type'] == 'exportDone' && !done.isCompleted) done.complete(e);
    if (e['type'] == 'exportError' && !done.isCompleted) done.completeError('export failed: ${e['message']}');
  });
  try {
    await Engine.export(spec, '$name.mp4');
    return await done.future.timeout(const Duration(minutes: 4),
        onTimeout: () => throw 'export timed out (last progress $lastProgress)');
  } finally {
    await sub.cancel();
  }
}

/// The picture at [ms] of [uri] as RGBA bytes, with its size.
Future<(ByteData, int, int)> pixels(String uri, int ms) async {
  final jpg = (await Engine.thumbnails(uri, false, [ms], maxWidth: 320, maxHeight: 180)).single!;
  if (const bool.fromEnvironment('KEEP_FRAMES')) {
    // For looking at a frame on the computer: flutter test ... --dart-define=KEEP_FRAMES=true
    final b64 = base64Encode(jpg), name = '${uri.split('/').last}_$ms';
    for (var i = 0; i < b64.length; i += 700) {
      // ignore: avoid_print
      print('FRAME $name ${b64.substring(i, math.min(b64.length, i + 700))}');
    }
  }
  final img = (await (await ui.instantiateImageCodec(jpg)).getNextFrame()).image;
  return ((await img.toByteData(format: ui.ImageByteFormat.rawRgba))!, img.width, img.height);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late MediaInfo video, photo;

  setUpAll(() async {
    final dir = await getTemporaryDirectory();
    final v = File('${dir.path}/fx_video.mp4')..writeAsBytesSync(videoBytes);
    final j = File('${dir.path}/fx_photo.jpg')..writeAsBytesSync(photoBytes);
    video = await Engine.importPath(v.path);
    photo = await Engine.importPath(j.path, image: true);
  });

  testWidgets('a video is imported with its real properties', (_) async {
    expect(video.kind, 'video');
    expect(video.width, 320);
    expect(video.height, 180);
    expect(video.durationMs, inInclusiveRange(3800, 4200));
    expect(video.hasAudio, isTrue);
  });

  testWidgets('a photo is imported as a photo', (_) async {
    expect(photo.isImage, isTrue);
    expect(photo.width, 640);
    expect(photo.height, 480);
  });

  testWidgets('every video thumbnail loads, also at the very end and past it', (_) async {
    final times = [0, 500, 1000, 1500, 2000, 2500, 3000, 3500, 3990, 9000];
    final r = await Engine.thumbnails(video.uri, false, times);
    expect(r.length, times.length);
    for (var i = 0; i < r.length; i++) {
      expect(isJpeg(r[i]), isTrue, reason: 'no picture at ${times[i]} ms');
    }
  });

  testWidgets('photo thumbnails load at every time', (_) async {
    final r = await Engine.thumbnails(photo.uri, true, [0, 1500, 2900]);
    expect(r.length, 3);
    for (final b in r) {
      expect(isJpeg(b), isTrue, reason: 'a photo has no thumbnail');
    }
  });

  testWidgets('the timeline strip cache fills for a video and a photo', (_) async {
    final seg = Segment(photo);
    final photoTimes = [for (var t = 0; t < seg.lengthMs; t += 400) seg.srcAt(t)];
    await Thumbs.load(photo.uri, true, photoTimes);
    for (final t in photoTimes) {
      expect(Thumbs.has(photo.uri, t), isTrue);
      expect(isJpeg(Thumbs.get(photo.uri, t)), isTrue, reason: 'photo tile at $t ms is empty');
    }

    final videoTimes = [for (var t = 0; t < video.durationMs; t += 300) t];
    // Overlapping requests, as when the strip is scrolled while it loads.
    await Future.wait([
      Thumbs.load(video.uri, false, videoTimes.sublist(0, 8)),
      Thumbs.load(video.uri, false, videoTimes.sublist(4)),
      Thumbs.load(video.uri, false, videoTimes),
    ]);
    for (final t in videoTimes) {
      expect(isJpeg(Thumbs.get(video.uri, t)), isTrue, reason: 'video tile at $t ms is empty');
    }
  });

  testWidgets('joined untouched clips are exported without re-encoding', (_) async {
    final p = Project(name: 'Lossless')
      ..segments.addAll([Segment(video), Segment(video, inMs: 1000, outMs: 3000)]);
    final (w, h) = p.canvas();
    final (mode, reason) = await Engine.plan(buildSpec(p, w, h, original: true));
    expect(mode, isNot('encode'), reason: 'planned a re-encode: $reason');

    final done = await export(p, 'it_lossless');
    expect(done['how'], anyOf('lossless', 'smart'));
    final out = await Engine.probe(done['uri'] as String);
    expect(out.width, 320);
    expect(out.height, 180);
    expect(out.durationMs, inInclusiveRange(5500, 6500));
  });

  testWidgets('a photo and an adjusted clip are exported re-encoded', (_) async {
    final p = Project(name: 'Encoded')
      ..segments.addAll([Segment(photo), Segment(video)..brightness = 0.3]);
    final (w, h) = p.canvas();
    final (mode, _) = await Engine.plan(buildSpec(p, w, h, original: true));
    expect(mode, 'encode');

    final done = await export(p, 'it_encoded');
    expect(done['how'] as String, startsWith('encoded'));
    final out = await Engine.probe(done['uri'] as String);
    expect(out.durationMs, inInclusiveRange(photoDefaultMs + 3500, photoDefaultMs + 4500));
  });

  testWidgets('a dissolve between two clips is exported', (_) async {
    final p = Project(name: 'Transition')
      ..segments.addAll([
        Segment(video)
          ..transition = 'crossfade'
          ..transitionMs = 500,
        Segment(video),
      ]);
    final done = await export(p, 'it_transition');
    final out = await Engine.probe(done['uri'] as String);
    expect(out.durationMs, inInclusiveRange(7000, 8000)); // 4 s + 4 s - 0.5 s overlap
  });

  testWidgets('a time-lapse is exported at its short length', (_) async {
    // 4 s at 16x is 0.25 s; the normal clip after it must not be shifted or stretched.
    final p = Project(name: 'Timelapse')
      ..segments.addAll([Segment(video)..speed = 16, Segment(video)]);
    expect(p.segments.first.isTimelapse, isTrue);
    final done = await export(p, 'it_timelapse');
    expect(done['how'] as String, startsWith('encoded'));
    final out = await Engine.probe(done['uri'] as String);
    expect(out.durationMs, inInclusiveRange(4000, 4600));

    // On its own, at the highest speed the clip allows (4 s / 0.2 s: about 20x).
    final fast = Segment(video);
    fast.speed = fast.speedLimit;
    expect(fast.speed, closeTo(20, 0.5));
    final alone = await export(Project(name: 'Fast')..segments.add(fast), 'it_timelapse_alone');
    final short = await Engine.probe(alone['uri'] as String);
    expect(short.durationMs, inInclusiveRange(150, 450));
  });

  testWidgets('the preview plays through a time-lapse into the next clip', (_) async {
    final p = Project(name: 'Timelapse preview')
      ..segments.addAll([Segment(video)..speed = 16, Segment(video)]);
    final (w, h) = p.canvas();
    var furthest = 0;
    var rendered = !Platform.isAndroid; // Android plays a time-lapse from a quick render
    String? error;
    final sub = Engine.events.listen((e) {
      if (e['type'] == 'position') furthest = math.max(furthest, (e['ms'] as num).toInt());
      if (e['type'] == 'ended') furthest = math.max(furthest, p.durationMs);
      if (e['type'] == 'error') error = '${e['message']}';
      if (e['type'] == 'proxyReady') rendered = true;
      if (e['type'] == 'proxyFailed') error = 'preview render failed: ${e['message']}';
    });
    try {
      await Engine.previewTexture();
      await Engine.previewSet(buildSpec(p, w, h), w, h, 0, play: true);
      // The time-lapse ends at 0.25 s; well past it means the player got through.
      final until = DateTime.now().add(const Duration(seconds: 30));
      while (furthest < 1500 && error == null && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Engine.pause();
      while (!rendered && error == null && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } finally {
      await sub.cancel();
    }
    expect(error, isNull);
    expect(rendered, isTrue, reason: 'the preview render never finished');
    expect(furthest, greaterThanOrEqualTo(1500), reason: 'the preview stopped at $furthest ms');
  });

  testWidgets('a freeze frame becomes a photo with a thumbnail', (_) async {
    final still = await Engine.freezeFrame(video.uri, 1000);
    expect(still.isImage, isTrue);
    final r = await Engine.thumbnails(still.uri, true, [0]);
    expect(isJpeg(r.single), isTrue);
  });

  testWidgets('a clip can be reversed', (_) async {
    final back = await Engine.reverse(video.uri, 0, 2000);
    expect(back.durationMs, inInclusiveRange(1700, 2300));
    final r = await Engine.thumbnails(back.uri, false, [0, 1000]);
    expect(r.every(isJpeg), isTrue);
  });

  testWidgets('an animated GIF is added as a video clip and exported', (_) async {
    final dir = await getTemporaryDirectory();
    final g = File('${dir.path}/fx_anim.gif')..writeAsBytesSync(gifBytes);
    final gif = await Engine.importPath(g.path, image: true);
    expect(gif.kind, 'video');
    expect(gif.name, 'fx_anim.gif');
    expect(gif.hasAudio, false);
    // 96x64 is enlarged four times: video encoders refuse very small pictures.
    expect((gif.width, gif.height), (384, 256));
    expect(gif.durationMs, inInclusiveRange(1100, 1300));

    final p = Project(name: 'gif')..segments = [Segment(video), Segment(gif)];
    final done = await export(p, 'it_gif');
    final out = await Engine.probe(done['uri'] as String);
    expect(out.durationMs, inInclusiveRange(4900, 5600));
  });

  /// Exports [p] as a GIF and returns the file's bytes and what the export reported.
  Future<(Uint8List, GifResult)> makeGif(Project p, String name,
      {required int width, required int fps, required bool loop}) async {
    final job = await buildGifJob(p, width: width, fps: fps, loop: loop);
    Uint8List? bytes;
    var last = 0.0;
    final result = await GifExport(job, (v, {bool restarted = false}) {
      expect(v, inInclusiveRange(0.0, 1.0));
      if (!restarted) expect(v, greaterThanOrEqualTo(last - 0.0001), reason: 'progress went backwards');
      last = v;
    }, onFile: (path) => bytes = File(path).readAsBytesSync())
        .run()
        .timeout(const Duration(minutes: 4));
    expect(last, 1.0);
    if (const bool.fromEnvironment('KEEP_FRAMES')) {
      final b64 = base64Encode(bytes!);
      for (var i = 0; i < b64.length; i += 700) {
        // ignore: avoid_print
        print('FRAME $name.gif ${b64.substring(i, math.min(b64.length, i + 700))}');
      }
    }
    return (bytes!, result);
  }

  testWidgets('the edit is exported as an animated GIF', (_) async {
    // Two seconds of the clip, 240 wide, 10 frames a second.
    final p = Project(name: 'My GIF')..segments.add(Segment(video)..outMs = 2000);
    final (bytes, result) = await makeGif(p, 'it_gif_export', width: 240, fps: 10, loop: true);
    expect(result.bytes, bytes.length);
    expect(result.uri, isNotEmpty);
    expect(String.fromCharCodes(bytes.sublist(0, 6)), 'GIF89a');
    final codec = await ui.instantiateImageCodec(bytes);
    final frames = [for (var i = 0; i < codec.frameCount; i++) await codec.getNextFrame()];
    expect((frames.first.image.width, frames.first.image.height), (240, 135));
    expect(codec.repetitionCount, -1, reason: 'repeats forever');
    // 20 frames; fewer are stored only where the picture stood still.
    expect(codec.frameCount, inInclusiveRange(10, 20));
    expect(result.frames, codec.frameCount);
    expect(frames.fold<int>(0, (a, f) => a + f.duration.inMilliseconds), 2000);
    debugPrint('GIF: ${bytes.length} bytes, ${codec.frameCount} frames, estimate ${estimateGifBytes(240, 135, 20)}');

    // The first frame shows the clip's own picture: compare coarse colours with the video.
    final gif = (await frames.first.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    final (src, sw, sh) = await pixels(video.uri, gifFrameTimeMs(0, 10, 2000));
    // The middle of each colour bar, low in the picture where nothing moves.
    for (final (fx, fy) in const [(0.083, 0.88), (0.25, 0.88), (0.417, 0.88), (0.583, 0.88), (0.75, 0.88), (0.917, 0.88)]) {
      List<int> mean(ByteData d, int w, int h) {
        final sum = [0, 0, 0];
        var n = 0;
        for (var dy = -3; dy <= 3; dy++) {
          for (var dx = -3; dx <= 3; dx++) {
            final i = (((fy * h).floor() + dy) * w + (fx * w).floor() + dx) * 4;
            for (var k = 0; k < 3; k++) {
              sum[k] += d.getUint8(i + k);
            }
            n++;
          }
        }
        return [for (final v in sum) v ~/ n];
      }

      final a = mean(gif, 240, 135), b = mean(src, sw, sh);
      for (var k = 0; k < 3; k++) {
        expect((a[k] - b[k]).abs(), lessThan(40), reason: 'colour at $fx,$fy: GIF $a, video $b');
      }
    }
    // The picture moves: a later frame differs from the first one.
    final later = (await frames.last.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    var changed = 0;
    for (var i = 0; i < 240 * 135 * 4; i += 4) {
      if ((gif.getUint8(i) - later.getUint8(i)).abs() > 24) changed++;
    }
    expect(changed, greaterThan(20), reason: 'the last frame looks like the first');
  });

  testWidgets('a GIF that plays once keeps effects, speed and the picture size', (_) async {
    // Four big pixels, twice as fast, at the clip's own width.
    final p = Project(name: 'once')
      ..segments.add(Segment(video)
        ..pixels = 4
        ..speed = 2);
    final (bytes, _) = await makeGif(p, 'it_gif_once', width: 640, fps: 15, loop: false);
    final codec = await ui.instantiateImageCodec(bytes);
    final frames = [for (var i = 0; i < codec.frameCount; i++) await codec.getNextFrame()];
    expect((frames.first.image.width, frames.first.image.height), (320, 180), reason: 'never larger than the picture');
    expect(codec.repetitionCount, 0, reason: 'plays once');
    expect(String.fromCharCodes(bytes).contains('NETSCAPE2.0'), isFalse);
    final total = frames.fold<int>(0, (a, f) => a + f.duration.inMilliseconds);
    expect(total, inInclusiveRange(1850, 2150), reason: '4 s at double speed');
    // Each quarter of the picture is one flat colour.
    final px = (await frames.first.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    for (final (cx, cy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
      List<int> at(double fx, double fy) {
        final i = (((cy + fy) / 2 * 180).floor() * 320 + ((cx + fx) / 2 * 320).floor()) * 4;
        return [px.getUint8(i), px.getUint8(i + 1), px.getUint8(i + 2)];
      }

      final mid = at(0.5, 0.5);
      for (final q in [at(0.2, 0.2), at(0.8, 0.2), at(0.2, 0.8), at(0.8, 0.8)]) {
        for (var k = 0; k < 3; k++) {
          expect((q[k] - mid[k]).abs(), lessThan(40), reason: 'quarter $cx,$cy is not one colour');
        }
      }
    }
  });

  testWidgets('a GIF export can be cancelled, and the next export still works', (_) async {
    final p = Project(name: 'cancel')..segments.add(Segment(video));
    final job = await buildGifJob(p, width: 320, fps: 25, loop: true);
    late GifExport ex;
    var cancelled = false;
    ex = GifExport(job, (v, {bool restarted = false}) {
      // Stop while the frames are being packed.
      if (v > 0.6 && !cancelled) {
        cancelled = true;
        ex.cancel();
      }
    });
    await expectLater(ex.run().timeout(const Duration(minutes: 4)), throwsA(isA<GifCancelled>()));
    expect(cancelled, isTrue);
    // And while the video step runs.
    final early = GifExport(job, (v, {bool restarted = false}) {});
    final run = early.run();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await early.cancel();
    await expectLater(run.timeout(const Duration(minutes: 1)), throwsA(isA<GifCancelled>()));
    final done = await export(Project(name: 'after')..segments.add(Segment(video)..brightness = 0.1), 'it_after_gif');
    expect((await Engine.probe(done['uri'] as String)).durationMs, inInclusiveRange(3700, 4300));
  });

  testWidgets('a pixelated clip is exported with exactly as many pixels as asked', (_) async {
    // The colours in the middle of every big pixel of the picture at 2 s.
    Future<List<List<int>>> grid(int n, String name) async {
      final p = Project(name: 'Pixels')..segments.add(Segment(video)..pixels = n);
      final (w, h) = p.canvas();
      final (mode, _) = await Engine.plan(buildSpec(p, w, h, original: true));
      expect(mode, 'encode');
      final done = await export(p, name);
      final out = await Engine.probe(done['uri'] as String);
      expect((out.width, out.height), (320, 180));
      expect(out.durationMs, inInclusiveRange(3700, 4300));
      final (px, pw, ph) = await pixels(done['uri'] as String, 2000);
      final (cols, rows) = pixelGrid(n, w, h);
      final cells = <List<int>>[];
      for (var r = 0; r < rows; r++) {
        for (var c = 0; c < cols; c++) {
          // Every pixel is one flat colour: its corners look like its middle.
          final at = <List<int>>[];
          for (final (fx, fy) in const [(0.5, 0.5), (0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)]) {
            final x = ((c + fx) / cols * pw).floor(), y = ((r + fy) / rows * ph).floor();
            final i = (y * pw + x) * 4;
            at.add([px.getUint8(i), px.getUint8(i + 1), px.getUint8(i + 2)]);
          }
          for (final q in at.skip(1)) {
            for (var k = 0; k < 3; k++) {
              expect((q[k] - at.first[k]).abs(), lessThan(40), reason: '$n pixels: pixel $c,$r is not one colour: $at');
            }
          }
          cells.add(at.first);
        }
      }
      return cells;
    }

    final one = await grid(1, 'it_pixels_1');
    final four = await grid(4, 'it_pixels_4');
    final eight = await grid(8, 'it_pixels_8');
    debugPrint('pixels: 1 -> $one, 4 -> $four, 8 -> $eight');
    expect((one.length, four.length, eight.length), (1, 4, 8));
    // Colour bars: with 8 pixels (4 x 2) the columns differ clearly from each other.
    int far(List<int> a, List<int> b) => (a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs();
    expect(far(eight[0], eight[3]), greaterThan(60), reason: 'the 8 pixels all look the same: $eight');
    // One pixel is the colour of the whole frame: between the darkest and brightest of the four.
    for (var k = 0; k < 3; k++) {
      final lo = four.map((c) => c[k]).reduce(math.min), hi = four.map((c) => c[k]).reduce(math.max);
      expect(one.single[k], inInclusiveRange(lo - 30, hi + 30), reason: '1 pixel $one against 4 pixels $four');
    }
  });

  testWidgets('every style is exported and changes the picture', (_) async {
    final (plain, w, h) = await pixels(video.uri, 2000);
    for (final fx in styles.keys.where((k) => k != 'none')) {
      final p = Project(name: fx)..segments.add(Segment(video, inMs: 1500, outMs: 2500)..fx = fx);
      final done = await export(p, 'it_fx_$fx');
      final (px, w2, h2) = await pixels(done['uri'] as String, 500);
      expect((w2, h2), (w, h), reason: fx);
      var diff = 0.0, mirror = 0.0;
      for (var y = 0; y < h; y += 2) {
        for (var x = 0; x < w; x += 2) {
          final i = (y * w + x) * 4, m = (y * w + (w - 1 - x)) * 4;
          for (var c = 0; c < 3; c++) {
            diff += (px.getUint8(i + c) - plain.getUint8(i + c)).abs();
            mirror += (px.getUint8(i + c) - px.getUint8(m + c)).abs();
          }
        }
      }
      final n = (w ~/ 2) * (h ~/ 2) * 3;
      debugPrint('style $fx: changed by ${(diff / n).toStringAsFixed(1)}, left/right differ by ${(mirror / n).toStringAsFixed(1)}');
      expect(diff / n, greaterThan(3), reason: '$fx looks like the original');
      if (fx == 'mirror') expect(mirror / n, lessThan(12), reason: 'the two halves are not mirrored');
      if (fx == 'negative') {
        // Light becomes dark: the brightness of every point is turned around.
        var sum = 0.0;
        for (var i = 0; i < w * h * 4; i += 4 * 7) {
          sum += (px.getUint8(i + 1) + plain.getUint8(i + 1) - 255).abs();
        }
        expect(sum / (w * h / 7), lessThan(40), reason: 'not a negative');
      }
    }
  });

  testWidgets('a lower export quality gives a smaller file of the same length', (_) async {
    final p = Project(name: 'Quality')
      ..segments.add(Segment(video)..brightness = 0.1)
      ..resolution = '720';
    Future<(int, int)> run(String name, int bitrate) async {
      final done = await export(p, name, bitrate: bitrate);
      final uri = done['uri'] as String;
      final d = await Engine.details(uri);
      return ((d['size'] as num).toInt(), (await Engine.probe(uri)).durationMs);
    }

    // The iPhone can only be held below a limit: there 0 means "the best it can make".
    final (big, bigMs) = await run('it_quality_high', Platform.isIOS ? 0 : 8000000);
    final (small, smallMs) = await run('it_quality_low', 600000);
    debugPrint('quality: high $big bytes, low $small bytes');
    expect(bigMs, inInclusiveRange(3700, 4300));
    expect(smallMs, inInclusiveRange(3700, 4300));
    expect(small, lessThan(big * 0.7), reason: 'high $big bytes, low $small bytes');
  });

  testWidgets('the engine reports the size and sound format of a file', (_) async {
    final d = await Engine.details(video.uri);
    expect(d['size'], inInclusiveRange(videoBytes.length - 16, videoBytes.length + 16));
    expect(d['sampleRate'], greaterThan(8000));
    expect(d['channels'], greaterThan(0));
  });

  testWidgets('the phone reports its free storage', (_) async {
    expect(await Engine.freeBytes(), greaterThan(0));
  });
}
