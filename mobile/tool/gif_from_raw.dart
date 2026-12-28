// Packs raw RGBA frames (one file, frame after frame) into a GIF with the app's own writer:
//   dart run tool/gif_from_raw.dart frames.rgba 480 270 15 out.gif
// Handy for judging the palette and dither on the computer (make the frames with FFmpeg:
//   ffmpeg -i clip.mp4 -vf fps=15,scale=480:270 -pix_fmt rgba -f rawvideo frames.rgba).
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lossless_studio/gif.dart';

void main(List<String> a) {
  final bytes = File(a[0]).readAsBytesSync();
  final w = int.parse(a[1]), h = int.parse(a[2]), fps = int.parse(a[3]);
  final size = w * h * 4, n = bytes.length ~/ size;
  Uint8List frame(int i) => Uint8List.sublistView(bytes, i * size, (i + 1) * size);
  final out = File(a[4]).openSync(mode: FileMode.write);
  final enc = GifEncoder(w, h, write: out.writeFromSync);
  final samples = math.min(n, 24);
  final watch = Stopwatch()..start();
  for (var i = 0; i < samples; i++) {
    enc.addSample(frame(samples == n ? i : ((i + 0.5) * n / samples).floor()));
  }
  enc.start();
  for (var i = 0; i < n; i++) {
    enc.addFrame(frame(i), gifDelayCs(i, fps));
  }
  enc.finish();
  out.closeSync();
  stdout.writeln('$n frames -> ${enc.frames} stored, ${enc.bytes} bytes, ${enc.colours} colours, '
      '${watch.elapsedMilliseconds} ms, estimate ${estimateGifBytes(w, h, n)}');
}
