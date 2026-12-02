/// Estimates how long a job still needs from its progress reports (0..1).
///
/// The speed is measured over the last [windowMs], so the estimate follows the job when it
/// speeds up or slows down (a lossless part goes much faster than a re-encoded one), and it
/// keeps counting down between reports.
class Eta {
  final int windowMs;
  final _samples = <(int, double)>[]; // (time in ms, progress)

  Eta({this.windowMs = 15000});

  void add(int nowMs, double progress) {
    if (_samples.isNotEmpty && progress < _samples.last.$2) _samples.clear(); // started again
    if (_samples.isNotEmpty && progress == _samples.last.$2) return; // nothing new
    _samples.add((nowMs, progress));
    // Keep one sample older than the window, so the window is always fully covered.
    while (_samples.length > 2 && _samples[1].$1 <= nowMs - windowMs) {
      _samples.removeAt(0);
    }
  }

  /// Seconds left, or null while there is too little to go on (the first seconds, or no
  /// progress yet).
  int? remainingSeconds(int nowMs) {
    if (_samples.length < 2) return null;
    final (t0, p0) = _samples.first;
    final (t1, p1) = _samples.last;
    if (t1 - t0 < 2000 || p1 <= p0 || p1 >= 1) return null;
    final msPerUnit = (t1 - t0) / (p1 - p0);
    // Time already spent since the last report counts against what is left.
    final left = (1 - p1) * msPerUnit - (nowMs - t1);
    return left <= 0 ? 0 : (left / 1000).ceil();
  }
}

/// 75 -> "1:15", 5 -> "0:05", 3700 -> "1:01:40".
String clock(int seconds) {
  final h = seconds ~/ 3600, m = seconds % 3600 ~/ 60, s = seconds % 60;
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
}
