// Draws a TextItem. The same code paints the live preview and the PNG the engine burns into the
// video, so the export looks exactly like the preview.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'model.dart';
import 'spec.dart';

class TextLayout {
  final TextPainter fill;
  final TextPainter? stroke;
  final double fontPx, pad;
  final Size box; // text block plus padding
  TextLayout(this.fill, this.stroke, this.fontPx, this.pad, this.box);
}

TextStyle _base(TextItem t, double fontPx) => TextStyle(
      fontSize: fontPx,
      fontWeight: t.bold ? FontWeight.w800 : FontWeight.w500,
      height: 1.15,
      letterSpacing: 0.2,
    );

Color _onColor(int c) => Color(c).computeLuminance() > 0.5 ? Colors.black : Colors.white;

/// Lays out [t] for a frame [frameW] pixels wide.
TextLayout layoutText(TextItem t, double frameW) {
  final fontPx = math.max(4.0, t.size * frameW);
  final color = Color(t.color);
  final maxW = frameW * 0.9;
  TextStyle style;
  TextPainter? stroke;
  switch (t.style) {
    case 'outline':
      style = _base(t, fontPx).copyWith(color: color);
      stroke = TextPainter(
        text: TextSpan(
            text: t.text,
            style: _base(t, fontPx).copyWith(
                foreground: Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = fontPx * 0.14
                  ..strokeJoin = StrokeJoin.round
                  ..color = _onColor(t.color))),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: maxW);
    case 'banner':
      style = _base(t, fontPx).copyWith(color: _onColor(t.color));
    case 'neon':
      style = _base(t, fontPx).copyWith(color: Colors.white, shadows: [
        Shadow(color: color, blurRadius: fontPx * 0.35),
        Shadow(color: color, blurRadius: fontPx * 0.7),
      ]);
    case 'box':
      style = _base(t, fontPx).copyWith(color: color);
    default: // plain
      style = _base(t, fontPx).copyWith(color: color, shadows: [
        Shadow(color: Colors.black.withValues(alpha: 0.6), blurRadius: fontPx * 0.12, offset: Offset(0, fontPx * 0.04)),
      ]);
  }
  final fill = TextPainter(
    text: TextSpan(text: t.text, style: style),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: maxW);
  final pad = fontPx * 0.4;
  return TextLayout(fill, stroke, fontPx, pad, Size(fill.width + pad * 2, fill.height + pad * 2));
}

/// Paints [t] with its box centred on [center].
void paintText(Canvas c, TextLayout l, TextItem t, Offset center) {
  final topLeft = center - Offset(l.box.width / 2, l.box.height / 2);
  final textOffset = topLeft + Offset(l.pad, l.pad);
  if (t.style == 'box' || t.style == 'banner') {
    final r = RRect.fromRectAndRadius(
      Rect.fromLTWH(topLeft.dx + l.pad * 0.4, topLeft.dy + l.pad * 0.5, l.box.width - l.pad * 0.8, l.box.height - l.pad),
      Radius.circular(l.fontPx * 0.25),
    );
    c.drawRRect(r, Paint()..color = t.style == 'box' ? Colors.black.withValues(alpha: 0.6) : Color(t.color));
  }
  l.stroke?.paint(c, textOffset);
  l.fill.paint(c, textOffset);
}

/// Renders [t] for a [frameW]-wide video into a PNG file; returns the engine overlay spec.
Future<Map<String, dynamic>> renderTextPng(TextItem t, int frameW, String dir) async {
  final l = layoutText(t, frameW.toDouble());
  final w = l.box.width.ceil(), h = l.box.height.ceil();
  final rec = ui.PictureRecorder();
  paintText(Canvas(rec), l, t, Offset(w / 2, h / 2));
  final img = await rec.endRecording().toImage(w, h);
  final png = (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  img.dispose();
  final f = File('$dir/text_${t.id}_$frameW.png');
  await f.writeAsBytes(Uint8List.fromList(png), flush: true);
  return textSpec(t, f.path, w / frameW);
}

/// Live text layer over the preview.
class TextLayerPainter extends CustomPainter {
  final List<TextItem> texts;
  final int timeMs;
  final String? selectedId;
  TextLayerPainter(this.texts, this.timeMs, this.selectedId);

  @override
  void paint(Canvas canvas, Size size) {
    for (final t in texts) {
      final visible = timeMs >= t.startMs && timeMs < t.endMs;
      if (!visible && t.id != selectedId) continue;
      final l = layoutText(t, size.width);
      final c = Offset(t.x * size.width, t.y * size.height);
      if (visible) {
        final a = textAnimAt(t, timeMs);
        if (a.opacity > 0.001) {
          final ac = c + Offset(a.dx * size.width, a.dy * size.height);
          canvas.save();
          canvas.translate(ac.dx, ac.dy);
          canvas.scale(a.scale);
          canvas.translate(-ac.dx, -ac.dy);
          if (a.opacity < 0.999) {
            canvas.saveLayer(null, Paint()..color = Color.fromRGBO(0, 0, 0, a.opacity));
            paintText(canvas, l, t, ac);
            canvas.restore();
          } else {
            paintText(canvas, l, t, ac);
          }
          canvas.restore();
        }
      }
      if (t.id == selectedId) {
        final r = Rect.fromCenter(center: c, width: l.box.width, height: l.box.height);
        canvas.drawRect(
            r,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5
              ..color = visible ? Colors.white : Colors.white38);
      }
    }
  }

  @override
  bool shouldRepaint(TextLayerPainter old) => true;
}

/// Hit test: the text under [p] (frame-relative pixels), topmost first.
TextItem? textAt(List<TextItem> texts, int timeMs, Offset p, Size frame) {
  for (final t in texts.reversed) {
    if (timeMs < t.startMs || timeMs >= t.endMs) continue;
    final l = layoutText(t, frame.width);
    final r = Rect.fromCenter(center: Offset(t.x * frame.width, t.y * frame.height), width: l.box.width, height: l.box.height);
    if (r.inflate(8).contains(p)) return t;
  }
  return null;
}
