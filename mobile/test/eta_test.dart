import 'package:flutter_test/flutter_test.dart';
import 'package:lossless_studio/eta.dart';

void main() {
  test('no estimate in the first moments or without progress', () {
    final e = Eta();
    expect(e.remainingSeconds(0), isNull);
    e.add(0, 0.0);
    e.add(500, 0.01);
    expect(e.remainingSeconds(600), isNull); // too little time measured
    final still = Eta()..add(0, 0.2);
    expect(still.remainingSeconds(10000), isNull); // one report only
  });

  test('steady progress gives the remaining time', () {
    final e = Eta();
    for (var s = 0; s <= 10; s++) {
      e.add(s * 1000, s / 100); // 1% per second
    }
    expect(e.remainingSeconds(10000), 90);
  });

  test('counts down between reports and never goes below zero', () {
    final e = Eta()
      ..add(0, 0.0)
      ..add(10000, 0.5);
    expect(e.remainingSeconds(10000), 10);
    expect(e.remainingSeconds(14000), 6);
    expect(e.remainingSeconds(60000), 0);
  });

  test('follows a change of speed', () {
    final e = Eta();
    for (var s = 0; s <= 10; s++) {
      e.add(s * 1000, s * 0.05); // fast: 5% per second, up to 50%
    }
    for (var s = 11; s <= 40; s++) {
      e.add(s * 1000, 0.5 + (s - 10) * 0.005); // slow: 0.5% per second
    }
    // 65% done at 0.5% per second: 70 seconds left.
    expect(e.remainingSeconds(40000), inInclusiveRange(68, 72));
  });

  test('formats as a clock', () {
    expect(clock(5), '0:05');
    expect(clock(75), '1:15');
    expect(clock(3700), '1:01:40');
  });
}
