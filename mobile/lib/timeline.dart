// CapCut-style timeline: the playhead stays in the middle and the tracks scroll under it.
// Scrolling seeks; pinch zooms; tap selects; handles trim the selected item.

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'model.dart';

const _rulerH = 24.0, _textH = 30.0, _mainH = 58.0, _musicH = 30.0, _gap = 6.0, _handleW = 16.0, _tileW = 40.0;
const timelineHeight = _rulerH + _textH + _mainH + _musicH + _gap * 3 + 8;

enum Sel { none, segment, text, music }

class Selection {
  final Sel kind;
  final String? id;
  const Selection(this.kind, [this.id]);
  static const none = Selection(Sel.none);
  bool isSeg(String id) => kind == Sel.segment && this.id == id;
  bool isText(String id) => kind == Sel.text && this.id == id;
}

class Timeline extends StatefulWidget {
  final Project project;
  final int positionMs;
  final double pxPerMs;
  final Selection selection;
  final void Function(int ms, bool dragging) onScrub;
  final void Function(Selection) onSelect;
  final void Function(double pxPerMs) onZoom;
  final VoidCallback onAdd;

  /// Trim: [side] is 'in' or 'out'; [deltaMs] is timeline time; [done] on release.
  final void Function(String id, String side, double deltaMs, bool done) onTrimSegment;
  final void Function(String id, String side, double deltaMs, bool done) onTrimText; // side: in|out|move

  const Timeline({
    super.key,
    required this.project,
    required this.positionMs,
    required this.pxPerMs,
    required this.selection,
    required this.onScrub,
    required this.onSelect,
    required this.onZoom,
    required this.onAdd,
    required this.onTrimSegment,
    required this.onTrimText,
  });

  @override
  State<Timeline> createState() => _TimelineState();
}

class _TimelineState extends State<Timeline> {
  final _scroll = ScrollController();
  bool _userScrolling = false;
  bool _programmatic = false;
  final _pointers = <int, Offset>{};
  double? _pinchStartDist, _pinchStartZoom;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
  }

  @override
  void didUpdateWidget(Timeline old) {
    super.didUpdateWidget(old);
    if (!_userScrolling) WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
  }

  void _follow() {
    if (!mounted || !_scroll.hasClients || _userScrolling) return;
    final target = (widget.positionMs * widget.pxPerMs).clamp(0.0, _scroll.position.maxScrollExtent);
    if ((target - _scroll.offset).abs() > 0.5) {
      _programmatic = true;
      _scroll.jumpTo(target);
      _programmatic = false;
    }
  }

  int get _scrollMs => (_scroll.offset / widget.pxPerMs).round().clamp(0, widget.project.durationMs);

  bool _onScroll(ScrollNotification n) {
    if (_programmatic) return false;
    if (n is ScrollStartNotification && n.dragDetails != null) {
      _userScrolling = true;
      widget.onScrub(_scrollMs, true);
    } else if (n is ScrollUpdateNotification && _userScrolling) {
      widget.onScrub(_scrollMs, true);
    } else if (n is ScrollEndNotification && _userScrolling) {
      _userScrolling = false;
      widget.onScrub(_scrollMs, false);
    }
    return false;
  }

  // Pinch to zoom (two pointers anywhere on the timeline).
  void _pointerDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2) {
      final p = _pointers.values.toList();
      _pinchStartDist = (p[0] - p[1]).distance;
      _pinchStartZoom = widget.pxPerMs;
      setState(() {});
    }
  }

  void _pointerMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2 && _pinchStartDist != null && _pinchStartDist! > 10) {
      final p = _pointers.values.toList();
      final z = (_pinchStartZoom! * (p[0] - p[1]).distance / _pinchStartDist!).clamp(0.004, 0.6);
      widget.onZoom(z);
    }
  }

  void _pointerUp(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length < 2 && _pinchStartDist != null) {
      _pinchStartDist = null;
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final half = box.maxWidth / 2;
      final p = widget.project;
      final contentW = p.durationMs * widget.pxPerMs;
      return Listener(
        onPointerDown: _pointerDown,
        onPointerMove: _pointerMove,
        onPointerUp: _pointerUp,
        onPointerCancel: _pointerUp,
        child: Stack(children: [
          NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: SingleChildScrollView(
              controller: _scroll,
              scrollDirection: Axis.horizontal,
              physics: _pinchStartDist != null ? const NeverScrollableScrollPhysics() : const ClampingScrollPhysics(),
              padding: EdgeInsets.symmetric(horizontal: half),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => widget.onSelect(Selection.none),
                child: SizedBox(
                  width: contentW,
                  height: timelineHeight,
                  child: AnimatedBuilder(
                    animation: _scroll,
                    builder: (context, _) => _tracks(contentW, half, box.maxWidth),
                  ),
                ),
              ),
            ),
          ),
          // Playhead
          Positioned(
            left: half - 1,
            top: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Container(
                width: 2,
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(1), boxShadow: const [
                  BoxShadow(color: Colors.black54, blurRadius: 3),
                ]),
              ),
            ),
          ),
          // Add media
          Positioned(
            right: 10,
            top: _rulerH + _textH + _gap * 2 + (_mainH - 40) / 2,
            child: Material(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
              elevation: 3,
              child: InkWell(
                key: const Key('timelineAdd'),
                borderRadius: BorderRadius.circular(8),
                onTap: widget.onAdd,
                child: const SizedBox(width: 40, height: 40, child: Icon(Icons.add, color: Colors.black)),
              ),
            ),
          ),
        ]),
      );
    });
  }

  Widget _tracks(double contentW, double half, double viewW) {
    final p = widget.project;
    final z = widget.pxPerMs;
    final off = _scroll.hasClients ? _scroll.offset : widget.positionMs * z;
    // Visible content range (content x), with a margin.
    final visFrom = off - half - 100, visTo = off + half + 100;
    final children = <Widget>[
      Positioned(left: 0, top: 0, width: contentW, height: _rulerH, child: CustomPaint(painter: _RulerPainter(z, p.durationMs))),
    ];

    // Text track
    const textTop = _rulerH + _gap;
    for (final t in p.texts) {
      final sel = widget.selection.isText(t.id);
      final left = t.startMs * z, w = math.max(8.0, (t.endMs - t.startMs) * z);
      children.add(Positioned(
        key: ValueKey('text-${t.id}'),
        left: left,
        top: textTop,
        width: w,
        height: _textH,
        child: _bar(
          color: const Color(0xFFB86BFF),
          label: t.text.replaceAll('\n', ' '),
          icon: Icons.title,
          selected: sel,
          onTap: () => widget.onSelect(Selection(Sel.text, t.id)),
          onMove: sel ? (dx, done) => widget.onTrimText(t.id, 'move', dx / z, done) : null,
          onIn: sel ? (dx, done) => widget.onTrimText(t.id, 'in', dx / z, done) : null,
          onOut: sel ? (dx, done) => widget.onTrimText(t.id, 'out', dx / z, done) : null,
        ),
      ));
    }

    // Main track
    const mainTop = textTop + _textH + _gap;
    var x = 0.0;
    for (var i = 0; i < p.segments.length; i++) {
      final s = p.segments[i];
      final w = s.lengthMs * z;
      if (x + w >= visFrom && x <= visTo) {
        children.add(Positioned(
          key: ValueKey('seg-${s.id}'),
          left: x,
          top: mainTop,
          width: w,
          height: _mainH,
          child: _ClipView(
            key: ValueKey('clip-${s.id}'),
            segment: s,
            pxPerMs: z,
            visFrom: visFrom - x,
            visTo: visTo - x,
            selected: widget.selection.isSeg(s.id),
            onTap: () => widget.onSelect(Selection(Sel.segment, s.id)),
            onTrim: (side, dx, done) => widget.onTrimSegment(s.id, side, dx / z, done),
          ),
        ));
      }
      x += w;
    }

    // Music track
    const musicTop = mainTop + _mainH + _gap;
    final m = p.music;
    if (m != null && p.durationMs > 0) {
      children.add(Positioned(
        key: const ValueKey('music'),
        left: 0,
        top: musicTop,
        width: math.max(8.0, p.musicEndMs * z),
        height: _musicH,
        child: _bar(
          color: const Color(0xFF2FB673),
          label: m.media.name,
          icon: Icons.music_note,
          selected: widget.selection.kind == Sel.music,
          onTap: () => widget.onSelect(const Selection(Sel.music)),
        ),
      ));
    }
    return Stack(clipBehavior: Clip.none, children: children);
  }

  Widget _bar({
    required Color color,
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
    void Function(double dx, bool done)? onMove,
    void Function(double dx, bool done)? onIn,
    void Function(double dx, bool done)? onOut,
  }) {
    Widget handle(void Function(double, bool) f, bool left) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (d) => f(d.delta.dx, false),
          onHorizontalDragEnd: (_) => f(0, true),
          onHorizontalDragCancel: () => f(0, true),
          child: Container(
            width: 14,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.horizontal(
                  left: left ? const Radius.circular(5) : Radius.zero, right: left ? Radius.zero : const Radius.circular(5)),
            ),
            child: const Center(child: SizedBox(width: 2, height: 12, child: ColoredBox(color: Colors.black54))),
          ),
        );
    return GestureDetector(
      onTap: onTap,
      onHorizontalDragUpdate: onMove == null ? null : (d) => onMove(d.delta.dx, false),
      onHorizontalDragEnd: onMove == null ? null : (_) => onMove(0, true),
      onHorizontalDragCancel: onMove == null ? null : () => onMove(0, true),
      child: Container(
        decoration: BoxDecoration(
          color: color.withValues(alpha: selected ? 0.95 : 0.7),
          borderRadius: BorderRadius.circular(5),
          border: selected ? Border.all(color: Colors.white, width: 2) : null,
        ),
        child: Row(children: [
          if (onIn != null) handle(onIn, true),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(children: [
                Icon(icon, size: 14, color: Colors.white),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: Colors.white, fontWeight: FontWeight.w600)),
                ),
              ]),
            ),
          ),
          if (onOut != null) handle(onOut, false),
        ]),
      ),
    );
  }
}

class _ClipView extends StatefulWidget {
  final Segment segment;
  final double pxPerMs, visFrom, visTo;
  final bool selected;
  final VoidCallback onTap;
  final void Function(String side, double dx, bool done) onTrim;
  const _ClipView({
    super.key,
    required this.segment,
    required this.pxPerMs,
    required this.visFrom,
    required this.visTo,
    required this.selected,
    required this.onTap,
    required this.onTrim,
  });
  @override
  State<_ClipView> createState() => _ClipViewState();
}

class _ClipViewState extends State<_ClipView> {
  @override
  Widget build(BuildContext context) {
    final s = widget.segment;
    final w = s.lengthMs * widget.pxPerMs;
    final first = math.max(0, (widget.visFrom / _tileW).floor());
    final last = math.min((w / _tileW).ceil() - 1, (widget.visTo / _tileW).ceil());
    final tiles = <Widget>[];
    final wanted = <int>[];
    for (var k = first; k <= last; k++) {
      final int local = ((k * _tileW + _tileW / 2) / widget.pxPerMs).round().clamp(0, math.max(0, s.lengthMs - 1));
      final src = s.srcAt(local);
      final img = Thumbs.get(s.media.uri, src);
      if (!Thumbs.has(s.media.uri, src)) wanted.add(src);
      tiles.add(Positioned(
        key: ValueKey('tile-$k'),
        left: k * _tileW,
        top: 0,
        bottom: 0,
        width: _tileW,
        child: img == null
            ? const ColoredBox(color: Color(0xFF2A2A2E))
            : Image.memory(img, fit: BoxFit.cover, gaplessPlayback: true),
      ));
    }
    if (wanted.isNotEmpty) {
      Thumbs.load(s.media.uri, s.isImage, wanted).then((_) {
        if (mounted) setState(() {});
      });
    }
    final badges = <String>[
      if (s.speed != 1) '${_fmt(s.speed)}x',
      if (s.muted) 'muted',
      if (s.isImage) 'photo',
    ];
    return GestureDetector(
      onTap: widget.onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 1),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: widget.selected ? Border.all(color: Colors.white, width: 2.5) : null,
        ),
        child: Stack(children: [
          ...tiles,
          if (badges.isNotEmpty)
            Positioned(
              key: const ValueKey('badges'),
              left: widget.selected ? _handleW + 2 : 4,
              bottom: 3,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(3)),
                child: Text(badges.join(' · '), style: const TextStyle(fontSize: 10, color: Colors.white)),
              ),
            ),
          if (widget.selected) ...[
            // Keyed so a drag survives the tile list changing length while trimming.
            Positioned(key: const ValueKey('handle-in'), left: 0, top: 0, bottom: 0, width: _handleW, child: _handle('in', true)),
            Positioned(key: const ValueKey('handle-out'), right: 0, top: 0, bottom: 0, width: _handleW, child: _handle('out', false)),
          ],
        ]),
      ),
    );
  }

  Widget _handle(String side, bool left) => GestureDetector(
        key: Key('trim-$side'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragCancel: () => widget.onTrim(side, 0, true),
        onHorizontalDragUpdate: (d) => widget.onTrim(side, d.delta.dx, false),
        onHorizontalDragEnd: (_) => widget.onTrim(side, 0, true),
        child: Container(
          color: Colors.white,
          child: Center(child: Icon(left ? Icons.chevron_left : Icons.chevron_right, size: 16, color: Colors.black)),
        ),
      );
}

String _fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceAll(RegExp(r'0$'), '');

class _RulerPainter extends CustomPainter {
  final double pxPerMs;
  final int durationMs;
  _RulerPainter(this.pxPerMs, this.durationMs);

  @override
  void paint(Canvas canvas, Size size) {
    const steps = [500, 1000, 2000, 5000, 10000, 15000, 30000, 60000, 120000, 300000];
    final step = steps.firstWhere((s) => s * pxPerMs >= 64, orElse: () => steps.last);
    final tick = Paint()..color = Colors.white30;
    for (var t = 0; t <= durationMs; t += step) {
      final x = t * pxPerMs;
      canvas.drawCircle(Offset(x, size.height - 6), 1.5, tick);
      final tp = TextPainter(
        text: TextSpan(text: formatTime(t, tenths: step < 1000), style: const TextStyle(color: Colors.white54, fontSize: 10)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(x - tp.width / 2, 2));
    }
  }

  @override
  bool shouldRepaint(_RulerPainter old) => old.pxPerMs != pxPerMs || old.durationMs != durationMs;
}
