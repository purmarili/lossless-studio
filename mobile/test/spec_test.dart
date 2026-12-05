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

  test('sizes are written the way people read them', () {
    expect(formatBytes(950), '950 bytes');
    expect(formatBytes(1500000), '1.5 MB');
    expect(formatBytes(850000000), '850 MB');
    expect(formatBytes(1240000000), '1.2 GB');
    expect(formatBytes(23400000000), '23 GB');
    expect(formatBytes(2500000000000), '2500 GB');
  });
}
