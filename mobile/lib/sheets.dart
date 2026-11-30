// Bottom sheets for the editor tools, and the export flow.

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'editor.dart';
import 'engine.dart';
import 'main.dart' show accent;
import 'model.dart';
import 'store.dart';
import 'text_paint.dart';

/// A tool sheet that leaves the preview visible and records one undo step when closed.
Future<void> _toolSheet(EditorScreenState ed, String title, Widget Function(StateSetter) body) async {
  await showModalBottomSheet<void>(
    context: ed.context,
    barrierColor: Colors.transparent,
    isScrollControlled: true,
    builder: (c) => StatefulBuilder(
      builder: (c, setSheet) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            body(setSheet),
          ]),
        ),
      ),
    ),
  );
  ed.commit();
}

Widget _slider({
  required String label,
  required double value,
  required double min,
  required double max,
  required String Function(double) format,
  required ValueChanged<double> onChanged,
  int? divisions,
}) {
  return Row(children: [
    SizedBox(width: 82, child: Text(label, style: const TextStyle(color: Colors.white70))),
    Expanded(
      child: Slider(value: value.clamp(min, max), min: min, max: max, divisions: divisions, label: format(value), onChanged: onChanged),
    ),
    SizedBox(width: 52, child: Text(format(value), textAlign: TextAlign.right)),
  ]);
}

String _x(double v) => '${v.toStringAsFixed(v < 1 ? 2 : 1)}x';

Future<void> showSpeedSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Speed', (set) {
      const presets = [0.25, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0];
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(
          label: 'Speed',
          value: s.speed,
          min: 0.25,
          max: 4,
          format: _x,
          onChanged: (v) {
            s.speed = (v * 20).round() / 20;
            set(() {});
            ed.live();
          },
        ),
        Wrap(spacing: 8, children: [
          for (final p in presets)
            ChoiceChip(
              label: Text(_x(p)),
              selected: s.speed == p,
              onSelected: (_) {
                s.speed = p;
                set(() {});
                ed.live();
              },
            ),
        ]),
        const SizedBox(height: 6),
        Text('Length: ${formatTime(s.lengthMs, tenths: true)}', style: const TextStyle(color: Colors.white54)),
      ]);
    });

Future<void> showVolumeSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Clip volume', (set) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(
          label: 'Volume',
          value: s.volume,
          min: 0,
          max: 2,
          format: (v) => '${(v * 100).round()}%',
          onChanged: (v) {
            s.volume = (v * 20).round() / 20;
            s.muted = false;
            set(() {});
            ed.live();
          },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Mute this clip'),
          value: s.muted,
          onChanged: (v) {
            s.muted = v;
            set(() {});
            ed.live();
          },
        ),
      ]);
    });

Future<void> showMusicVolumeSheet(EditorScreenState ed, Music m) => _toolSheet(ed, 'Music volume', (set) {
      return _slider(
        label: 'Volume',
        value: m.volume,
        min: 0,
        max: 1.5,
        format: (v) => '${(v * 100).round()}%',
        onChanged: (v) {
          m.volume = (v * 20).round() / 20;
          set(() {});
          ed.live();
        },
      );
    });

Future<void> showAdjustSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Adjust', (set) {
      String pct(double v) => '${(v * 100).round()}';
      Widget row(String label, double value, void Function(double) apply) => _slider(
            label: label,
            value: value,
            min: -1,
            max: 1,
            format: pct,
            onChanged: (v) {
              apply((v * 50).round() / 50);
              set(() {});
              ed.live();
            },
          );
      return Column(mainAxisSize: MainAxisSize.min, children: [
        row('Brightness', s.brightness, (v) => s.brightness = v * 0.5),
        row('Contrast', s.contrast, (v) => s.contrast = v * 0.5),
        row('Saturation', s.saturation, (v) => s.saturation = v),
        row('Warmth', s.warmth, (v) => s.warmth = v),
        Row(children: [
          TextButton.icon(
            onPressed: () {
              s.brightness = s.contrast = s.saturation = s.warmth = 0;
              set(() {});
              ed.live();
            },
            icon: const Icon(Icons.restart_alt),
            label: const Text('Reset'),
          ),
          const Spacer(),
          TextButton(
            onPressed: () {
              for (final o in ed.project.segments) {
                o.brightness = s.brightness;
                o.contrast = s.contrast;
                o.saturation = s.saturation;
                o.warmth = s.warmth;
              }
              ed.live();
              ed.toast('Applied to all clips');
            },
            child: const Text('Apply to all'),
          ),
        ]),
      ]);
    });

Future<void> showTextStyleSheet(EditorScreenState ed, TextItem t) => _toolSheet(ed, 'Text style', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final s in textStyles)
            ChoiceChip(label: Text(s[0].toUpperCase() + s.substring(1)), selected: t.style == s, onSelected: (_) => apply(() => t.style = s)),
        ]),
        const SizedBox(height: 12),
        Wrap(spacing: 10, runSpacing: 8, children: [
          for (final c in textColors)
            GestureDetector(
              onTap: () => apply(() => t.color = c),
              child: Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: Color(c),
                  shape: BoxShape.circle,
                  border: Border.all(color: t.color == c ? accent : Colors.white24, width: t.color == c ? 3 : 1),
                ),
              ),
            ),
        ]),
        const SizedBox(height: 8),
        _slider(
          label: 'Size',
          value: t.size,
          min: 0.02,
          max: 0.2,
          format: (v) => '${(v * 1000).round()}',
          onChanged: (v) => apply(() => t.size = v),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Bold'),
          value: t.bold,
          onChanged: (v) => apply(() => t.bold = v),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () {
              for (final o in ed.project.texts) {
                o
                  ..style = t.style
                  ..color = t.color
                  ..size = t.size
                  ..bold = t.bold;
              }
              ed.live();
              ed.toast('Style applied to all text');
            },
            child: const Text('Apply to all text'),
          ),
        ),
      ]);
    });

Future<void> showCanvasSheet(EditorScreenState ed) => _toolSheet(ed, 'Canvas', (set) {
      final p = ed.project;
      const names = {'original': 'Original', '9:16': '9:16 TikTok/Reels', '16:9': '16:9 YouTube', '1:1': '1:1 Square', '4:5': '4:5 Post', '3:4': '3:4'};
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final a in aspects.keys)
            ChoiceChip(
              label: Text(names[a] ?? a),
              selected: p.aspect == a,
              onSelected: (_) {
                p.aspect = a;
                set(() {});
                ed.live();
              },
            ),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          const Text('All clips:', style: TextStyle(color: Colors.white70)),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () {
              for (final s in p.segments) {
                s.fill = false;
              }
              ed.live();
            },
            child: const Text('Fit'),
          ),
          TextButton(
            onPressed: () {
              for (final s in p.segments) {
                s.fill = true;
              }
              ed.live();
            },
            child: const Text('Fill'),
          ),
        ]),
        Text('Fit shows the whole picture with bars; Fill crops it to cover the frame.',
            style: const TextStyle(color: Colors.white54, fontSize: 12)),
      ]);
    });

Future<void> showReorderSheet(EditorScreenState ed) async {
  final p = ed.project;
  await showModalBottomSheet<void>(
    context: ed.context,
    builder: (c) => StatefulBuilder(
      builder: (c, set) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Hold and drag to reorder', style: TextStyle(fontWeight: FontWeight.w700)),
          SizedBox(
            height: 120,
            child: ReorderableListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(12),
              onReorderItem: (from, to) {
                final s = p.segments.removeAt(from);
                p.segments.insert(to, s);
                set(() {});
              },
              children: [
                for (var i = 0; i < p.segments.length; i++)
                  Container(
                    key: ValueKey(p.segments[i].id),
                    width: 76,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    child: Column(children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: SizedBox(
                          width: 76,
                          height: 64,
                          child: Builder(builder: (_) {
                            final s = p.segments[i];
                            final img = Thumbs.get(s.media.uri, s.inMs);
                            return img == null
                                ? const ColoredBox(color: Colors.white12)
                                : Image.memory(img, fit: BoxFit.cover, gaplessPlayback: true);
                          }),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text('${i + 1} · ${formatTime(p.segments[i].lengthMs)}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                    ]),
                  ),
              ],
            ),
          ),
        ]),
      ),
    ),
  );
  ed.commit();
}

// ---------------------------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------------------------

Future<void> showExportSheet(EditorScreenState ed) async {
  final p = ed.project;
  var res = p.resolution;
  String? planText;
  bool lossless = false;
  var token = 0;

  Future<void> replan(StateSetter set) async {
    final my = ++token;
    planText = null;
    final (w, h) = p.canvas(res);
    final dummyTexts = [
      for (final t in p.texts) {'png': '', 'start': t.startMs, 'end': t.endMs, 'x': 0, 'y': 0, 'wf': 0}
    ];
    try {
      final (mode, reason) =
          await Engine.plan(p.spec(w, h, texts: dummyTexts, original: p.aspect == 'original' && res == 'original'));
      if (my != token) return;
      lossless = mode != 'encode';
      planText = switch (mode) {
        'copy' => 'Lossless: your clips are joined without re-encoding. Quality is exactly the original.',
        'smart_trim' => 'Lossless: the clip is copied without re-encoding. Only a moment at the cut may be re-encoded.',
        _ => 'Re-encoded in high quality. Reason: $reason.',
      };
    } catch (e) {
      planText = 'Could not check the clips: $e';
    }
    set(() {});
  }

  final go = await showModalBottomSheet<bool>(
    context: ed.context,
    isScrollControlled: true,
    builder: (c) => StatefulBuilder(builder: (c, set) {
      if (planText == null && token == 0) replan(set);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Export', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            const Text('Resolution', style: TextStyle(color: Colors.white70)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final r in resolutions.keys.where((r) {
                // Only offer sizes smaller than the original: no duplicates, no upscaling.
                if (r == 'original') return true;
                final (ow, oh) = p.canvas('original');
                final (w, h) = p.canvas(r);
                return math.min(w, h) < math.min(ow, oh);
              }))
                Builder(builder: (_) {
                  final (w, h) = p.canvas(r);
                  final name = r == 'original' ? 'Original' : (r == '2160' ? '4K' : '${r}p');
                  return ChoiceChip(
                    label: Text('$name · $w×$h'),
                    selected: res == r,
                    onSelected: (_) {
                      res = r;
                      set(() {});
                      replan(set);
                    },
                  );
                }),
            ]),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: (lossless ? Colors.green : Colors.blueGrey).withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(10),
              ),
              child: planText == null
                  ? const Row(children: [
                      SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      SizedBox(width: 10),
                      Text('Checking your clips…'),
                    ])
                  : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(lossless ? Icons.verified : Icons.high_quality, color: lossless ? Colors.greenAccent : Colors.white70),
                      const SizedBox(width: 10),
                      Expanded(child: Text(planText!)),
                    ]),
            ),
            const SizedBox(height: 8),
            Text('${formatTime(p.durationMs)} · saved to ${Platform.isIOS ? 'Photos' : 'your gallery in Movies/Lossless Studio'}',
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('exportGo'),
                onPressed: () => Navigator.pop(c, true),
                style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                child: const Text('Export video', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
          ]),
        ),
      );
    }),
  );
  if (go != true || !ed.mounted) return;
  if (res != p.resolution) {
    p.resolution = res;
    ed.commit(preview: false);
  }
  final (w, h) = p.canvas(res);
  final dir = await Store.tempDir('texts');
  final texts = [for (final t in p.texts) await renderTextPng(t, w, dir)];
  final spec = p.spec(w, h, texts: texts, original: p.aspect == 'original' && res == 'original');
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final safe = p.name.replaceAll(RegExp(r'[^\w\- ]+'), '').trim().replaceAll(' ', '_');
  final name = '${safe.isEmpty ? 'LosslessStudio' : safe}_${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}.mp4';
  if (!ed.mounted) return;
  await showDialog<void>(
    context: ed.context,
    barrierDismissible: false,
    builder: (_) => _ExportDialog(spec: spec, name: name),
  );
}

class _ExportDialog extends StatefulWidget {
  final String spec, name;
  const _ExportDialog({required this.spec, required this.name});
  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  double _progress = 0;
  String? _uri, _how, _error;
  StreamSubscription? _sub;
  final _watch = Stopwatch()..start();

  @override
  void initState() {
    super.initState();
    _sub = Engine.events.listen((e) {
      switch (e['type']) {
        case 'exportProgress':
          setState(() => _progress = (e['progress'] as num).toDouble());
        case 'exportDone':
          setState(() {
            _uri = e['uri'] as String;
            _how = e['how'] as String?;
          });
        case 'exportError':
          setState(() => _error = e['message'] as String?);
      }
    });
    Engine.export(widget.spec, widget.name).catchError((Object e) {
      if (mounted) setState(() => _error = '$e');
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final done = _uri != null;
    final secs = _watch.elapsed.inSeconds;
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(_error != null ? 'Export failed' : (done ? (Platform.isIOS ? 'Saved to Photos' : 'Saved to your gallery') : 'Exporting…')),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (_error != null)
            Text(_error!)
          else if (done) ...[
            Row(children: [
              const Icon(Icons.check_circle, color: Colors.greenAccent),
              const SizedBox(width: 8),
              Expanded(child: Text(widget.name, style: const TextStyle(fontSize: 13))),
            ]),
            const SizedBox(height: 8),
            Text(
              switch (_how) {
                'lossless' => 'Lossless: copied without re-encoding.',
                'smart' => 'Lossless smart cut: only the cut point was re-encoded.',
                'encoded-sdr' => 'Re-encoded. This phone cannot record HDR, so colours were converted to standard range.',
                _ => 'Re-encoded in high quality.',
              },
              style: const TextStyle(color: Colors.white70),
            ),
          ] else ...[
            LinearProgressIndicator(value: _progress > 0 ? _progress : null),
            const SizedBox(height: 10),
            Text('${(_progress * 100).round()}%  ·  ${secs}s', style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 4),
            const Text('Keep the app open until it finishes.', style: TextStyle(color: Colors.white54, fontSize: 12)),
          ],
        ]),
        actions: [
          if (!done && _error == null)
            TextButton(
              onPressed: () {
                Engine.cancelExport();
                Navigator.pop(context);
              },
              child: const Text('Cancel'),
            ),
          if (done) ...[
            TextButton(onPressed: () => Engine.open(_uri!), child: const Text('Play')),
            TextButton(onPressed: () => Engine.share(_uri!), child: const Text('Share')),
          ],
          if (done || _error != null) FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
        ],
      ),
    );
  }
}
