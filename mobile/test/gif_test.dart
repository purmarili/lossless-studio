// The GIF writer, checked with Flutter's own GIF decoder.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:lossless_studio/gif.dart';

/// A frame with a smooth colour gradient and a bright square that moves with [t].
Uint8List gradient(int w, int h, int t) {
  final f = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      final inBox = (x - t * 4).abs() < 6 && (y - h ~/ 2).abs() < 6;
      f[i] = inBox ? 255 : (x * 255 ~/ w);
      f[i + 1] = inBox ? 240 : (y * 255 ~/ h);
      f[i + 2] = inBox ? 40 : 128;
      f[i + 3] = 255;
    }
  }
  return f;
}

Uint8List noise(int w, int h, int seed) {
  final r = math.Random(seed);
  final f = Uint8List(w * h * 4);
  for (var i = 0; i < f.length; i += 4) {
    f[i] = r.nextInt(256);
    f[i + 1] = r.nextInt(256);
    f[i + 2] = r.nextInt(256);
    f[i + 3] = 255;
  }
  return f;
}

class Made {
  final Uint8List bytes;
  final GifEncoder enc;
  Made(this.bytes, this.enc);
}

Made make(int w, int h, List<Uint8List> frames, {int fps = 15, bool loop = true}) {
  final out = BytesBuilder();
  final enc = GifEncoder(w, h, loopForever: loop, write: out.add);
  for (final f in frames) {
    enc.addSample(f);
  }
  enc.start();
  for (var i = 0; i < frames.length; i++) {
    enc.addFrame(frames[i], gifDelayCs(i, fps));
  }
  enc.finish();
  return Made(out.takeBytes(), enc);
}

Future<(ui.Codec, List<ui.FrameInfo>)> decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  return (codec, [for (var i = 0; i < codec.frameCount; i++) await codec.getNextFrame()]);
}

Future<Uint8List> pixels(ui.Image image) async =>
    (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

void main() {
  test('timing helpers', () {
    expect(gifFrameCount(2000, 15), 30);
    expect(gifFrameCount(10, 10), 1);
    for (final fps in gifRates) {
      final total = [for (var i = 0; i < fps * 3; i++) gifDelayCs(i, fps)].reduce((a, b) => a + b);
      expect(total, 300, reason: '$fps fps over 3 s');
    }
    expect([for (var i = 0; i < 3; i++) gifDelayCs(i, 15)], [7, 6, 7]);
    expect(gifFrameTimeMs(0, 10, 1000), 50);
    expect(gifFrameTimeMs(9, 10, 1000), 950);
    expect(gifFrameTimeMs(5, 10, 300), 299); // never past the end
  });

  test('sizes', () {
    expect(gifSize(480, 1920, 1080), (480, 270));
    expect(gifSize(480, 1080, 1920), (480, 853));
    expect(gifSize(640, 300, 200), (300, 200)); // never larger than the picture
    expect(gifWidthChoices(1920), [240, 320, 480, 640]);
    expect(gifWidthChoices(400), [240, 320]);
    expect(gifWidthChoices(160), [160]);
    expect(gifRenderSize(480, 270), (960, 540));
    expect(gifRenderSize(240, 135), (720, 406));
    expect(gifRenderSize(640, 360), (640, 360));
    final (w, h) = gifRenderSize(240, 427);
    expect(w.isEven && h.isEven && math.min(w, h) >= 360, isTrue);
  });

  test('an animation decodes with the right size, frames, timing and loop', () async {
    const w = 96, h = 64;
    final made = make(w, h, [for (var t = 0; t < 12; t++) gradient(w, h, t)]);
    expect(String.fromCharCodes(made.bytes.sublist(0, 6)), 'GIF89a');
    expect(made.bytes.last, 0x3B);
    final (codec, frames) = await decode(made.bytes);
    expect(codec.frameCount, 12);
    expect(codec.repetitionCount, -1, reason: 'loops forever');
    expect(frames.first.image.width, w);
    expect(frames.first.image.height, h);
    final total = frames.fold<int>(0, (a, f) => a + f.duration.inMilliseconds);
    expect(total, 800); // 12 frames at 15 a second
  });

  test('colours stay close to the original (palette from the video, dithered)', () async {
    const w = 96, h = 64;
    final source = [for (var t = 0; t < 6; t++) gradient(w, h, t)];
    final (_, frames) = await decode(make(w, h, source).bytes);
    for (var n = 0; n < source.length; n++) {
      final got = await pixels(frames[n].image);
      var sum = 0.0;
      for (var i = 0; i < got.length; i += 4) {
        for (var c = 0; c < 3; c++) {
          sum += (got[i + c] - source[n][i + c]).abs();
        }
      }
      expect(sum / (w * h * 3), lessThan(8), reason: 'frame $n: mean error per channel');
    }
  });

  test('every decoded pixel is what the encoder put on screen (also for noise)', () async {
    // Noise fills the LZW table many times over, and changes every pixel between frames;
    // the gradient frames change only a small part, which is stored as a patch.
    const w = 120, h = 90;
    final source = [noise(w, h, 1), noise(w, h, 2), gradient(w, h, 3), gradient(w, h, 4), gradient(w, h, 9)];
    final out = BytesBuilder();
    final enc = GifEncoder(w, h, write: out.add);
    source.forEach(enc.addSample);
    enc.start();
    final screens = <Uint8List>[];
    for (final f in source) {
      enc.addFrame(f, 10);
      screens.add(Uint8List.fromList(enc.screen));
    }
    enc.finish();
    final (codec, frames) = await decode(out.takeBytes());
    expect(codec.frameCount, source.length);
    for (var n = 0; n < source.length; n++) {
      final got = await pixels(frames[n].image);
      for (var i = 0; i < w * h; i++) {
        final p = screens[n][i] * 3;
        if (got[i * 4] != enc.palette[p] || got[i * 4 + 1] != enc.palette[p + 1] || got[i * 4 + 2] != enc.palette[p + 2]) {
          fail('frame $n pixel $i differs');
        }
        expect(got[i * 4 + 3], 255, reason: 'no see-through pixels in the picture');
      }
    }
  });

  test('a picture with few colours is kept exactly', () async {
    const w = 40, h = 30;
    final f = Uint8List(w * h * 4);
    const colours = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255], [0, 0, 0]];
    for (var i = 0; i < w * h; i++) {
      final c = colours[(i ~/ 7) % colours.length];
      f.setAll(i * 4, [...c, 255]);
    }
    final made = make(w, h, [f]);
    expect(made.enc.colours, 5);
    final (_, frames) = await decode(made.bytes);
    expect(await pixels(frames.single.image), f);
  });

  test('frames that do not change are merged into one longer frame', () async {
    const w = 32, h = 32;
    final a = gradient(w, h, 1), b = gradient(w, h, 5);
    final made = make(w, h, [a, a, a, b, b], fps: 10);
    expect(made.enc.frames, 2);
    final (codec, frames) = await decode(made.bytes);
    expect(codec.frameCount, 2);
    expect(frames[0].duration.inMilliseconds, 300);
    expect(frames[1].duration.inMilliseconds, 200);
  });

  test('play once: no loop block', () async {
    final made = make(16, 16, [gradient(16, 16, 0), gradient(16, 16, 2)], loop: false);
    expect(String.fromCharCodes(made.bytes).contains('NETSCAPE2.0'), isFalse);
    final (codec, _) = await decode(made.bytes);
    expect(codec.repetitionCount, 0);
    expect(String.fromCharCodes(make(16, 16, [gradient(16, 16, 0)]).bytes).contains('NETSCAPE2.0'), isTrue);
  });

  test('only changes are stored: a small moving square costs little', () {
    const w = 160, h = 120;
    final frames = [for (var t = 0; t < 20; t++) gradient(w, h, t)];
    final all = make(w, h, frames).bytes.length;
    final one = make(w, h, [frames.first]).bytes.length;
    expect(all, lessThan(one * 3), reason: '20 frames, but only the square moves');
  });

  test('no frames still gives a valid file', () async {
    final out = BytesBuilder();
    GifEncoder(8, 8, write: out.add).finish();
    final (codec, _) = await decode(out.takeBytes());
    expect(codec.frameCount, 1);
  });

  test('the file writer in an isolate gives the same bytes', () async {
    const w = 64, h = 48;
    final frames = [for (var t = 0; t < 5; t++) gradient(w, h, t)];
    final direct = make(w, h, frames).bytes;
    final dir = Directory.systemTemp.createTempSync('gif_test');
    try {
      final path = '${dir.path}/a.gif';
      final writer = await GifFileWriter.open(path, w, h);
      for (final f in frames) {
        await writer.addSample(Uint8List.fromList(f));
      }
      for (var i = 0; i < frames.length; i++) {
        await writer.addFrame(Uint8List.fromList(frames[i]), gifDelayCs(i, 15));
      }
      final (count, bytes) = await writer.finish();
      expect(count, 5);
      expect(File(path).readAsBytesSync(), direct);
      expect(bytes, direct.length);
      // A wrong frame is reported, not swallowed.
      final bad = await GifFileWriter.open('${dir.path}/b.gif', w, h);
      await expectLater(bad.addFrame(Uint8List(10), 5), throwsStateError);
      await bad.close();
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
