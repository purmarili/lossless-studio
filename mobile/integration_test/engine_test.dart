// Runs the real native engine on a phone, emulator or simulator:
//
//   flutter test integration_test/engine_test.dart -d <device>
//
// It imports a small video and a photo the way the pickers do, then checks thumbnails (the
// timeline strip), the lossless plan, and real exports. Nothing here needs a person: on the
// iPhone simulator, grant saving to Photos first (see .github/workflows/mobile.yml).

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lossless_studio/engine.dart';
import 'package:lossless_studio/model.dart';
import 'package:lossless_studio/spec.dart';
import 'package:path_provider/path_provider.dart';

import 'fixtures.dart';

bool isJpeg(Uint8List? b) => b != null && b.length > 200 && b[0] == 0xFF && b[1] == 0xD8;

/// Exports [p] and returns the 'exportDone' event; fails on 'exportError' or after 4 minutes.
Future<Map<String, dynamic>> export(Project p, String name) async {
  final (w, h) = p.canvas();
  final spec = buildSpec(p, w, h, original: p.aspect == 'original' && p.resolution == 'original');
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
