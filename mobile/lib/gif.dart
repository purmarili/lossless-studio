// Animated GIF writer (pure Dart, no Flutter imports, so it also runs in an isolate).
//
// A GIF has at most 256 colours. The quality of a GIF made from video depends on which colours
// those are and on how the missing ones are faked:
//  * the palette is built from the video itself (variance-based median cut over sample frames),
//  * the missing colours are mixed with an ordered (Bayer) dither. Its pattern sits still from
//    frame to frame, unlike error diffusion, so flat areas do not shimmer,
//  * only what changed since the previous frame is stored (the rest is transparent), which is
//    what keeps the file size down, and it works well because the dither pattern sits still.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// Widths offered for a GIF, and frame rates. Height follows the frame shape.
const gifWidths = <int>[240, 320, 480, 640];
const gifRates = <int>[10, 15, 20, 25];

/// More frames than this is not offered: the file and the waiting time get out of hand.
const gifMaxFrames = 3000;

/// Number of frames of a GIF of [durationMs] at [fps].
int gifFrameCount(int durationMs, int fps) => math.max(1, (durationMs * fps / 1000).round());

/// The moment (ms) that frame [i] shows: the middle of its time slot.
int gifFrameTimeMs(int i, int fps, int durationMs) =>
    math.min(math.max(0, durationMs - 1), ((i + 0.5) * 1000 / fps).floor());

/// How long frame [i] is shown, in the GIF's unit of 1/100 s. 15 a second is 6.67, so the
/// delays alternate (7, 6, 7 …) and the total stays right.
int gifDelayCs(int i, int fps) => ((i + 1) * 100 / fps).round() - (i * 100 / fps).round();

/// GIF size for [width] on a [canvasW] x [canvasH] picture (never larger than the picture).
(int, int) gifSize(int width, int canvasW, int canvasH) {
  final w = math.max(2, math.min(width, canvasW));
  return (w, math.max(2, (w * canvasH / canvasW).round()));
}

/// The widths to offer for a picture [canvasW] wide: the presets that fit, or the picture's
/// own width when it is smaller than every preset.
List<int> gifWidthChoices(int canvasW) {
  final fit = [for (final w in gifWidths) if (w <= canvasW) w];
  return fit.isEmpty ? [canvasW] : fit;
}

/// The video the engine renders first, which the GIF's frames are then taken from. Hardware
/// encoders refuse very small pictures, so it is a whole multiple of the GIF's size with the
/// short side at least 360, and even numbers.
(int, int) gifRenderSize(int w, int h) {
  var k = 1;
  while (math.min(w, h) * k < 360) {
    k++;
  }
  int even(int v) => v.isEven ? v : v + 1;
  return (even(w * k), even(h * k));
}

/// A rough guess of the file size. Real GIFs vary a lot: a still scene is far smaller, a busy
/// one can be bigger.
int estimateGifBytes(int w, int h, int frames) => (w * h * frames * 0.3).round() + 1024;

// ---------------------------------------------------------------------------------------------

/// Builds the palette and writes the file. Call [addSample] with some frames, then [start],
/// then [addFrame] for every frame, then [finish]. Frames are RGBA, [width] x [height].
class GifEncoder {
  final int width, height;
  final bool loopForever;
  final void Function(List<int> bytes) write;

  static const _transparent = 255;
  static const _bins = 32768; // 5 bits each for red, green, blue

  final _count = Uint32List(_bins);
  final _sumR = Float64List(_bins), _sumG = Float64List(_bins), _sumB = Float64List(_bins);

  final palette = Uint8List(256 * 3);
  int colours = 0;
  final _nearest = Int16List(_bins);
  late final Uint8List _shown; // the palette index on screen for every pixel
  late final Uint8List _next;
  final _lzw = _Lzw();

  // The last frame is held back: when the next one is identical, its time is added instead.
  Uint8List? _pending;
  int _pendingDelay = 0;
  int _pendingDelayAt = 0;
  int frames = 0; // frames written to the file
  int bytes = 0;
  bool _started = false;

  /// The palette index on screen for every pixel after the last added frame (for the tests).
  Uint8List get screen => _shown;

  GifEncoder(this.width, this.height, {required this.write, this.loopForever = true}) {
    if (width < 1 || height < 1 || width > 65535 || height > 65535) throw ArgumentError('bad GIF size');
    _shown = Uint8List(width * height);
    _next = Uint8List(width * height);
  }

  void _checkFrame(Uint8List rgba) {
    if (rgba.length < width * height * 4) throw ArgumentError('frame too small: ${rgba.length}');
  }

  /// Adds a frame's colours to the statistics the palette is built from.
  void addSample(Uint8List rgba) {
    _checkFrame(rgba);
    final n = width * height * 4;
    for (var i = 0; i < n; i += 4) {
      final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
      final bin = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
      _count[bin]++;
      _sumR[bin] += r;
      _sumG[bin] += g;
      _sumB[bin] += b;
    }
  }

  /// Builds the palette and writes the file header.
  void start() {
    if (_started) return;
    _started = true;
    _buildPalette();
    _nearest.fillRange(0, _bins, -1);
    final b = BytesBuilder(copy: false);
    b.add('GIF89a'.codeUnits);
    _u16(b, width);
    _u16(b, height);
    b.add([0xF7, 0, 0]); // a global table of 256 colours
    b.add(palette);
    if (loopForever) {
      b.add([0x21, 0xFF, 0x0B, ...'NETSCAPE2.0'.codeUnits, 0x03, 0x01, 0, 0, 0]);
    }
    _out(b.takeBytes());
  }

  void _out(List<int> data) {
    bytes += data.length;
    write(data);
  }

  static void _u16(BytesBuilder b, int v) => b.add([v & 255, (v >> 8) & 255]);

  // Palette: variance-based median cut over the colour bins ------------------------------------
  void _buildPalette() {
    final used = <int>[for (var i = 0; i < _bins; i++) if (_count[i] > 0) i];
    if (used.isEmpty) {
      colours = 1; // no samples: black
      return;
    }
    final boxes = <_Box>[_Box(used)..measure(this)];
    while (boxes.length < _transparent) {
      // Split the box whose colours are spread the most.
      _Box? worst;
      for (final b in boxes) {
        if (b.bins.length > 1 && (worst == null || b.error > worst.error)) worst = b;
      }
      if (worst == null) break;
      final (a, c) = worst.split(this);
      boxes
        ..remove(worst)
        ..add(a..measure(this))
        ..add(c..measure(this));
    }
    colours = boxes.length;
    for (var i = 0; i < boxes.length; i++) {
      palette[i * 3] = boxes[i].meanR.round().clamp(0, 255);
      palette[i * 3 + 1] = boxes[i].meanG.round().clamp(0, 255);
      palette[i * 3 + 2] = boxes[i].meanB.round().clamp(0, 255);
    }
  }

  /// Fills in, for a colour bin, the nearest palette colour and how strongly to dither there.
  int _nearestOf(int bin) {
    // The bin's middle colour.
    final r = ((bin >> 10) & 31) * 8 + 4, g = ((bin >> 5) & 31) * 8 + 4, b = (bin & 31) * 8 + 4;
    var best = 0, bestD = 1 << 30;
    for (var i = 0; i < colours; i++) {
      final dr = r - palette[i * 3], dg = g - palette[i * 3 + 1], db = b - palette[i * 3 + 2];
      final d = 2 * dr * dr + 4 * dg * dg + 3 * db * db; // the eye is most sensitive to green
      if (d < bestD) {
        bestD = d;
        best = i;
      }
    }
    // Dither only as much as the palette is off here. A colour the palette has (a flat area,
    // a logo) is left alone; a colour between two palette colours is mixed from them.
    final off = math.sqrt(bestD / 3); // about the distance in colour steps
    _swing[bin] = off < 6 ? 0 : math.min(_maxSwing, (off * 2.2).round());
    return _nearest[bin] = best;
  }

  static const _maxSwing = 40; // the widest swing of the dither, in colour steps of 0..255
  final _swing = Uint8List(_bins);

  // 8x8 Bayer matrix as -32..31.
  static final Int8List _bayer = Int8List.fromList(const [
    0, 32, 8, 40, 2, 34, 10, 42, 48, 16, 56, 24, 50, 18, 58, 26, //
    12, 44, 4, 36, 14, 46, 6, 38, 60, 28, 52, 20, 62, 30, 54, 22,
    3, 35, 11, 43, 1, 33, 9, 41, 51, 19, 59, 27, 49, 17, 57, 25,
    15, 47, 7, 39, 13, 45, 5, 37, 63, 31, 55, 23, 61, 29, 53, 21,
  ].map((v) => v - 32).toList());

  void _quantize(Uint8List rgba, Uint8List out) {
    var p = 0, o = 0;
    for (var y = 0; y < height; y++) {
      final row = (y & 7) * 8;
      for (var x = 0; x < width; x++) {
        var r = rgba[p], g = rgba[p + 1], b = rgba[p + 2];
        p += 4;
        var bin = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
        var n = _nearest[bin];
        if (n < 0) n = _nearestOf(bin);
        final swing = _swing[bin];
        if (swing != 0) {
          final d = (_bayer[row + (x & 7)] * swing) >> 6;
          r += d;
          g += d;
          b += d;
          r = r < 0 ? 0 : (r > 255 ? 255 : r);
          g = g < 0 ? 0 : (g > 255 ? 255 : g);
          b = b < 0 ? 0 : (b > 255 ? 255 : b);
          bin = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
          n = _nearest[bin];
          if (n < 0) n = _nearestOf(bin);
        }
        out[o++] = n;
      }
    }
  }

  /// Adds a frame that is shown for [delayCs] hundredths of a second.
  void addFrame(Uint8List rgba, int delayCs) {
    if (!_started) start();
    _checkFrame(rgba);
    _quantize(rgba, _next);
    if (_pending == null) {
      // The first frame: the whole picture.
      _hold(_image(_next, 0, 0, width, height, transparent: false), delayCs);
      _shown.setAll(0, _next);
      return;
    }
    // What changed since the frame on screen?
    var x0 = width, y0 = height, x1 = -1, y1 = -1;
    var i = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++, i++) {
        if (_next[i] != _shown[i]) {
          if (x < x0) x0 = x;
          if (x > x1) x1 = x;
          if (y < y0) y0 = y;
          y1 = y;
        }
      }
    }
    if (x1 < 0) {
      _pendingDelay += delayCs; // nothing moved: the frame on screen stays longer
      return;
    }
    _flush();
    final w = x1 - x0 + 1, h = y1 - y0 + 1;
    final part = Uint8List(w * h);
    var o = 0;
    for (var y = y0; y <= y1; y++) {
      var s = y * width + x0;
      for (var x = 0; x < w; x++, s++) {
        final v = _next[s];
        part[o++] = v == _shown[s] ? _transparent : v;
        _shown[s] = v;
      }
    }
    _hold(_image(part, x0, y0, w, h, transparent: true), delayCs);
  }

  void _hold(Uint8List block, int delayCs) {
    _pending = block;
    _pendingDelay = delayCs;
  }

  /// A frame as it is stored: control block (the delay is filled in later), position, pixels.
  Uint8List _image(Uint8List indices, int x, int y, int w, int h, {required bool transparent}) {
    final b = BytesBuilder(copy: false);
    // Disposal "leave in place", so the next frame only has to draw what changed.
    b.add([0x21, 0xF9, 0x04, transparent ? 0x05 : 0x04, 0, 0, transparent ? _transparent : 0, 0]);
    _pendingDelayAt = 4;
    b.addByte(0x2C);
    _u16(b, x);
    _u16(b, y);
    _u16(b, w);
    _u16(b, h);
    b.addByte(0);
    _lzw.encode(indices, w * h, b);
    return b.takeBytes();
  }

  void _flush() {
    final block = _pending;
    if (block == null) return;
    // Delays under 2/100 s are shown as 1/10 s by browsers, and the field holds 16 bits.
    final d = _pendingDelay.clamp(2, 65535);
    block[_pendingDelayAt] = d & 255;
    block[_pendingDelayAt + 1] = d >> 8;
    _out(block);
    frames++;
    _pending = null;
  }

  /// Writes the last frame and the end mark.
  void finish() {
    if (!_started) start();
    if (_pending == null) {
      // No frame at all: one black picture, so the file is still a valid GIF.
      _hold(_image(Uint8List(width * height), 0, 0, width, height, transparent: false), 10);
    }
    _flush();
    _out(const [0x3B]);
  }
}

class _Box {
  final List<int> bins;
  double meanR = 0, meanG = 0, meanB = 0, error = 0;
  int _axis = 0;
  _Box(this.bins);

  void measure(GifEncoder e) {
    var n = 0.0, r = 0.0, g = 0.0, b = 0.0;
    for (final i in bins) {
      n += e._count[i];
      r += e._sumR[i];
      g += e._sumG[i];
      b += e._sumB[i];
    }
    meanR = r / n;
    meanG = g / n;
    meanB = b / n;
    // Spread of the bins' own mean colours around the box's mean, per channel.
    var vr = 0.0, vg = 0.0, vb = 0.0;
    for (final i in bins) {
      final c = e._count[i].toDouble();
      final dr = e._sumR[i] / c - meanR, dg = e._sumG[i] / c - meanG, db = e._sumB[i] / c - meanB;
      vr += c * dr * dr;
      vg += c * dg * dg;
      vb += c * db * db;
    }
    // Weighted like the colour distance used for matching.
    vr *= 2;
    vg *= 4;
    vb *= 3;
    error = vr + vg + vb;
    _axis = vg >= vr && vg >= vb ? 1 : (vr >= vb ? 0 : 2);
  }

  double _value(GifEncoder e, int bin) {
    final c = e._count[bin];
    return (_axis == 0 ? e._sumR[bin] : (_axis == 1 ? e._sumG[bin] : e._sumB[bin])) / c;
  }

  /// Cuts the box in two at its mean along the channel with the widest spread.
  (_Box, _Box) split(GifEncoder e) {
    final mean = _axis == 0 ? meanR : (_axis == 1 ? meanG : meanB);
    final low = <int>[], high = <int>[];
    for (final i in bins) {
      (_value(e, i) <= mean ? low : high).add(i);
    }
    if (low.isEmpty || high.isEmpty) {
      // All bins on one side (equal values): cut the list in half instead.
      final sorted = [...bins]..sort((a, b) => _value(e, a).compareTo(_value(e, b)));
      final mid = sorted.length ~/ 2;
      return (_Box(sorted.sublist(0, mid)), _Box(sorted.sublist(mid)));
    }
    return (_Box(low), _Box(high));
  }
}

/// GIF's LZW compression (variable code length up to 12 bits), after the classic compress.c.
class _Lzw {
  static const _hsize = 5003, _maxBits = 12, _maxMaxCode = 1 << _maxBits;
  static const _clear = 256, _eof = 257;
  final _htab = Int32List(_hsize);
  final _codetab = Int32List(_hsize);
  final _block = Uint8List(255);
  int _blockLen = 0, _accum = 0, _bits = 0, _nBits = 9, _maxCode = 511, _free = 258;
  bool _clearFlag = false;
  late BytesBuilder _out;

  void _byte(int v) {
    _block[_blockLen++] = v;
    if (_blockLen == 255) _flushBlock();
  }

  void _flushBlock() {
    if (_blockLen == 0) return;
    _out.addByte(_blockLen);
    _out.add(Uint8List.fromList(Uint8List.sublistView(_block, 0, _blockLen)));
    _blockLen = 0;
  }

  void _code(int code) {
    _accum |= code << _bits;
    _bits += _nBits;
    while (_bits >= 8) {
      _byte(_accum & 255);
      _accum >>= 8;
      _bits -= 8;
    }
    if (_free > _maxCode || _clearFlag) {
      if (_clearFlag) {
        _nBits = 9;
        _maxCode = 511;
        _clearFlag = false;
      } else {
        _nBits++;
        _maxCode = _nBits == _maxBits ? _maxMaxCode : (1 << _nBits) - 1;
      }
    }
    if (code == _eof) {
      while (_bits > 0) {
        _byte(_accum & 255);
        _accum >>= 8;
        _bits -= 8;
      }
      _flushBlock();
    }
  }

  void encode(Uint8List pixels, int count, BytesBuilder out) {
    _out = out;
    out.addByte(8); // code size of the data: 8 bits a pixel
    _blockLen = 0;
    _accum = 0;
    _bits = 0;
    _nBits = 9;
    _maxCode = 511;
    _free = 258;
    _clearFlag = false;
    _htab.fillRange(0, _hsize, -1);
    _code(_clear);
    var ent = pixels[0];
    outer:
    for (var p = 1; p < count; p++) {
      final c = pixels[p];
      final fcode = (c << _maxBits) + ent;
      var i = (c << 4) ^ ent;
      if (_htab[i] == fcode) {
        ent = _codetab[i];
        continue;
      } else if (_htab[i] >= 0) {
        final disp = i == 0 ? 1 : _hsize - i;
        do {
          i -= disp;
          if (i < 0) i += _hsize;
          if (_htab[i] == fcode) {
            ent = _codetab[i];
            continue outer;
          }
        } while (_htab[i] >= 0);
      }
      _code(ent);
      ent = c;
      if (_free < _maxMaxCode) {
        _codetab[i] = _free++;
        _htab[i] = fcode;
      } else {
        _htab.fillRange(0, _hsize, -1);
        _free = 258;
        _clearFlag = true;
        _code(_clear);
      }
    }
    _code(ent);
    _code(_eof);
    out.addByte(0); // end of the picture's data
  }
}

// ---------------------------------------------------------------------------------------------

/// A [GifEncoder] in its own isolate that writes straight to a file, so the app stays smooth
/// while frames are packed. Every call waits until the isolate has dealt with it.
class GifFileWriter {
  final Isolate _isolate;
  final SendPort _to;
  final ReceivePort _from;
  final StreamIterator<dynamic> _replies;

  GifFileWriter._(this._isolate, this._to, this._from, this._replies);

  static Future<GifFileWriter> open(String path, int width, int height, {bool loopForever = true}) async {
    final from = ReceivePort();
    final isolate = await Isolate.spawn(_run, [from.sendPort, path, width, height, loopForever]);
    final replies = StreamIterator<dynamic>(from);
    await replies.moveNext();
    return GifFileWriter._(isolate, replies.current as SendPort, from, replies);
  }

  Future<dynamic> _ask(List<dynamic> message) async {
    _to.send(message);
    if (!await _replies.moveNext()) throw StateError('The GIF writer stopped');
    final r = _replies.current;
    if (r is List && r.isNotEmpty && r[0] == 'error') throw StateError('${r[1]}');
    return r;
  }

  Future<void> addSample(Uint8List rgba) => _ask(['sample', TransferableTypedData.fromList([rgba])]);
  Future<void> addFrame(Uint8List rgba, int delayCs) =>
      _ask(['frame', TransferableTypedData.fromList([rgba]), delayCs]);

  /// Finishes the file. Returns (frames stored, bytes).
  Future<(int, int)> finish() async {
    final r = await _ask(['finish']) as List;
    _closed = true;
    _from.close();
    return (r[1] as int, r[2] as int);
  }

  bool _closed = false;

  /// Gives up: closes the file (it is incomplete, delete it) and stops the isolate.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _to.send(const ['abort']);
      await _replies.moveNext().timeout(const Duration(seconds: 5));
    } catch (_) {}
    _from.close();
    _isolate.kill(priority: Isolate.immediate);
  }

  static Future<void> _run(List<dynamic> args) async {
    final to = args[0] as SendPort;
    final file = File(args[1] as String).openSync(mode: FileMode.write);
    final enc = GifEncoder(args[2] as int, args[3] as int,
        loopForever: args[4] as bool, write: (b) => file.writeFromSync(b));
    final port = ReceivePort();
    to.send(port.sendPort);
    await for (final m in port) {
      final msg = m as List;
      try {
        switch (msg[0]) {
          case 'sample':
            enc.addSample((msg[1] as TransferableTypedData).materialize().asUint8List());
            to.send(const ['ok']);
          case 'frame':
            enc.addFrame((msg[1] as TransferableTypedData).materialize().asUint8List(), msg[2] as int);
            to.send(const ['ok']);
          case 'finish':
            enc.finish();
            file.closeSync();
            to.send(['done', enc.frames, enc.bytes]);
            port.close();
          case 'abort':
            file.closeSync();
            to.send(const ['ok']);
            port.close();
        }
      } catch (e) {
        to.send(['error', '$e']);
      }
    }
  }
}
