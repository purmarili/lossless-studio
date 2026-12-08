import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'captions.dart';
import 'engine.dart';
import 'main.dart' show surface, askText;
import 'model.dart';
import 'sheets.dart';
import 'spec.dart';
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
  double? _proxyProgress; // rendering the preview of transitions, overlays or a time-lapse
  bool _importing = false; // picking/copying media (iOS copies picked files into the app)
  String? busy; // long task message (e.g. reversing)
  double busyProgress = 0;

  // Undo history: encoded project states.
  final _history = <String>[];
  int _historyIndex = -1;

  // Seek throttling while scrubbing.
  int? _pendingSeek;
  bool _seeking = false;

  @override
  void initState() {
    super.initState();
    _history.add(project.content());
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
      case 'proxyProgress':
        setState(() => _proxyProgress = (e['progress'] as num).toDouble());
      case 'proxyReady':
      case 'proxyFailed':
        if (_proxyProgress != null) setState(() => _proxyProgress = null);
      case 'modelProgress':
      case 'stabProgress':
      case 'captionProgress':
      case 'reverseProgress':
        setState(() => busyProgress = (e['progress'] as num).toDouble());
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
      Engine.previewSet(buildSpec(project, w, h), w, h, position, play: play);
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

  void seekTo(int ms) {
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
    seekTo(ms);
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
    _clampItems();
    final s = project.content();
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

  bool get _dirty => _history[_historyIndex] != project.content();
  bool get canUndo => _historyIndex > 0 || _dirty;
  bool get canRedo => _historyIndex < _history.length - 1;

  void undo() {
    // An edit that was never recorded (e.g. an interrupted gesture) is undone first.
    _restore(_dirty ? _historyIndex : _historyIndex - 1);
  }

  void _validateSelection() {
    final s = selection;
    final ok = switch (s.kind) {
      Sel.segment => project.segments.any((x) => x.id == s.id),
      Sel.text => project.texts.any((x) => x.id == s.id),
      Sel.overlay => project.overlays.any((x) => x.id == s.id),
      Sel.audio => project.audios.any((x) => x.id == s.id),
      Sel.none => true,
    };
    if (!ok) selection = Selection.none;
  }

  /// Keeps text, overlays and audio inside the video after it got shorter.
  void _clampItems() {
    final d = project.durationMs;
    if (d <= 0) return;
    project.texts.removeWhere((t) => t.startMs >= d);
    for (final t in project.texts) {
      t.endMs = math.min(t.endMs, math.max(d, t.startMs + 300));
    }
    project.overlays.removeWhere((o) => o.startMs >= d);
    project.audios.removeWhere((a) => a.startMs >= d);
  }

  Segment? get selectedSegment =>
      selection.kind == Sel.segment ? project.segments.where((s) => s.id == selection.id).firstOrNull : null;
  TextItem? get selectedText =>
      selection.kind == Sel.text ? project.texts.where((t) => t.id == selection.id).firstOrNull : null;
  OverlayItem? get selectedOverlay =>
      selection.kind == Sel.overlay ? project.overlays.where((o) => o.id == selection.id).firstOrNull : null;
  AudioItem? get selectedAudio =>
      selection.kind == Sel.audio ? project.audios.where((a) => a.id == selection.id).firstOrNull : null;

  void toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating));
  }

  void select(Selection s) => setState(() => selection = s);

  /// Runs a long native task with a progress overlay.
  Future<T?> runBusy<T>(String message, Future<T> Function() task) async {
    if (playing) togglePlay();
    setState(() {
      busy = message;
      busyProgress = 0;
    });
    try {
      return await task();
    } catch (e) {
      if (mounted) toast('$message failed: $e');
      return null;
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  Future<List<MediaInfo>> _pick() async {
    if (_importing) return const [];
    setState(() => _importing = true);
    try {
      return await Engine.pickMedia();
    } catch (e) {
      if (mounted) toast('Could not add media: $e');
      return const [];
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  // Media ------------------------------------------------------------------------------------------

  Future<void> addMedia() async {
    final media = await _pick();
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
    await warnTurned(segs);
  }

  /// After adding clips: says when a few of them lie the other way than the rest of the video
  /// (landscape among portrait clips or the reverse) and offers to rotate them.
  Future<void> warnTurned(List<Segment> added) async {
    final odd = turnedOtherWay(project.segments);
    if (!mounted || !odd.any(added.contains)) return;
    final (w, h) = odd.first.displaySize;
    final how = w > h ? 'landscape' : 'portrait', rest = w > h ? 'portrait' : 'landscape';
    final videos = project.segments.where((s) => !s.isImage).length;
    final names = [for (final s in odd.take(6)) s.media.name].join(', ');
    final turn = await showDialog<int>(
      context: context,
      builder: (c) => AlertDialog(
        key: const Key('turnedDialog'),
        title: Text(odd.length == 1 ? '1 clip may need rotating' : '${odd.length} clips may need rotating'),
        content: Text(
          '${odd.length} of $videos videos ${odd.length == 1 ? 'is' : 'are'} $how while the rest are $rest: '
          '$names${odd.length > 6 ? ' and ${odd.length - 6} more' : ''}.\n\n'
          'Rotate ${odd.length == 1 ? 'it' : 'them'} now? You can undo this, or rotate single clips later with the Rotate tool.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Leave')),
          TextButton(key: const Key('turnLeft'), onPressed: () => Navigator.pop(c, 270), child: const Text('Rotate left')),
          TextButton(key: const Key('turnRight'), onPressed: () => Navigator.pop(c, 90), child: const Text('Rotate right')),
        ],
      ),
    );
    if (turn == null || !mounted) return;
    for (final s in odd) {
      s.rotate = (s.rotate + turn) % 360;
    }
    commit();
    toast('Rotated ${odd.length} clip${odd.length == 1 ? '' : 's'}');
  }

  Future<void> addOverlay() async {
    if (project.segments.isEmpty) return;
    final media = await _pick();
    if (media.isEmpty || !mounted) return;
    final d = project.durationMs;
    final int start = position.clamp(0, math.max(0, d - 500));
    OverlayItem? last;
    for (final m in media) {
      final o = OverlayItem(m, startMs: start);
      o.outMs = o.inMs + math.max(300, math.min(o.lengthMs, d - start));
      project.overlays.add(o);
      last = o;
    }
    selection = Selection(Sel.overlay, last!.id);
    commit();
    toast('Drag the picture on the preview to move it; pinch to resize');
  }

  void split() {
    if (project.segments.isEmpty) return;
    final (i, local) = project.locate(position);
    final s = project.segments[i];
    if (local < minClipMs || s.lengthMs - local < minClipMs) {
      toast('Move the playhead inside a clip to split it');
      return;
    }
    final b = s.clone()
      ..fadeInMs = 0
      ..audioFadeInMs = 0;
    s
      ..transition = 'none'
      ..fadeOutMs = 0
      ..audioFadeOutMs = 0;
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

  Future<void> freezeFrame() async {
    if (project.segments.isEmpty) return;
    final (i, local) = project.locate(position);
    final s = project.segments[i];
    final info = await runBusy('Freeze frame', () => Engine.freezeFrame(s.media.uri, s.srcAt(math.min(local, s.lengthMs - 1))));
    if (info == null || !mounted) return;
    // The still shows the same picture as the clip it came from.
    final freeze = Segment(info)
      ..rotate = s.rotate
      ..flip = s.flip
      ..fill = s.fill
      ..look = s.look
      ..brightness = s.brightness
      ..contrast = s.contrast
      ..saturation = s.saturation
      ..warmth = s.warmth
      ..blur = s.blur
      ..sharpen = s.sharpen
      ..vignette = s.vignette
      ..pixelate = s.pixelate
      ..fx = s.fx
      ..fxAmount = s.fxAmount;
    var at = i + 1;
    if (local > minClipMs && s.lengthMs - local > minClipMs) {
      split(); // splits clip i at the playhead
      at = i + 1;
    } else if (local <= minClipMs) {
      at = i;
    }
    project.segments.insert(at, freeze);
    selection = Selection(Sel.segment, freeze.id);
    commit();
    toast('Added a 3-second freeze frame');
  }

  Future<void> reverseSelected() async {
    final s = selectedSegment;
    if (s == null || s.isImage) return;
    if (s.isReversed) {
      final r = s.reversedFrom!;
      // The reversed file is the original range played backwards, so a part of it (after a
      // trim or split) maps back to the mirrored part of the original.
      final rin = (r['in'] as num).toInt(), rout = (r['out'] as num).toInt();
      final a = (rout - s.outMs).clamp(rin, rout), b = (rout - s.inMs).clamp(rin, rout);
      s
        ..media = MediaInfo.fromMap(r['media'] as Map)
        ..inMs = a
        ..outMs = math.max(b, a + 1)
        ..reversedFrom = null;
      commit();
      toast('Clip plays forwards again');
      return;
    }
    final info = await runBusy('Reversing', () => Engine.reverse(s.media.uri, s.inMs, s.outMs));
    if (info == null || !mounted) return;
    s
      ..reversedFrom = {'media': s.media.toJson(), 'in': s.inMs, 'out': s.outMs}
      ..media = info
      ..inMs = 0
      ..outMs = info.durationMs;
    commit();
    toast('Reversed (sound is muted in reversed clips)');
  }

  void deleteSelected() {
    switch (selection.kind) {
      case Sel.segment:
        project.segments.removeWhere((s) => s.id == selection.id);
        position = position.clamp(0, math.max(0, project.durationMs - 1));
      case Sel.text:
        project.texts.removeWhere((t) => t.id == selection.id);
      case Sel.overlay:
        project.overlays.removeWhere((o) => o.id == selection.id);
      case Sel.audio:
        project.audios.removeWhere((a) => a.id == selection.id);
      case Sel.none:
        return;
    }
    selection = Selection.none;
    commit();
  }

  void duplicateSelected() {
    switch (selection.kind) {
      case Sel.segment:
        final i = project.segments.indexWhere((s) => s.id == selection.id);
        if (i < 0) return;
        final c = project.segments[i].clone();
        project.segments.insert(i + 1, c);
        selection = Selection(Sel.segment, c.id);
      case Sel.text:
        final t = selectedText!;
        final c = t.clone()..y = (t.y + 0.08).clamp(0.05, 0.95);
        project.texts.add(c);
        selection = Selection(Sel.text, c.id);
      case Sel.overlay:
        final o = selectedOverlay!;
        final c = o.clone()
          ..x = (o.x + 0.06).clamp(0.0, 1.0)
          ..y = (o.y + 0.06).clamp(0.0, 1.0);
        project.overlays.add(c);
        selection = Selection(Sel.overlay, c.id);
      case Sel.audio:
        final a = selectedAudio!;
        final c = a.clone()
          ..startMs = a.endMs(project.durationMs)
          ..loop = false;
        project.audios.add(c);
        selection = Selection(Sel.audio, c.id);
      case Sel.none:
        return;
    }
    commit();
  }

  void onDrag(Sel kind, String id, String side, double deltaMs, bool done) {
    if (done) {
      if (kind == Sel.segment) {
        commit();
        final i = project.segments.indexWhere((s) => s.id == id);
        if (i >= 0) {
          final s = project.segments[i];
          position = side == 'in' ? project.startOf(i) : project.startOf(i) + s.lengthMs - 1;
          _refreshPreview(now: true);
        }
      } else {
        commit(preview: kind != Sel.text);
      }
      return;
    }
    final total = math.max(project.durationMs, 500);
    final dm = deltaMs.round();
    setState(() {
      switch (kind) {
        case Sel.segment:
          final s = project.segments.where((x) => x.id == id).firstOrNull;
          if (s == null) return;
          final srcDelta = s.isImage ? deltaMs : deltaMs * s.speed;
          // A sped-up clip keeps enough of the original to stay visible on the timeline.
          final minSrc = math.max(minClipMs, (minSpedUpMs * s.speed).round());
          if (side == 'in') {
            if (s.isImage) {
              s.outMs = (s.outMs - srcDelta).round().clamp(s.inMs + 300, s.maxOutMs);
            } else {
              s.inMs = (s.inMs + srcDelta).round().clamp(0, math.max(0, s.outMs - minSrc));
            }
          } else {
            s.outMs = (s.outMs + srcDelta).round().clamp(math.min(s.maxOutMs, s.inMs + (s.isImage ? 300 : minSrc)), s.maxOutMs);
          }
        case Sel.text:
          final t = project.texts.where((x) => x.id == id).firstOrNull;
          if (t == null) return;
          if (side == 'in') {
            t.startMs = (t.startMs + dm).clamp(0, t.endMs - 300);
          } else if (side == 'out') {
            t.endMs = (t.endMs + dm).clamp(t.startMs + 300, total);
          } else {
            final len = t.endMs - t.startMs;
            t.startMs = (t.startMs + dm).clamp(0, math.max(0, total - len));
            t.endMs = t.startMs + len;
          }
        case Sel.overlay:
          final o = project.overlays.where((x) => x.id == id).firstOrNull;
          if (o == null) return;
          if (side == 'in') {
            final d = math.max(dm.clamp(-o.inMs, o.lengthMs - 300), -o.startMs);
            o.startMs += d;
            if (o.isImage) {
              o.outMs -= d;
            } else {
              o.inMs += d;
            }
          } else if (side == 'out') {
            o.outMs = (o.outMs + dm).clamp(o.inMs + 300, o.maxOutMs);
          } else {
            o.startMs = (o.startMs + dm).clamp(0, math.max(0, total - 300));
          }
        case Sel.audio:
          final a = project.audios.where((x) => x.id == id).firstOrNull;
          if (a == null) return;
          if (side == 'in') {
            final d = math.max(math.max(dm, -a.inMs), -a.startMs).clamp(-a.inMs, a.pieceMs - 300);
            a.startMs += d;
            a.inMs += d;
          } else if (side == 'out') {
            if (a.loop) {
              a.loop = false;
              a.outMs = a.inMs + math.min(a.pieceMs, total - a.startMs);
            }
            a.outMs = (a.outMs + dm).clamp(a.inMs + 300, a.media.durationMs);
          } else {
            a.startMs = (a.startMs + dm).clamp(0, math.max(0, total - 300));
          }
        case Sel.none:
          break;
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

  // Audio --------------------------------------------------------------------------------------------

  Future<void> addMusic() async {
    if (project.segments.isEmpty) return;
    final m = await Engine.pickAudio();
    if (m == null || !mounted) return;
    if (m.durationMs <= 0) {
      toast('That file has no sound Lossless Studio can read');
      return;
    }
    final hasMusic = project.audios.any((a) => !a.isVoice);
    final a = AudioItem(m, kind: 'music', startMs: hasMusic ? position : 0, loop: !hasMusic)
      ..duck = project.audios.any((x) => x.isVoice);
    project.audios.add(a);
    selection = Selection(Sel.audio, a.id);
    commit();
  }

  Future<void> replaceMusic(AudioItem a) async {
    final m = await Engine.pickAudio();
    if (m == null || !mounted) return;
    a
      ..media = m
      ..inMs = 0
      ..outMs = m.durationMs;
    commit();
  }

  /// Adds a recorded voice-over at [startMs]; music is turned down under it.
  void addVoice(MediaInfo m, int startMs) {
    final a = AudioItem(m, kind: 'voice', startMs: startMs, loop: false);
    project.audios.add(a);
    for (final x in project.audios) {
      if (!x.isVoice) x.duck = true;
    }
    selection = Selection(Sel.audio, a.id);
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
          IconButton(tooltip: 'Undo', icon: const Icon(Icons.undo), onPressed: canUndo ? undo : null),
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
      body: Stack(children: [
        SafeArea(
          top: false,
          child: Column(children: [
            Expanded(child: _preview()),
            _transport(),
            SizedBox(
              height: project.segments.isEmpty ? 140 : timelineHeightFor(project),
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
                      onDrag: onDrag,
                      onTransition: (i) => showTransitionSheet(this, i),
                    ),
            ),
            const SizedBox(height: 4),
            _toolbar(),
          ]),
        ),
        if (busy != null)
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black54,
              child: Center(
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: SizedBox(
                      width: 220,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text('$busy…', style: const TextStyle(fontSize: 16)),
                        const SizedBox(height: 12),
                        LinearProgressIndicator(value: busyProgress > 0 ? busyProgress : null),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }

  // Preview gestures move/resize the selected text or picture-in-picture layer.
  Object? _gestureTarget;
  double _gestureStartSize = 0;

  Rect _overlayRect(OverlayItem o, Size frame) {
    final w = o.size * frame.width, h = w / o.aspect;
    return Rect.fromCenter(center: Offset(o.x * frame.width, o.y * frame.height), width: w, height: h);
  }

  OverlayItem? _overlayAt(Offset p, Size frame) {
    for (final o in project.overlays.reversed) {
      if (position < o.startMs || position >= o.endMs) continue;
      if (_overlayRect(o, frame).inflate(8).contains(p)) return o;
    }
    return null;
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
                final o = t == null ? _overlayAt(d.localPosition, frame) : null;
                if (t != null) {
                  select(Selection(Sel.text, t.id));
                } else if (o != null) {
                  select(Selection(Sel.overlay, o.id));
                } else if (selection.kind == Sel.text || selection.kind == Sel.overlay) {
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
                Object? target = textAt(project.texts, position, d.localFocalPoint, frame);
                target ??= _overlayAt(d.localFocalPoint, frame);
                target ??= selectedText ?? selectedOverlay;
                _gestureTarget = target;
                if (target is TextItem) {
                  _gestureStartSize = target.size;
                  if (!selection.isText(target.id)) select(Selection(Sel.text, target.id));
                } else if (target is OverlayItem) {
                  _gestureStartSize = target.size;
                  if (!selection.isOverlay(target.id)) select(Selection(Sel.overlay, target.id));
                }
              },
              onScaleUpdate: (d) {
                final t = _gestureTarget;
                if (t == null) return;
                setState(() {
                  final dx = d.focalPointDelta.dx / frame.width, dy = d.focalPointDelta.dy / frame.height;
                  if (t is TextItem) {
                    t.x = (t.x + dx).clamp(0.0, 1.0);
                    t.y = (t.y + dy).clamp(0.0, 1.0);
                    if (d.pointerCount > 1) t.size = (_gestureStartSize * d.scale).clamp(0.02, 0.3);
                  } else if (t is OverlayItem) {
                    t.x = (t.x + dx).clamp(0.0, 1.0);
                    t.y = (t.y + dy).clamp(0.0, 1.0);
                    if (d.pointerCount > 1) t.size = (_gestureStartSize * d.scale).clamp(0.1, 1.0);
                  }
                });
              },
              onScaleEnd: (_) {
                final t = _gestureTarget;
                _gestureTarget = null;
                if (t is TextItem) commit(preview: false);
                if (t is OverlayItem) commit();
              },
              child: Stack(fit: StackFit.expand, children: [
                if (_texture != null && project.segments.isNotEmpty)
                  Texture(textureId: _texture!)
                else
                  const ColoredBox(color: Colors.black),
                CustomPaint(painter: TextLayerPainter(project.texts, position, selection.kind == Sel.text ? selection.id : null)),
                if (selectedOverlay != null)
                  CustomPaint(painter: _BoxPainter(_overlayRect(selectedOverlay!, frame))),
                if (_proxyProgress != null)
                  Positioned(
                    left: 8,
                    top: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(12)),
                      child: Text('Preparing the preview ${(_proxyProgress! * 100).round()}%',
                          style: const TextStyle(fontSize: 11, color: Colors.white)),
                    ),
                  ),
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

  List<_Tool> _tools() {
    final seg = selectedSegment;
    if (seg != null) {
      final i = project.segments.indexOf(seg);
      return [
        _Tool(Icons.content_cut, 'Split', split),
        if (!seg.isImage) _Tool(Icons.speed, 'Speed', () => showSpeedSheet(this, seg)),
        if (!seg.isImage) _Tool(seg.muted ? Icons.volume_off : Icons.volume_up, 'Volume', () => showVolumeSheet(this, seg)),
        _Tool(Icons.tune, 'Adjust', () => showAdjustSheet(this, seg)),
        _Tool(Icons.auto_fix_high, 'Effects', () => showEffectsSheet(this, seg)),
        _Tool(Icons.blur_on, 'Style', () => showStyleSheet(this, seg)),
        _Tool(Icons.crop, 'Zoom', () => showZoomSheet(this, seg)),
        if (seg.is360 || seg.view360 != null) _Tool(Icons.threesixty, '360° view', () => showView360Sheet(this, seg)),
        if (i < project.segments.length - 1) _Tool(Icons.auto_awesome_motion, 'Transition', () => showTransitionSheet(this, i)),
        _Tool(Icons.rotate_right, 'Rotate', () {
          seg.rotate = (seg.rotate + 90) % 360;
          commit();
        }),
        _Tool(Icons.flip, 'Flip', () {
          seg.flip = !seg.flip;
          commit();
        }),
        _Tool(seg.fill ? Icons.fit_screen : Icons.crop_free, seg.fill ? 'Fit' : 'Fill', () {
          seg.fill = !seg.fill;
          commit();
          toast(seg.fill ? 'Clip fills the frame (edges cropped)' : 'Whole clip fits the frame');
        }),
        if (!seg.isImage) _Tool(Icons.pause_circle_outline, 'Freeze', freezeFrame),
        if (!seg.isImage) _Tool(Icons.history, seg.isReversed ? 'Forwards' : 'Reverse', reverseSelected),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.swap_horiz, 'Reorder', () => showReorderSheet(this)),
        _Tool(Icons.info_outline, 'Info',
            () => showInfoSheet(this, seg.media, usedMs: seg.outMs - seg.inMs, timelineMs: seg.lengthMs, speed: seg.isImage ? 1 : seg.speed)),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    }
    final text = selectedText;
    if (text != null) {
      return [
        _Tool(Icons.edit, 'Edit', editText),
        _Tool(Icons.palette_outlined, 'Style', () => showTextStyleSheet(this, text)),
        _Tool(Icons.animation, 'Animation', () => showTextAnimationSheet(this, text)),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    }
    final ov = selectedOverlay;
    if (ov != null) {
      return [
        _Tool(Icons.opacity, 'Opacity', () => showOverlaySheet(this, ov)),
        if (!ov.isImage) _Tool(ov.muted ? Icons.volume_off : Icons.volume_up, 'Volume', () => showOverlaySheet(this, ov)),
        _Tool(Icons.info_outline, 'Info',
            () => showInfoSheet(this, ov.media, usedMs: ov.outMs - ov.inMs, timelineMs: ov.outMs - ov.inMs)),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    }
    final au = selectedAudio;
    if (au != null) {
      return [
        _Tool(Icons.volume_up, 'Volume', () => showAudioSheet(this, au)),
        if (!au.isVoice)
          _Tool(au.loop ? Icons.repeat_on : Icons.repeat, au.loop ? 'Loop on' : 'Loop off', () {
            au.loop = !au.loop;
            if (au.loop) au.outMs = au.media.durationMs;
            commit();
          }),
        if (!au.isVoice) _Tool(Icons.library_music_outlined, 'Replace', () => replaceMusic(au)),
        _Tool(Icons.info_outline, 'Info', () => showInfoSheet(this, au.media)),
        _Tool(Icons.copy, 'Duplicate', duplicateSelected),
        _Tool(Icons.delete_outline, 'Delete', deleteSelected),
      ];
    }
    return [
      _Tool(Icons.content_cut, 'Edit', () {
        if (project.segments.isEmpty) return;
        final (i, _) = project.locate(position);
        select(Selection(Sel.segment, project.segments[i].id));
      }),
      _Tool(Icons.add_photo_alternate_outlined, 'Add', addMedia),
      _Tool(Icons.title, 'Text', addText),
      _Tool(Icons.music_note_outlined, 'Audio', () => showAudioAddSheet(this)),
      _Tool(Icons.closed_caption_outlined, 'Captions', () => showCaptionsSheet(this)),
      _Tool(Icons.picture_in_picture_alt, 'Overlay', addOverlay),
      _Tool(Icons.aspect_ratio, 'Canvas', () => showCanvasSheet(this)),
      _Tool(Icons.swap_horiz, 'Reorder', () => showReorderSheet(this)),
    ];
  }

  Widget _toolbar() {
    final tools = _tools();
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

class _BoxPainter extends CustomPainter {
  final Rect rect;
  _BoxPainter(this.rect);
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
        rect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = Colors.white);
  }

  @override
  bool shouldRepaint(_BoxPainter old) => old.rect != rect;
}
