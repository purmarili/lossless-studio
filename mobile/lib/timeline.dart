// CapCut-style timeline: the playhead stays in the middle and the tracks scroll under it.
// Scrolling seeks; pinch zooms; tap selects; handles trim the selected item.
// Rows (top to bottom): ruler, text, overlays (picture-in-picture), main clips, audio lanes.

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'model.dart';

const _rulerH = 24.0, _textH = 28.0, _overlayH = 34.0, _mainH = 58.0, _audioH = 28.0, _gap = 6.0, _handleW = 16.0;
const _tileW = 40.0;

enum Sel { none, segment, text, overlay, audio }

class Selection {
  final Sel kind;
  final String? id;
  const Selection(this.kind, [this.id]);
  static const none = Selection(Sel.none);
  bool isSeg(String id) => kind == Sel.segment && this.id == id;
  bool isText(String id) => kind == Sel.text && this.id == id;
  bool isOverlay(String id) => kind == Sel.overlay && this.id == id;
  bool isAudio(String id) => kind == Sel.audio && this.id == id;
}

/// Lane per audio item so overlapping items don't cover each other.
Map<String, int> audioLanes(Project p) {
  final total = p.durationMs;
  final ends = <int>[];
  final lanes = <String, int>{};
  final items = [...p.audios]..sort((a, b) => a.startMs.compareTo(b.startMs));
  for (final a in items) {
    var lane = ends.indexWhere((e) => e <= a.startMs);
    if (lane < 0) {
      lane = ends.length;
      ends.add(0);
    }
    ends[lane] = a.endMs(total);
    lanes[a.id] = lane;
  }
  return lanes;
}

class _Rows {
  final double text, overlay, main, audio, height;
  _Rows(this.text, this.overlay, this.main, this.audio, this.height);

  factory _Rows.of(Project p) {
    var y = _rulerH + _gap;
    final text = y;
    if (p.texts.isNotEmpty) y += _textH + _gap;
    final overlay = y;
    if (p.overlays.isNotEmpty) y += _overlayH + _gap;
    final main = y;
    y += _mainH + _gap;
    final audio = y;
    final lanes = p.audios.isEmpty ? 0 : audioLanes(p).values.fold(0, math.max) + 1;
    y += lanes * (_audioH + _gap);
    return _Rows(text, overlay, main, audio, math.max(y + 4, _rulerH + _mainH + 70));
  }
}

double timelineHeightFor(Project p) => _Rows.of(p).height;

/// Drag callback: [side] is 'in', 'out' or 'move'; [deltaMs] is timeline time; [done] on release.
typedef ItemDrag = void Function(Sel kind, String id, String side, double deltaMs, bool done);

class Timeline extends StatefulWidget {
  final Project project;
  final int positionMs;
  final double pxPerMs;
  final Selection selection;
  final void Function(int ms, bool dragging) onScrub;
  final void Function(Selection) onSelect;
  final void Function(double pxPerMs) onZoom;
  final VoidCallback onAdd;
  final ItemDrag onDrag;
  final void Function(int index) onTransition; // tapped the marker between clip index and index + 1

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
    required this.onDrag,
    required this.onTransition,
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
      widget.onZoom((_pinchStartZoom! * (p[0] - p[1]).distance / _pinchStartDist!).clamp(0.004, 0.6));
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
    final rows = _Rows.of(widget.project);
    return LayoutBuilder(builder: (context, box) {
      final half = box.maxWidth / 2;
      final contentW = widget.project.durationMs * widget.pxPerMs;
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
                  height: rows.height,
                  child: AnimatedBuilder(
                    animation: _scroll,
                    builder: (context, _) => _tracks(rows, contentW, half),
                  ),
                ),
              ),
            ),
          ),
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
          Positioned(
            right: 10,
            top: rows.main + (_mainH - 40) / 2,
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

  Widget _tracks(_Rows rows, double contentW, double half) {
    final p = widget.project;
    final z = widget.pxPerMs;
    final total = p.durationMs;
    final off = _scroll.hasClients ? _scroll.offset : widget.positionMs * z;
    final visFrom = off - half - 100, visTo = off + half + 100;
    final sel = widget.selection;
    final children = <Widget>[
      Positioned(
          key: const ValueKey('ruler'),
          left: 0,
          top: 0,
          width: contentW,
          height: _rulerH,
          child: CustomPaint(painter: _RulerPainter(z, total))),
    ];

    Widget bar(Sel kind, String id, Color color, String label, IconData icon, bool selected) => _Bar(
          color: color,
          label: label,
          icon: icon,
          selected: selected,
          onTap: () => widget.onSelect(Selection(kind, id)),
          onDrag: selected ? (side, dx, done) => widget.onDrag(kind, id, side, dx / z, done) : null,
        );

    for (final t in p.texts) {
      children.add(Positioned(
        key: ValueKey('text-${t.id}'),
        left: t.startMs * z,
        top: rows.text,
        width: math.max(8.0, (t.endMs - t.startMs) * z),
        height: _textH,
        child: bar(Sel.text, t.id, const Color(0xFFB86BFF), t.text.replaceAll('\n', ' '), Icons.title, sel.isText(t.id)),
      ));
    }

    for (final o in p.overlays) {
      children.add(Positioned(
        key: ValueKey('ov-${o.id}'),
        left: o.startMs * z,
        top: rows.overlay,
        width: math.max(8.0, o.lengthMs * z),
        height: _overlayH,
        child: bar(Sel.overlay, o.id, const Color(0xFFE8A33D), o.media.name, Icons.picture_in_picture_alt, sel.isOverlay(o.id)),
      ));
    }

    // Main track: each clip is drawn up to where the next one starts (transitions overlap).
    final starts = p.starts();
    for (var i = 0; i < p.segments.length; i++) {
      final s = p.segments[i];
      final x = starts[i] * z;
      final w = (i < p.segments.length - 1 ? starts[i + 1] - starts[i] : s.lengthMs) * z;
      if (x + w < visFrom || x > visTo) continue;
      children.add(Positioned(
        key: ValueKey('seg-${s.id}'),
        left: x,
        top: rows.main,
        width: w,
        height: _mainH,
        child: _ClipView(
          key: ValueKey('clip-${s.id}'),
          segment: s,
          pxPerMs: z,
          visFrom: visFrom - x,
          visTo: visTo - x,
          selected: sel.isSeg(s.id),
          onTap: () => widget.onSelect(Selection(Sel.segment, s.id)),
          onTrim: (side, dx, done) => widget.onDrag(Sel.segment, s.id, side, dx / z, done),
        ),
      ));
    }
    // Transition markers at each join.
    for (var i = 0; i < p.segments.length - 1; i++) {
      final x = starts[i + 1] * z;
      if (x < visFrom || x > visTo) continue;
      final has = p.transitionAfter(i) > 0;
      children.add(Positioned(
        key: ValueKey('tr-${p.segments[i].id}'),
        left: x - 12,
        top: rows.main + _mainH / 2 - 12,
        width: 24,
        height: 24,
        child: GestureDetector(
          key: Key('transition-$i'),
          onTap: () => widget.onTransition(i),
          child: Container(
            decoration: BoxDecoration(
              color: has ? Colors.white : Colors.black87,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: Colors.white, width: 1.5),
            ),
            child: Icon(has ? Icons.auto_awesome_motion : Icons.add, size: 14, color: has ? Colors.black : Colors.white),
          ),
        ),
      ));
    }

    final lanes = audioLanes(p);
    for (final a in p.audios) {
      final end = a.endMs(total);
      if (end <= a.startMs) continue;
      children.add(Positioned(
        key: ValueKey('au-${a.id}'),
        left: a.startMs * z,
        top: rows.audio + (lanes[a.id] ?? 0) * (_audioH + _gap),
        width: math.max(8.0, (end - a.startMs) * z),
        height: _audioH,
        child: bar(Sel.audio, a.id, a.isVoice ? const Color(0xFFE5674C) : const Color(0xFF2FB673),
            a.isVoice ? 'Voice-over' : a.media.name, a.isVoice ? Icons.mic : Icons.music_note, sel.isAudio(a.id)),
      ));
    }
    return Stack(clipBehavior: Clip.none, children: children);
  }
}

/// A bar on the text / overlay / audio rows. When selected: drag to move, handles to trim.
class _Bar extends StatelessWidget {
  final Color color;
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final void Function(String side, double dx, bool done)? onDrag;

  const _Bar({
    required this.color,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    required this.onDrag,
  });

  Widget _handle(String side) => GestureDetector(
        key: ValueKey('h-$side'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => onDrag!(side, d.delta.dx, false),
        onHorizontalDragEnd: (_) => onDrag!(side, 0, true),
        onHorizontalDragCancel: () => onDrag!(side, 0, true),
        child: Container(
          width: 14,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.horizontal(
                left: side == 'in' ? const Radius.circular(5) : Radius.zero,
                right: side == 'out' ? const Radius.circular(5) : Radius.zero),
          ),
          child: const Center(child: SizedBox(width: 2, height: 12, child: ColoredBox(color: Colors.black54))),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final drag = onDrag;
    return GestureDetector(
      onTap: onTap,
      onHorizontalDragUpdate: drag == null ? null : (d) => drag('move', d.delta.dx, false),
      onHorizontalDragEnd: drag == null ? null : (_) => drag('move', 0, true),
      onHorizontalDragCancel: drag == null ? null : () => drag('move', 0, true),
      child: Container(
        decoration: BoxDecoration(
          color: color.withValues(alpha: selected ? 0.95 : 0.7),
          borderRadius: BorderRadius.circular(5),
          border: selected ? Border.all(color: Colors.white, width: 2) : null,
        ),
        child: Row(children: [
          if (drag != null) _handle('in'),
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
          if (drag != null) _handle('out'),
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
  void initState() {
    super.initState();
    Thumbs.version.addListener(_thumbsChanged);
  }

  @override
  void dispose() {
    Thumbs.version.removeListener(_thumbsChanged);
    super.dispose();
  }

  // Thumbnails arrive a few at a time; repaint as each group lands.
  void _thumbsChanged() {
    if (mounted) setState(() {});
  }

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
            : Transform(
                alignment: Alignment.center,
                transform: Matrix4.diagonal3Values(s.flip ? -1 : 1, 1, 1),
                child: Image.memory(img, fit: BoxFit.cover, gaplessPlayback: true),
              ),
      ));
    }
    if (wanted.isNotEmpty) {
      Thumbs.load(s.media.uri, s.isImage, wanted);
    }
    final badges = <String>[
      if (s.speed != 1) '${_fmt(s.speed)}x',
      if (s.isReversed) 'reversed',
      if (s.muted) 'muted',
      if (s.isImage) 'photo',
      if (s.look != 'none') lookNames[s.look] ?? s.look,
      if (!s.zoom.isNone) 'zoom',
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
        onHorizontalDragUpdate: (d) => widget.onTrim(side, d.delta.dx, false),
        onHorizontalDragEnd: (_) => widget.onTrim(side, 0, true),
        onHorizontalDragCancel: () => widget.onTrim(side, 0, true),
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
