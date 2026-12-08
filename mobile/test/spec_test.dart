import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lossless_studio/model.dart';
import 'package:lossless_studio/spec.dart';

MediaInfo _clip(String name, int ms) =>
    MediaInfo(uri: 'file:///$name', name: name, kind: 'video', durationMs: ms, width: 1920, height: 1080, hasAudio: true);

Project _project(List<Segment> segments) => Project(name: 't')..segments = segments;

List<Map<String, dynamic>> _segments(Project p) =>
    ((jsonDecode(buildSpec(p, 1920, 1080, original: true)) as Map)['segments'] as List).cast<Map<String, dynamic>>();

void main() {
  test('untouched clips keep full volume from start to end (needed for lossless export)', () {
    final p = _project([Segment(_clip('a', 6000)), Segment(_clip('b', 5000))]);
    for (final s in _segments(p)) {
      for (final point in s['gain'] as List) {
        expect((point as List)[1], 1.0, reason: 'gain ${s['gain']}');
      }
    }
  });

  test('an audio fade-out ramps to silence only over its own length', () {
    final p = _project([Segment(_clip('a', 6000))..audioFadeOutMs = 1000]);
    final gain = (_segments(p).single['gain'] as List).cast<List>();
    expect(gain.first, [0, 1.0]);
    expect(gain.firstWhere((g) => g[0] == 5000)[1], 1.0);
    expect(gain.last, [6000, 0.0]);
  });

  test('a time-lapse (faster than 8x) is short and silent; 8x keeps its sound', () {
    final p = _project([Segment(_clip('a', 60000))..speed = 100, Segment(_clip('b', 8000))..speed = 8]);
    expect(p.segments[0].lengthMs, 600);
    expect(p.durationMs, 1600);
    final s = _segments(p);
    expect(s[0]['speed'], 100);
    expect((s[0]['gain'] as List).every((g) => (g as List)[1] == 0), isTrue);
    expect(s[1]['start'], 600);
    expect((s[1]['gain'] as List).every((g) => (g as List)[1] == 1), isTrue);
  });

  test('a clip cannot be sped up until it disappears', () {
    expect(Segment(_clip('a', 60000)).speedLimit, 200);
    expect(Segment(_clip('b', 4000)).speedLimit, 20);
    expect(Segment(_clip('c', 100)).speedLimit, 1);
  });

  test('undo snapshots ignore the time of the last save', () {
    final p = _project([Segment(_clip('a', 6000))]);
    final before = p.content();
    p.updated = DateTime(2030);
    expect(p.content(), before);
    expect(p.encode() == before, isFalse);
  });

  test('a project survives a save and load', () {
    final p = _project([Segment(_clip('a', 6000))..speed = 1.5, Segment(_clip('b', 5000))]);
    expect(Project.fromJson(jsonDecode(p.encode()) as Map).content(), p.content());
  });

  test('the export size follows the originals when lossless, the encoder otherwise', () {
    MediaInfo clip(int ms, int bitrate) => MediaInfo(
        uri: 'file:///c', name: 'c', kind: 'video', durationMs: ms, width: 1920, height: 1080, hasAudio: true,
        videoMime: 'video/avc', bitrate: bitrate);
    // 60 s at 40 Mbit/s (+ sound) is about 300 MB.
    final p = _project([Segment(clip(60000, 40000000))]);
    expect(estimateExportBytes(p, 1920, 1080, lossless: true), closeTo(301e6, 2e6));
    // Re-encoded at 720p: the encoder's rate (at most twice its target), far below the original.
    final small = estimateExportBytes(p, 1280, 720, lossless: false);
    expect(small, closeTo((2 * 1280 * 720 * 30 * 0.14 + 192000) / 8 * 60, 1e5));
    // A trimmed clip only counts for the part that is used.
    final half = _project([Segment(clip(60000, 40000000), inMs: 0, outMs: 30000)]);
    expect(estimateExportBytes(half, 1920, 1080, lossless: true), closeTo(150.7e6, 1e6));
    // A project saved before bit rates were stored still gets an estimate.
    expect(estimateExportBytes(_project([Segment(clip(60000, 0))]), 1920, 1080, lossless: true), greaterThan(50e6));
    // The file exists twice for a moment (in the app, then in the gallery).
    expect(exportSpaceNeeded(1000), 2100);
  });

  test('pixelate: the number is how many pixels the picture is made of', () {
    expect(pixelGrid(1, 1920, 1080), (1, 1));
    expect(pixelGrid(2, 1920, 1080), (2, 1));
    expect(pixelGrid(4, 1920, 1080), (2, 2));
    expect(pixelGrid(6, 1920, 1080), (3, 2));
    expect(pixelGrid(8, 1920, 1080), (4, 2));
    expect(pixelGrid(8, 1080, 1920), (2, 4)); // a tall video is split the other way
    expect(pixelGrid(16, 1920, 1080), (4, 4));
    expect(pixelGrid(32, 1920, 1080), (8, 4));
    expect(pixelGrid(144, 1920, 1080), (16, 9)); // square pixels where the number allows
    expect(pixelGrid(7, 1920, 1080), (7, 1)); // a number that cannot be split: strips
    expect(pixelGrid(4, 1080, 1080), (2, 2));
    // The same values as the desktop app's tests (pixel_grid in project.py).
    expect(pixelGrid(1000, 1920, 1080), (40, 25));
    expect(pixelGrid(65536, 1920, 1080), (256, 256));
    expect(pixelGrid(2, 1080, 1920), (1, 2));
    expect(pixelGrid(9, 1080, 1080), (3, 3));
    expect(pixelGrid(7, 4, 4), (3, 2)); // does not fit: the nearest number below that does
    final (c, r) = pixelGrid(maxPixels * 4, 320, 180);
    expect(c <= 320 && r <= 180 && c * r <= maxPixels, isTrue);

    final s = Segment(_clip('a', 4000))..pixels = 8;
    expect(s.hasEffects, isTrue);
    expect(Segment.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map).pixels, 8);
    expect(Segment.fromJson({...s.toJson(), 'pixels': 99999999}).pixels, maxPixels);
    // The block size of the first test builds is not carried over.
    expect(Segment.fromJson({...s.toJson()..remove('pixels'), 'pixelate': 12}).pixels, 0);
    Map seg(int w, int h) => ((jsonDecode(buildSpec(_project([s]), w, h, bitrate: 5000000)) as Map)['segments'] as List).first as Map;
    expect((seg(1920, 1080)['pixCols'], seg(1920, 1080)['pixRows']), (4, 2));
    expect((seg(1080, 1920)['pixCols'], seg(1080, 1920)['pixRows']), (2, 4));
    final plain = ((jsonDecode(buildSpec(_project([Segment(_clip('b', 4000))]), 1920, 1080)) as Map)['segments'] as List).first as Map;
    expect((plain['pixCols'], plain['pixRows']), (0, 0));
    final spec = jsonDecode(buildSpec(_project([s]), 1920, 1080, bitrate: 5000000)) as Map;
    expect(spec['bitrate'], 5000000);
    expect((jsonDecode(buildSpec(_project([s]), 1920, 1080)) as Map)['bitrate'], 0);
  });

  test('a style is saved, sent to the engine and forces a re-encode', () {
    final s = Segment(_clip('a', 4000))
      ..fx = 'glitch'
      ..fxAmount = 0.8;
    expect(s.hasEffects, isTrue);
    final back = Segment.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map);
    expect((back.fx, back.fxAmount), ('glitch', 0.8));
    expect(Segment.fromJson({...s.toJson(), 'fx': 'no-such-style'}).fx, 'none');
    final seg = ((jsonDecode(buildSpec(_project([s]), 1920, 1080)) as Map)['segments'] as List).first as Map;
    expect((seg['fx'], seg['fxAmount']), ('glitch', 0.8));
    expect(Segment(_clip('b', 4000)).hasEffects, isFalse);
  });

  test('export quality: presets, the recommended limit and a custom rate', () {
    const std = 1920 * 1080 * 30 * 0.14; // 8.7 Mbit/s
    int q(String quality, {double custom = 0, int source = 0}) =>
        qualityBitrate(quality, custom, 1920, 1080, hevc: false, sourceBitrate: source);
    expect(q('small'), closeTo(std / 2, 2));
    expect(q('balanced'), closeTo(std, 2));
    expect(q('high'), closeTo(std * 2, 2));
    expect(q('high'), recommendedMaxBitrate(1920, 1080, hevc: false));
    expect(q('custom', custom: 12), 12000000);
    // Automatic is what the apps always did: it follows the original up to the limit.
    expect(q('auto'), closeTo(std, 2));
    expect(q('auto', source: 12000000), 12000000);
    expect(q('auto', source: 90000000), closeTo(std * 2, 2));
    expect(q('custom'), q('auto')); // no rate chosen yet
    expect(recommendedMaxBitrate(3840, 2160, hevc: true), closeTo(3840 * 2160 * 30 * 0.10 * 2, 2));
    expect(customMaxBitrate(7680, 4320, hevc: false), 120000000);
    // The size estimate follows the choice.
    final p = _project([Segment(_clip('a', 60000))]);
    expect(estimateExportBytes(p, 1920, 1080, lossless: false, bitrate: 4000000), closeTo((4000000 + 192000) / 8 * 60, 10));
    // The choice is saved with the project; an unknown one falls back to automatic.
    p
      ..quality = 'custom'
      ..customMbps = 12;
    final back = Project.fromJson(jsonDecode(p.encode()) as Map);
    expect((back.quality, back.customMbps), ('custom', 12));
    expect(Project.fromJson({...p.toJson(), 'quality': 'x'}).quality, 'auto');
  });

  test('a few clips that lie the other way than the rest are found', () {
    Segment clip(String name, int w, int h) => Segment(
        MediaInfo(uri: 'file:///$name', name: name, kind: 'video', durationMs: 4000, width: w, height: h));
    final tall = [for (var i = 0; i < 8; i++) clip('t$i', 1080, 1920)];
    final wide = [clip('w0', 1920, 1080), clip('w1', 1920, 1080)];
    expect(turnedOtherWay([...tall, ...wide]).map((s) => s.media.name), ['w0', 'w1']);
    expect(turnedOtherWay([...wide, wide.first.clone(), tall.first]).map((s) => s.media.name), ['t0']);
    // Once rotated, nothing is left to report.
    for (final s in wide) {
      s.rotate = 90;
    }
    expect(turnedOtherWay([...tall, ...wide]), isEmpty);
    // Too few clips, an even mix, or nothing odd: no warning.
    expect(turnedOtherWay([tall[0], clip('w', 1920, 1080)]), isEmpty);
    expect(turnedOtherWay([tall[0], tall[1], clip('a', 1920, 1080), clip('b', 1920, 1080)]), isEmpty);
    expect(turnedOtherWay([tall[0], tall[1], tall[2], clip('a', 1920, 1080), clip('b', 1920, 1080)]), isEmpty); // 40 %
    expect(turnedOtherWay(tall), isEmpty);
    // Photos and square clips say nothing about how the video is held.
    final photo = Segment(MediaInfo(uri: 'file:///p', name: 'p', kind: 'image', width: 4000, height: 3000));
    expect(turnedOtherWay([...tall, photo, clip('sq', 1080, 1080)]), isEmpty);
  });

  test('sizes are written the way people read them', () {
    expect(formatBytes(950), '950 bytes');
    expect(formatBytes(1500000), '1.5 MB');
    expect(formatBytes(850000000), '850 MB');
    expect(formatBytes(1240000000), '1.2 GB');
    expect(formatBytes(23400000000), '23 GB');
    expect(formatBytes(2500000000000), '2500 GB');
  });

  test('the Info sheet lists what is known about a file and leaves out the rest', () {
    final m = MediaInfo(
        uri: 'file:///c', name: 'holiday.mp4', kind: 'video', durationMs: 65400, width: 3840, height: 2160,
        hasAudio: true, hdr: true, videoMime: 'video/hevc', audioMime: 'audio/mp4a-latm', fps: 59.94, bitrate: 45000000);
    final rows = Map.fromEntries([
      for (final (k, v) in infoRows(m, {'size': 367000000, 'sampleRate': 48000, 'channels': 2},
          usedMs: 20000, timelineMs: 10000, speed: 2))
        MapEntry(k, v)
    ]);
    expect(rows['Name'], 'holiday.mp4');
    expect(rows['Type'], 'Video');
    expect(rows['Resolution'], '3840 × 2160');
    expect(rows['Length'], formatTime(65400, tenths: true));
    expect(rows['In this video'], '${formatTime(10000, tenths: true)} (${formatTime(20000, tenths: true)} of the file) at 2×');
    expect(rows['Frame rate'], '59.94 fps');
    expect(rows['Video format'], 'H.265 (HEVC), HDR');
    expect(rows['Sound'], 'AAC, 48 kHz, stereo');
    expect(rows['Bit rate'], '45 Mbit/s');
    expect(rows['File size'], '367 MB');
    expect(rows.containsKey('Recorded rotated'), false);

    // A photo, and nothing from the engine (the file is gone): only what the project knows.
    final photo = MediaInfo(uri: 'file:///p', name: 'p.jpg', kind: 'image', width: 4000, height: 3000);
    expect(infoRows(photo, const {}), [('Name', 'p.jpg'), ('Type', 'Photo'), ('Resolution', '4000 × 3000')]);
    final silent = MediaInfo(uri: 'file:///g', name: 'cat.gif', kind: 'video', durationMs: 1200, width: 384, height: 256);
    final g = infoRows(silent, const {});
    expect(g.contains(('Type', 'Video (made from a GIF)')), true);
    expect(g.contains(('Sound', 'None')), true);
  });
}
