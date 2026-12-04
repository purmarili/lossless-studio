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
}
