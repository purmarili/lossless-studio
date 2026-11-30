import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'main.dart' show surface, askText;
import 'model.dart';
import 'sheets.dart';
import 'store.dart';
import 'text_paint.dart';
import 'timeline.dart';

class EditorScreen extends StatefulWidget {
  final Project project;
  const EditorScreen({super.key, required this.project});
  @override
  State<EditorScreen> createState() => EditorScreenState();
}

class EditorScreenState extends State<EditorScreen> {
  late Project project = widget.project;
  int? _texture;
  int position = 0;
  bool playing = false;
  bool _scrubbing = false;
  double pxPerMs = 0.06;
  Selection selection = Selection.none;
  StreamSubscription? _events;
  Timer? _previewTimer, _saveTimer;
  String? _previewError;
  bool _importing = false; // picking/copying media (iOS copies picked files into the app)

  // Undo history: encoded project states.
  final _history = <String>[];
  int _historyIndex = -1;

  // Seek throttling while scrubbing.
  int? _pendingSeek;
  bool _seeking = false;

  @override
  void initState() {
    super.initState();
    _history.add(project.encode());
    _historyIndex = 0;
    _events = Engine.events.listen(_onEvent);
    Engine.previewTexture().then((id) {
      if (mounted) setState(() => _texture = id);
    });
    _refreshPreview(now: true);
  }

  @override
  void dispose() {
    _events?.cancel();
    _previewTimer?.cancel();
    _saveTimer?.cancel();
    Engine.pause();
    Store.save(project);
    super.dispose();
  }

  void _onEvent(Map<String, dynamic> e) {
    if (!mounted) return;
    switch (e['type']) {
      case 'position':
        if (_scrubbing) return;
        final ms = (e['ms'] as num).toInt();
        final isPlaying = e['playing'] == true;
        if (ms != position || isPlaying != playing) {
          setState(() {
            position = ms.clamp(0, project.durationMs);
            playing = isPlaying;
          });
        }
      case 'ended':
        setState(() => playing = false);
      case 'error':
        setState(() => _previewError = e['message'] as String?);
      case 'ready':
        if (_previewError != null) setState(() => _previewError = null);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Preview
  // ---------------------------------------------------------------------------------------------

  (int, int) get previewSize {
    final (w, h) = project.canvas();
    final k = math.min(1.0, 1280 / math.max(w, h));
    int even(double v) => math.max(2, (v / 2).round() * 2);
    return (even(w * k), even(h * k));
  }

  void _refreshPreview({bool now = false, bool play = false}) {
    _previewTimer?.cancel();
    void go() {
      if (!mounted) return;
      final (w, h) = previewSize;
      position = position.clamp(0, math.max(0, project.durationMs - 1));
      Engine.previewSet(project.spec(w, h), w, h, position, play: play);
    }

    if (now) {
      go();
    } else {
      _previewTimer = Timer(const Duration(milliseconds: 120), go);
    }
  }

  void togglePlay() {
    if (project.segments.isEmpty) return;
    if (playing) {
      Engine.pause();
    } else {
      if (position >= project.durationMs - 50) {
        position = 0;
        Engine.seek(0);
      }
      Engine.play();
    }
    setState(() => playing = !playing);
  }

  void _seek(int ms) {
    _pendingSeek = ms;
    if (_seeking) return;
    _seeking = true;
    () async {
      while (_pendingSeek != null) {
        final t = _pendingSeek!;
        _pendingSeek = null;
        try {
          await Engine.seek(t);
        } catch (_) {}
      }
      _seeking = false;
    }();
  }

  void _onScrub(int ms, bool dragging) {
    if (dragging && !_scrubbing) {
      _scrubbing = true;
      if (playing) Engine.pause();
      playing = false;
      Engine.scrubbing(true);
    }
    setState(() => position = ms);
    _seek(ms);
    if (!dragging) {
      _scrubbing = false;
      Engine.scrubbing(false);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Editing helpers
  // ---------------------------------------------------------------------------------------------

  /// Records the current state as an undo step, refreshes the preview and autosaves.
  void commit({bool preview = true}) {
    final s = project.encode();
    if (_history[_historyIndex] != s) {
      _history.removeRange(_historyIndex + 1, _history.length);
      _history.add(s);
      if (_history.length > 100) _history.removeAt(0);
      _historyIndex = _history.length - 1;
    }
    _validateSelection();
    setState(() {});
    if (preview) _refreshPreview();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), () => Store.save(project));
  }

  /// Live change (slider): preview only, commit later.
  void live() {
    setState(() {});
    _refreshPreview();
  }

  void _restore(int index) {
    final keepId = project.id;
    project = Project.fromJson(jsonDecode(_history[index]) as Map)..id = keepId;
    _historyIndex = index;
    _validateSelection();
    setState(() {});
    _refreshPreview();
    Store.save(project);
  }

  bool get canUndo => _historyIndex > 0;
  bool get canRedo => _historyIndex < _history.length - 1;

  void _validateSelection() {
    final s = selection;
    final ok = switch (s.kind) {
      Sel.segment => project.segments.any((x) => x.id == s.id),
      Sel.text => project.texts.any((x) => x.id == s.id),
      Sel.music => project.music != null,
      Sel.none => true,
    };
    if (!ok) selection = Selection.none;
  }

  Segment? get selectedSegment =>
      selection.kind == Sel.segment ? project.segments.where((s) => s.id == selection.id).firstOrNull : null;
  TextItem? get selectedText =>
      selection.kind == Sel.text ? project.texts.where((t) => t.id == selection.id).firstOrNull : null;

  void toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating));
  }

  void select(Selection s) {
    setState(() => selection = s);
  }

  // Media ------------------------------------------------------------------------------------------

  Future<void> addMedia() async {
    if (_importing) return;
    setState(() => _importing = true);
    List<MediaInfo> media;
    try {
      media = await Engine.pickMedia();
    } catch (e) {
      if (mounted) toast('Could not add media: $e');
      return;
    } finally {
      if (mounted) setState(() => _importing = false);
    }
    if (media.isEmpty || !mounted) return;
    final segs = [for (final m in media) Segment(m)];
    var at = project.segments.length;
    if (project.segments.isNotEmpty && position < project.durationMs - 1) {
      final (i, local) = project.locate(position);
      at = local > project.segments[i].lengthMs / 2 ? i + 1 : i;
    }
    project.segments.insertAll(at, segs);
    position = project.startOf(at);
    selection = Selection(Sel.segment, segs.first.id);
    commit();
    toast('Added ${segs.length} item${segs.length == 1 ? '' : 's'}');
  }

  void split() {
    if (project.segments.isEmpty) return;
    final (i, local) = project.locate(position);
    final s = project.segments[i];
    if (local < minClipMs || s.lengthMs - local < minClipMs) {
      toast('Move the playhead inside a clip to split it');
      return;
    }
    final b = s.clone();
    if (s.isImage) {
      b.inMs = 0;
      b.outMs = s.lengthMs - local;
      s.outMs = s.inMs + local;
    } else {
      final cut = s.srcAt(local);
      s.outMs = cut;
      b.inMs = cut;
    }
    project.segments.insert(i + 1, b);
    selection = Selection(Sel.segment, b.id);
    commit();
  }

  void deleteSelected() {
    switch (selection.kind) {
      case Sel.segment:
        project.segments.removeWhere((s) => s.id == selection.id);
        position = position.clamp(0, math.max(0, project.durationMs - 1));
        _clampTexts();
      case Sel.text:
        project.texts.removeWhere((t) => t.id == selection.id);
      case Sel.music:
        project.music = null;
      case Sel.none:
        return;
    }
    selection = Selection.none;
    commit();
  }

  void duplicateSelected() {
    if (selection.kind == Sel.segment) {
      final i = project.segments.indexWhere((s) => s.id == selection.id);
      if (i < 0) return;
      final c = project.segments[i].clone();
      project.segments.insert(i + 1, c);
      selection = Selection(Sel.segment, c.id);
    } else if (selection.kind == Sel.text) {
      final t = selectedText;
      if (t == null) return;
      final c = t.clone()..y = (t.y + 0.08).clamp(0.05, 0.95);
      project.texts.add(c);
      selection = Selection(Sel.text, c.id);
    }
    commit();
  }

  void _clampTexts() {
    final d = project.durationMs;
    project.texts.removeWhere((t) => t.startMs >= d && d > 0);
    for (final t in project.texts) {
      t.endMs = math.min(t.endMs, math.max(d, t.startMs + 500));
    }
  }

  void onTrimSegment(String id, String side, double deltaMs, bool done) {
    final s = project.segments.where((x) => x.id == id).firstOrNull;
    if (s == null) return;
    if (done) {
      _clampTexts();
      commit();
      final i = project.segments.indexOf(s);
      position = side == 'in' ? project.startOf(i) : project.startOf(i) + s.lengthMs - 1;
      _refreshPreview(now: true);
      return;
    }
    final srcDelta = s.isImage ? deltaMs : deltaMs * s.speed;
    setState(() {
      if (side == 'in') {
        if (s.isImage) {
          s.outMs = (s.outMs - srcDelta).round().clamp(s.inMs + 300, s.maxOutMs);
        } else {
          s.inMs = (s.inMs + srcDelta).round().clamp(0, s.outMs - minClipMs);
        }
      } else {
        s.outMs = (s.outMs + srcDelta).round().clamp(s.inMs + (s.isImage ? 300 : minClipMs), s.maxOutMs);
      }
    });
  }

  void onTrimText(String id, String side, double deltaMs, bool done) {
    final t = project.texts.where((x) => x.id == id).firstOrNull;
    if (t == null) return;
    if (done) {
      commit(preview: false);
      return;
    }
    final d = math.max(project.durationMs, 500);
    final dm = deltaMs.round();
    setState(() {
      if (side == 'in') {
        t.startMs = (t.startMs + dm).clamp(0, t.endMs - 300);
      } else if (side == 'out') {
        t.endMs = (t.endMs + dm).clamp(t.startMs + 300, d);
      } else {
        final len = t.endMs - t.startMs;
        t.startMs = (t.startMs + dm).clamp(0, math.max(0, d - len));
        t.endMs = t.startMs + len;
      }
    });
  }

  // Text ---------------------------------------------------------------------------------------------

  Future<void> addText() async {
    if (project.segments.isEmpty) return;
    final s = await askText(context, 'Add text', '', action: 'Add', maxLines: 4);
    if (s == null || s.trim().isEmpty || !mounted) return;
    final d = project.durationMs;
    final int start = position.clamp(0, math.max(0, d - 500));
    final t = TextItem(s.trim(), startMs: start, endMs: math.min(d, start + 3000));
    if (t.endMs - t.startMs < 500) t.startMs = math.max(0, t.endMs - 500);
    project.texts.add(t);
    selection = Selection(Sel.text, t.id);
    commit(preview: false);
  }

  Future<void> editText() async {
    final t = selectedText;
    if (t == null) return;
    final s = await askText(context, 'Edit text', t.text, maxLines: 4);
    if (s == null || s.trim().isEmpty) return;
    t.text = s.trim();
    commit(preview: false);
  }

  // Music --------------------------------------------------------------------------------------------

  Future<void> addMusic() async {
    if (project.segments.isEmpty) return;
    final m = await Engine.pickAudio();
    if (m == null || !mounted) return;
    if (m.durationMs <= 0) {
      toast('That file has no sound Lossless Studio can read');
      return;
    }
    project.music = Music(m);
    selection = const Selection(Sel.music);
    commit();
  }

  // Export -------------------------------------------------------------------------------------------

  Future<void> export() async {
    if (project.segments.isEmpty) return;
    if (playing) togglePlay();
    await showExportSheet(this);
  }

  // ---------------------------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.of(context).maybePop()),
        title: Text(project.name, style: const TextStyle(fontSize: 16)),
        bottom: _importing
            ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2))
            : null,
        actions: [
          IconButton(
              tooltip: 'Undo', icon: const Icon(Icons.undo), onPressed: canUndo ? () => _restore(_historyIndex - 1) : null),
          IconButton(
              tooltip: 'Redo', icon: const Icon(Icons.redo), onPressed: canRedo ? () => _restore(_historyIndex + 1) : null),
          Padding(
            padding: const EdgeInsets.only(right: 10, left: 4),
            child: FilledButton(
              key: const Key('export'),
              onPressed: project.segments.isEmpty ? null : export,
              style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 16), visualDensity: VisualDensity.compact),
              child: const Text('Export', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(children: [
          Expanded(child: _preview()),
          _transport(),
          SizedBox(
            height: timelineHeight,
            child: project.segments.isEmpty
                ? Center(
                    child: FilledButton.icon(onPressed: addMedia, icon: const Icon(Icons.add), label: const Text('Add videos or photos')),
                  )
                : Timeline(
                    project: project,
                    positionMs: position,
                    pxPerMs: pxPerMs,
                    selection: selection,
                    onScrub: _onScrub,
                    onSelect: select,
                    onZoom: (z) => setState(() => pxPerMs = z),
                    onAdd: addMedia,
                    onTrimSegment: onTrimSegment,
                    onTrimText: onTrimText,
                  ),
          ),
          const SizedBox(height: 4),
          _toolbar(),
        ]),
      ),
    );
  }

  Widget _preview() {
    final (w, h) = previewSize;
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.all(8),
      child: Center(
        child: AspectRatio(
          aspectRatio: w / h,
          child: LayoutBuilder(builder: (context, box) {
            final frame = Size(box.maxWidth, box.maxHeight);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (d) {
                final t = textAt(project.texts, position, d.localPosition, frame);
                if (t != null) {
                  select(Selection(Sel.text, t.id));
                } else if (selection.kind == Sel.text) {
                  select(Selection.none);
                } else {
                  togglePlay();
                }
              },
              onDoubleTapDown: (d) {
                final t = textAt(project.texts, position, d.localPosition, frame);
                if (t != null) {
                  select(Selection(Sel.text, t.id));
                  editText();
                }
              },
              onScaleStart: (d) {
                _gestureText = textAt(project.texts, position, d.localFocalPoint, frame) ?? selectedText;
                if (_gestureText != null) {
                  _gestureStartSize = _gestureText!.size;
                  if (!selection.isText(_gestureText!.id)) select(Selection(Sel.text, _gestureText!.id));
                }
              },
              onScaleUpdate: (d) {
                final t = _gestureText;
                if (t == null) return;
                setState(() {
                  t.x = (t.x + d.focalPointDelta.dx / frame.width).clamp(0.0, 1.0);
                  t.y = (t.y + d.focalPointDelta.dy / frame.height).clamp(0.0, 1.0);
                  if (d.pointerCount > 1) t.size = (_gestureStartSize * d.scale).clamp(0.02, 0.3);
                });
              },
              onScaleEnd: (_) {
                if (_gestureText != null) commit(preview: false);
                _gestureText = null;
              },
              child: Stack(fit: StackFit.expand, children: [
                if (_texture != null && project.segments.isNotEmpty)
                  Texture(textureId: _texture!)
                else
                  const ColoredBox(color: Colors.black),
                CustomPaint(painter: TextLayerPainter(project.texts, position, selection.kind == Sel.text ? selection.id : null)),
                if (_previewError != null)
                  Center(
                    child: Container(
                      margin: const EdgeInsets.all(16),
                      padding: const EdgeInsets.all(10),
                      color: Colors.black87,
                      child: Text('Preview problem: $_previewError',
                          textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    ),
                  ),
              ]),
            );
          }),
        ),
      ),
    );
  }

  TextItem? _gestureText;
  double _gestureStartSize = 0.07;

  Widget _transport() {
    return SizedBox(
      height: 44,
      child: Row(children: [
        const SizedBox(width: 14),
        Text('${formatTime(position, tenths: true)} / ${formatTime(project.durationMs)}',
            style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()], color: Colors.white70, fontSize: 13)),
        const Spacer(),
        IconButton(
          key: const Key('play'),
          iconSize: 32,
          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
          onPressed: togglePlay,
        ),
        const Spacer(),
        IconButton(
          tooltip: 'Zoom out',
          icon: const Icon(Icons.zoom_out, size: 20),
          onPressed: () => setState(() => pxPerMs = (pxPerMs / 1.6).clamp(0.004, 0.6)),
        ),
        IconButton(
          tooltip: 'Zoom in',
          icon: const Icon(Icons.zoom_in, size: 20),
          onPressed: () => setState(() => pxPerMs = (pxPerMs * 1.6).clamp(0.004, 0.6)),
        ),
        const SizedBox(width: 6),
      ]),
    );
  }

  Widget _toolbar() {
    final List<_Tool> tools;
    final seg = selectedSegment;
    if (seg != null) {
      tools = [
        _Tool(Icons.content_cut, 'Split', split),
        if (!seg.isImage) _Tool(Icons.speed, 'Speed', () => showSpeedSheet(this, seg)),
        if (!seg.isImage) _Tool(seg.muted ? Icons.volume_off : Icons.volume_up, 'Volume', () => showVolumeSheet(this, seg)),
        _Tool(Icons.tune, 'Adjust', () => showAdjustSheet(this, seg)),
        _Tool(Icons.rotate_right, 'Rotate', () {
          seg.rotate = (seg.rotate + 90) % 360;
          commit();
        }),
        _Tool(seg.fill ? Icons.fit_screen : Icons.crop_free, seg.fill ? 'Fit' : 'Fill', () {
          seg.fill = !seg.fill;
          commit();
          toast(seg.fill ? 'Clip fills the frame (edges cropped)' : 'Whole clip fits the frame');
        }),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.swap_horiz, 'Reorder', () => showReorderSheet(this)),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    } else if (selection.kind == Sel.text) {
      tools = [
        _Tool(Icons.edit, 'Edit', editText),
        _Tool(Icons.palette_outlined, 'Style', () => showTextStyleSheet(this, selectedText!)),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    } else if (selection.kind == Sel.music) {
      final m = project.music!;
      tools = [
        _Tool(Icons.volume_up, 'Volume', () => showMusicVolumeSheet(this, m)),
        _Tool(m.loop ? Icons.repeat_on : Icons.repeat, m.loop ? 'Loop on' : 'Loop off', () {
          m.loop = !m.loop;
          commit();
        }),
        _Tool(Icons.library_music_outlined, 'Replace', addMusic),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    } else {
      tools = [
        _Tool(Icons.content_cut, 'Edit', () {
          if (project.segments.isEmpty) return;
          final (i, _) = project.locate(position);
          select(Selection(Sel.segment, project.segments[i].id));
        }),
        _Tool(Icons.add_photo_alternate_outlined, 'Add', addMedia),
        _Tool(Icons.title, 'Text', addText),
        _Tool(Icons.music_note_outlined, 'Music', addMusic),
        _Tool(Icons.aspect_ratio, 'Canvas', () => showCanvasSheet(this)),
        _Tool(Icons.swap_horiz, 'Reorder', () => showReorderSheet(this)),
      ];
    }
    return Container(
      height: 74,
      color: surface,
      child: Row(children: [
        if (selection.kind != Sel.none)
          IconButton(
            key: const Key('deselect'),
            icon: const Icon(Icons.keyboard_arrow_down),
            onPressed: () => select(Selection.none),
          ),
        Expanded(
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            children: [for (final t in tools) _toolButton(t)],
          ),
        ),
      ]),
    );
  }

  Widget _toolButton(_Tool t) => InkWell(
        key: Key('tool-${t.label}'),
        onTap: t.onTap,
        borderRadius: BorderRadius.circular(10),
        child: SizedBox(
          width: 66,
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(t.icon, size: 24),
            const SizedBox(height: 4),
            Text(t.label, style: const TextStyle(fontSize: 11, color: Colors.white70)),
          ]),
        ),
      );

  /// Used by sheets.
  void haptic() => HapticFeedback.selectionClick();
}

class _Tool {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  _Tool(this.icon, this.label, this.onTap);
}
