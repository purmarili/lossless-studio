// Bottom sheets for the editor tools, and the export flow.

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'editor.dart';
import 'engine.dart';
import 'eta.dart';
import 'gif.dart';
import 'gif_export.dart';
import 'main.dart' show accent, askText;
import 'model.dart';
import 'spec.dart';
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
        child: SingleChildScrollView(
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

/// What is known about a clip's file: size, resolution, length and so on.
Future<void> showInfoSheet(EditorScreenState ed, MediaInfo m, {int? usedMs, int? timelineMs, double speed = 1}) async {
  Map<String, dynamic> details = const {};
  try {
    details = await Engine.details(m.uri);
  } catch (_) {
    // The file cannot be read right now: show what the project remembers.
  }
  if (!ed.mounted) return;
  final rows = infoRows(m, details, usedMs: usedMs, timelineMs: timelineMs, speed: speed);
  await showModalBottomSheet<void>(
    context: ed.context,
    isScrollControlled: true,
    builder: (c) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Info', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          for (final (label, value) in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 120, child: Text(label, style: const TextStyle(color: Colors.white70))),
                Expanded(child: SelectableText(value, key: Key('info-$label'))),
              ]),
            ),
        ]),
      ),
    ),
  );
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
    SizedBox(width: 92, child: Text(label, style: const TextStyle(color: Colors.white70))),
    Expanded(
      child: Slider(value: value.clamp(min, max), min: min, max: max, divisions: divisions, label: format(value), onChanged: onChanged),
    ),
    SizedBox(width: 52, child: Text(format(value), textAlign: TextAlign.right)),
  ]);
}

Widget _chips<T>(Map<T, String> options, T selected, void Function(T) onSelected) => Wrap(spacing: 8, runSpacing: 4, children: [
      for (final e in options.entries)
        ChoiceChip(label: Text(e.value), selected: e.key == selected, onSelected: (_) => onSelected(e.key)),
    ]);

String _x(double v) => '${v.toStringAsFixed(v < 2 ? 2 : (v < 10 && v != v.roundToDouble()) ? 1 : 0)}x';
String _pct(double v) => '${(v * 100).round()}%';
String _secs(double ms) => ms <= 0 ? 'Off' : '${(ms / 1000).toStringAsFixed(1)}s';

// Clip ------------------------------------------------------------------------------------------

/// Slider position 0..1 for a speed, on a logarithmic scale (0.25x .. 200x fits one slider).
double _speedPos(double v) => math.log(v / minSpeed) / math.log(maxSpeed / minSpeed);

/// The speed at slider position [t], rounded to a step that suits its size.
double _speedAt(double t) {
  final v = minSpeed * math.pow(maxSpeed / minSpeed, t);
  final step = v < 2 ? 0.05 : v < 10 ? 0.5 : v < 40 ? 1.0 : 5.0;
  return ((v / step).round() * step).clamp(minSpeed, maxSpeed).toDouble();
}

Future<void> showSpeedSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Speed', (set) {
      const presets = [0.25, 0.5, 1.0, 1.5, 2.0, 4.0, 8.0, 16.0, 32.0, 100.0];
      final limit = s.speedLimit;
      void apply(double v) {
        s.speed = math.min(v, limit);
        set(() {});
        ed.live();
      }

      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        _slider(
          label: 'Speed',
          value: _speedPos(s.speed.clamp(minSpeed, maxSpeed).toDouble()),
          min: 0,
          max: 1,
          format: (t) => _x(_speedAt(t) == _speedAt(_speedPos(s.speed)) ? s.speed : _speedAt(t)),
          onChanged: (t) => apply(_speedAt(t)),
        ),
        Wrap(spacing: 8, children: [
          for (final p in presets)
            if (p <= limit)
              ChoiceChip(label: Text(_x(p)), selected: s.speed == p, onSelected: (_) => apply(p)),
        ]),
        const SizedBox(height: 6),
        Text('Length: ${formatTime(s.lengthMs, tenths: true)}', style: const TextStyle(color: Colors.white54)),
        if (s.isTimelapse)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'Time-lapse: above 8x the clip plays without its own sound. Music and voice-overs you add keep '
              'their normal speed. Export has to read the whole original, so a long recording takes a while.',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
      ]);
    });

Future<void> showVolumeSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Clip sound', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      final maxFade = math.min(5000, s.lengthMs ~/ 2).toDouble();
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(
            label: 'Fade in', value: s.audioFadeInMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => s.audioFadeInMs = (v / 100).round() * 100)),
        _slider(
            label: 'Fade out', value: s.audioFadeOutMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => s.audioFadeOutMs = (v / 100).round() * 100)),
        _slider(
            label: 'Reduce noise', value: s.denoise, min: 0, max: 1, format: (v) => v == 0 ? 'Off' : _pct(v),
            onChanged: (v) => apply(() => s.denoise = (v * 10).round() / 10)),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Mute this clip'),
          value: s.muted,
          onChanged: (v) => apply(() => s.muted = v),
        ),
      ]);
    });

Future<void> showAdjustSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Adjust', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      String num(double v) => '${(v * 100).round()}';
      Widget row(String label, double value, void Function(double) f) => _slider(
          label: label, value: value, min: -1, max: 1, format: num,
          onChanged: (v) => apply(() {
                f((v * 50).round() / 50);
                s.look = 'custom';
              }));
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Looks', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 6),
        _chips(lookNames, s.look, (k) => apply(() => s.applyLook(k))),
        const SizedBox(height: 10),
        row('Brightness', s.brightness * 2, (v) => s.brightness = v / 2),
        row('Contrast', s.contrast * 2, (v) => s.contrast = v / 2),
        row('Saturation', s.saturation, (v) => s.saturation = v),
        row('Warmth', s.warmth, (v) => s.warmth = v),
        Row(children: [
          TextButton.icon(
            onPressed: () => apply(() => s.applyLook('none')),
            icon: const Icon(Icons.restart_alt),
            label: const Text('Reset'),
          ),
          const Spacer(),
          TextButton(
            onPressed: () {
              for (final o in ed.project.segments) {
                o
                  ..brightness = s.brightness
                  ..contrast = s.contrast
                  ..saturation = s.saturation
                  ..warmth = s.warmth
                  ..look = s.look;
              }
              ed.live();
              ed.toast('Applied to all clips');
            },
            child: const Text('Apply to all'),
          ),
        ]),
      ]);
    });

Future<void> showEffectsSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Effects', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      final maxFade = math.min(5000, s.lengthMs ~/ 2).toDouble();
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(
            label: 'Fade in', value: s.fadeInMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => s.fadeInMs = (v / 100).round() * 100)),
        _slider(
            label: 'Fade out', value: s.fadeOutMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => s.fadeOutMs = (v / 100).round() * 100)),
        _slider(label: 'Blur', value: s.blur, min: 0, max: 1, format: _pct, onChanged: (v) => apply(() => s.blur = (v * 20).round() / 20)),
        _slider(
            label: 'Sharpen', value: s.sharpen, min: 0, max: 1, format: _pct,
            onChanged: (v) => apply(() => s.sharpen = (v * 20).round() / 20)),
        _slider(
            label: 'Vignette', value: s.vignette, min: 0, max: 1, format: _pct,
            onChanged: (v) => apply(() => s.vignette = (v * 20).round() / 20)),
        if (!s.isImage)
          SwitchListTile(
            key: const Key('stabilize'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Stabilize'),
            subtitle: const Text('Smooths out shaky footage (crops the edges slightly)'),
            value: s.stab != null,
            onChanged: (on) async {
              if (!on) {
                apply(() => s.stab = null);
                return;
              }
              Navigator.of(ed.context).pop();
              final data = await ed.runBusy('Stabilizing', () => Engine.stabilize(s.media.uri));
              if (data != null) {
                s.stab = data;
                ed.commit();
                ed.toast('Stabilized');
              }
            },
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => apply(() {
              s
                ..stab = null
                ..fadeInMs = 0
                ..fadeOutMs = 0
                ..blur = 0
                ..sharpen = 0
                ..vignette = 0;
            }),
            icon: const Icon(Icons.restart_alt),
            label: const Text('Reset'),
          ),
        ),
      ]);
    });

/// A look for the whole clip (glitch, VHS, film grain ...) and pixelation.
Future<void> showStyleSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Style', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final e in styles.entries)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('fx-${e.key}'),
                  label: Text(e.value),
                  selected: s.fx == e.key,
                  onSelected: (_) => apply(() => s.fx = e.key),
                ),
              ),
          ]),
        ),
        Row(children: [
          Expanded(
            child: stylesWithoutAmount.contains(s.fx)
                ? const SizedBox(height: 48)
                : _slider(
                    label: 'Strength', value: s.fxAmount, min: 0, max: 1, format: _pct,
                    onChanged: (v) => apply(() => s.fxAmount = (v * 20).round() / 20)),
          ),
          TextButton(
            key: const Key('fxAll'),
            onPressed: () {
              for (final o in ed.project.segments) {
                o
                  ..fx = s.fx
                  ..fxAmount = s.fxAmount;
              }
              ed.live();
              ed.toast(s.fx == 'none' ? 'No clip has a style now' : 'All clips: ${styles[s.fx]}');
            },
            child: const Text('All clips'),
          ),
        ]),
        _slider(
            label: 'Volume', value: s.volume, min: 0, max: 2, format: _pct,
            onChanged: (v) => apply(() {
                  s.volume = (v * 20).round() / 20;
                  s.muted = false;
                })),
        const SizedBox(height: 4),
        Builder(builder: (_) {
          final (w, h) = ed.project.canvas();
          final (cols, rows) = pixelGrid(math.max(1, s.pixels), w, h);
          return Text(
            s.pixels == 0
                ? 'Pixelate: the whole picture in as few pixels as you like'
                : 'Pixelate: ${s.pixels} pixel${s.pixels == 1 ? '' : 's'} ($cols × $rows)',
            key: const Key('pixelsNote'),
            style: const TextStyle(color: Colors.white70),
          );
        }),
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final n in [0, ...pixelPresets])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('pixels$n'),
                  label: Text(n == 0 ? 'Off' : '$n'),
                  selected: s.pixels == n,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => apply(() => s.pixels = n),
                ),
              ),
          ]),
        ),
        Row(children: [
          TextButton.icon(
            key: const Key('pixelsOther'),
            icon: const Icon(Icons.edit, size: 18),
            label: const Text('Any number'),
            onPressed: () async {
              final text = await askText(ed.context, 'How many pixels? (1 to $maxPixels)', s.pixels > 0 ? '${s.pixels}' : '', action: 'Set');
              final n = int.tryParse((text ?? '').trim());
              if (n == null) return;
              apply(() => s.pixels = n.clamp(0, maxPixels).toInt());
            },
          ),
          const Spacer(),
          TextButton(
            key: const Key('pixelsAll'),
            onPressed: () {
              for (final o in ed.project.segments) {
                o.pixels = s.pixels;
              }
              ed.live();
              ed.toast(s.pixels == 0 ? 'Pixelate is off for all clips' : 'All clips are pixelated');
            },
            child: const Text('All clips'),
          ),
        ]),
      ]);
    });

/// Zoom / pan ("Ken Burns") and crop.
Future<void> showZoomSheet(EditorScreenState ed, Segment s) => _toolSheet(ed, 'Zoom & crop', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      final z = s.zoom;
      void preset(double s0, double x0, double y0, double s1, double x1, double y1) => apply(() {
            z
              ..s0 = s0
              ..x0 = x0
              ..y0 = y0
              ..s1 = s1
              ..x1 = x1
              ..y1 = y1;
          });
      Widget section(String title, double sc, double px, double py, void Function(double, double, double) f) =>
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(color: Colors.white70)),
            _slider(label: 'Zoom', value: sc, min: 1, max: 3, format: _x, onChanged: (v) => apply(() => f((v * 20).round() / 20, px, py))),
            _slider(label: 'Left / right', value: px, min: -1, max: 1, format: (v) => (v * 100).round().toString(),
                onChanged: (v) => apply(() => f(sc, (v * 20).round() / 20, py))),
            _slider(label: 'Up / down', value: py, min: -1, max: 1, format: (v) => (v * 100).round().toString(),
                onChanged: (v) => apply(() => f(sc, px, (v * 20).round() / 20))),
          ]);
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, runSpacing: 4, children: [
          ActionChip(label: const Text('Off'), onPressed: () => preset(1, 0, 0, 1, 0, 0)),
          ActionChip(label: const Text('Zoom in'), onPressed: () => preset(1, 0, 0, 1.35, 0, 0)),
          ActionChip(label: const Text('Zoom out'), onPressed: () => preset(1.35, 0, 0, 1, 0, 0)),
          ActionChip(label: const Text('Pan right'), onPressed: () => preset(1.3, -1, 0, 1.3, 1, 0)),
          ActionChip(label: const Text('Pan left'), onPressed: () => preset(1.3, 1, 0, 1.3, -1, 0)),
          ActionChip(label: const Text('Crop'), onPressed: () => preset(1.5, 0, 0, 1.5, 0, 0)),
        ]),
        const SizedBox(height: 8),
        section('Start', z.s0, z.x0, z.y0, (sc, px, py) {
          z
            ..s0 = sc
            ..x0 = px
            ..y0 = py;
        }),
        section('End', z.s1, z.x1, z.y1, (sc, px, py) {
          z
            ..s1 = sc
            ..x1 = px
            ..y1 = py;
        }),
        const Text('Same start and end = a crop. Different = a slow zoom or pan.',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
      ]);
    });

/// 360° clips: where to look, how wide, or a tiny planet.
Future<void> showView360Sheet(EditorScreenState ed, Segment s) => _toolSheet(ed, '360° view', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      final v = s.view360;
      String deg(double x) => '${x.round()}°';
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        SwitchListTile(
          key: const Key('view360'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Show as a normal video'),
          subtitle: const Text('Choose where to look in the 360° picture'),
          value: v != null,
          onChanged: (on) => apply(() => s.view360 = on ? View360() : null),
        ),
        if (v != null) ...[
          _chips(view360Modes, v.mode, (k) => apply(() => v.mode = k)),
          const SizedBox(height: 8),
          _slider(label: 'Left / right', value: v.yaw, min: -180, max: 180, format: deg, onChanged: (x) => apply(() => v.yaw = x.roundToDouble())),
          _slider(label: 'Up / down', value: v.pitch, min: -90, max: 90, format: deg, onChanged: (x) => apply(() => v.pitch = x.roundToDouble())),
          _slider(label: 'Tilt', value: v.roll, min: -180, max: 180, format: deg, onChanged: (x) => apply(() => v.roll = x.roundToDouble())),
          if (v.mode != 'planet')
            _slider(label: 'Field of view', value: v.fov, min: 40, max: 140, format: deg, onChanged: (x) => apply(() => v.fov = x.roundToDouble())),
          const Text('Stitched 360° files (equirectangular) only. Export raw two-lens footage from the camera app first.',
              style: TextStyle(color: Colors.white54, fontSize: 12)),
        ],
      ]);
    });

Future<void> showTransitionSheet(EditorScreenState ed, int index) {
  final p = ed.project;
  final s = p.segments[index];
  final maxMs = math.max(200, math.min(p.segments[index].lengthMs, p.segments[index + 1].lengthMs) ~/ 2).toDouble();
  return _toolSheet(ed, 'Transition', (set) {
    void apply(VoidCallback f) {
      f();
      set(() {});
      ed.live();
    }

    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      _chips(transitionNames, s.transition, (k) => apply(() => s.transition = k)),
      const SizedBox(height: 8),
      if (s.transition != 'none')
        _slider(
            label: 'Duration', value: math.min(s.transitionMs.toDouble(), maxMs), min: 200, max: math.max(201, maxMs),
            format: (v) => '${(v / 1000).toStringAsFixed(1)}s',
            onChanged: (v) => apply(() => s.transitionMs = (v / 100).round() * 100)),
      Align(
        alignment: Alignment.centerRight,
        child: TextButton(
          onPressed: () {
            for (final o in p.segments) {
              o
                ..transition = s.transition
                ..transitionMs = s.transitionMs;
            }
            ed.live();
            ed.toast('Transition applied to every join');
          },
          child: const Text('Apply to all'),
        ),
      ),
    ]);
  });
}

// Text ------------------------------------------------------------------------------------------

Future<void> showTextStyleSheet(EditorScreenState ed, TextItem t) => _toolSheet(ed, 'Text style', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        _chips({for (final s in textStyles) s: s[0].toUpperCase() + s.substring(1)}, t.style, (k) => apply(() => t.style = k)),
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
        _slider(label: 'Size', value: t.size, min: 0.02, max: 0.2, format: (v) => '${(v * 1000).round()}', onChanged: (v) => apply(() => t.size = v)),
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

Future<void> showTextAnimationSheet(EditorScreenState ed, TextItem t) => _toolSheet(ed, 'Text animation', (set) {
      void apply(VoidCallback f, {bool replay = true}) {
        f();
        set(() {});
        ed.live();
        if (replay) {
          // Show the animation: jump to just before the text appears.
          ed.position = t.startMs;
          ed.seekTo(t.startMs);
        }
      }

      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('In', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 6),
        _chips(textAnimations, t.animIn, (k) => apply(() => t.animIn = k)),
        const SizedBox(height: 12),
        const Text('Out', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 6),
        _chips(textAnimations, t.animOut, (k) => apply(() => t.animOut = k)),
        const SizedBox(height: 8),
        _slider(
            label: 'Duration', value: t.animMs.toDouble(), min: 150, max: 1500,
            format: (v) => '${(v / 1000).toStringAsFixed(1)}s',
            onChanged: (v) => apply(() => t.animMs = (v / 50).round() * 50, replay: false)),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () {
              for (final o in ed.project.texts) {
                o
                  ..animIn = t.animIn
                  ..animOut = t.animOut
                  ..animMs = t.animMs;
              }
              ed.live();
              ed.toast('Animation applied to all text');
            },
            child: const Text('Apply to all text'),
          ),
        ),
      ]);
    });

// Overlays and audio ------------------------------------------------------------------------------

Future<void> showOverlaySheet(EditorScreenState ed, OverlayItem o) => _toolSheet(ed, 'Overlay', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(label: 'Opacity', value: o.opacity, min: 0.1, max: 1, format: _pct, onChanged: (v) => apply(() => o.opacity = (v * 20).round() / 20)),
        _slider(label: 'Size', value: o.size, min: 0.1, max: 1, format: _pct, onChanged: (v) => apply(() => o.size = (v * 50).round() / 50)),
        if (!o.isImage) ...[
          _slider(
              label: 'Volume', value: o.volume, min: 0, max: 2, format: _pct,
              onChanged: (v) => apply(() {
                    o.volume = (v * 20).round() / 20;
                    o.muted = false;
                  })),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Mute'),
            value: o.muted,
            onChanged: (v) => apply(() => o.muted = v),
          ),
        ],
        const Text('Drag on the preview to move it, pinch to resize.', style: TextStyle(color: Colors.white54, fontSize: 12)),
      ]);
    });

Future<void> showAudioSheet(EditorScreenState ed, AudioItem a) => _toolSheet(ed, a.isVoice ? 'Voice-over' : 'Music', (set) {
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      final len = a.endMs(ed.project.durationMs) - a.startMs;
      final maxFade = math.max(100, math.min(8000, len ~/ 2)).toDouble();
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _slider(label: 'Volume', value: a.volume, min: 0, max: 2, format: _pct, onChanged: (v) => apply(() => a.volume = (v * 20).round() / 20)),
        _slider(
            label: 'Fade in', value: a.fadeInMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => a.fadeInMs = (v / 100).round() * 100)),
        _slider(
            label: 'Fade out', value: a.fadeOutMs.toDouble(), min: 0, max: maxFade, format: _secs,
            onChanged: (v) => apply(() => a.fadeOutMs = (v / 100).round() * 100)),
        _slider(
            label: 'Reduce noise', value: a.denoise, min: 0, max: 1, format: (v) => v == 0 ? 'Off' : _pct(v),
            onChanged: (v) => apply(() => a.denoise = (v * 10).round() / 10)),
        if (!a.isVoice)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Lower during voice-over'),
            subtitle: const Text('Ducking: music gets quieter while someone speaks'),
            value: a.duck,
            onChanged: (v) => apply(() => a.duck = v),
          ),
      ]);
    });

Future<void> showAudioAddSheet(EditorScreenState ed) async {
  final choice = await showModalBottomSheet<String>(
    context: ed.context,
    builder: (c) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
            leading: const Icon(Icons.library_music_outlined),
            title: const Text('Music or sound'),
            subtitle: const Text('From your files'),
            onTap: () => Navigator.pop(c, 'music')),
        ListTile(
            leading: const Icon(Icons.mic_none),
            title: const Text('Voice-over'),
            subtitle: const Text('Record while the video plays'),
            onTap: () => Navigator.pop(c, 'voice')),
      ]),
    ),
  );
  if (choice == 'music') await ed.addMusic();
  if (choice == 'voice') await showVoiceSheet(ed);
}

/// Records a voice-over from the playhead while the (muted) video plays.
Future<void> showVoiceSheet(EditorScreenState ed) async {
  if (ed.project.segments.isEmpty) return;
  if (!await Engine.voicePermission()) {
    ed.toast('Allow microphone access to record a voice-over');
    return;
  }
  if (!ed.mounted) return;
  await showModalBottomSheet<void>(
    context: ed.context,
    barrierColor: Colors.transparent,
    isDismissible: false,
    enableDrag: false,
    builder: (_) => _VoiceSheet(ed: ed),
  );
}

class _VoiceSheet extends StatefulWidget {
  final EditorScreenState ed;
  const _VoiceSheet({required this.ed});
  @override
  State<_VoiceSheet> createState() => _VoiceSheetState();
}

class _VoiceSheetState extends State<_VoiceSheet> {
  bool _recording = false;
  bool _finished = false; // closed through _stop (not the system Back button)
  int _startMs = 0;
  final _clock = Stopwatch();
  Timer? _tick;

  Future<void> _start() async {
    final ed = widget.ed;
    // At the end of the video, playing starts again from the beginning.
    _startMs = ed.position >= ed.project.durationMs - 50 ? 0 : ed.position;
    try {
      await Engine.voiceStart();
    } catch (e) {
      ed.toast('Could not start recording: $e');
      return;
    }
    await Engine.previewVolume(0); // the speaker would be recorded too
    if (!ed.playing) ed.togglePlay();
    _clock
      ..reset()
      ..start();
    _tick = Timer.periodic(const Duration(milliseconds: 200), (_) => setState(() {}));
    setState(() => _recording = true);
  }

  Future<void> _stop({bool keep = true}) async {
    final ed = widget.ed;
    _finished = true;
    _tick?.cancel();
    _clock.stop();
    if (ed.playing) ed.togglePlay();
    await Engine.previewVolume(1);
    if (keep && _recording) {
      final m = await Engine.voiceStop();
      if (m != null && m.durationMs > 0) ed.addVoice(m, _startMs);
    } else {
      await Engine.voiceCancel();
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    _tick?.cancel();
    if (!_finished) {
      // Closed with the system Back button: stop the microphone and give the sound back.
      final ed = widget.ed;
      if (_recording && ed.mounted && ed.playing) ed.togglePlay();
      Engine.voiceCancel().catchError((_) {});
      Engine.previewVolume(1).catchError((_) {});
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Voice-over', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(_recording ? 'Recording… ${formatTime(_clock.elapsedMilliseconds, tenths: true)}' : 'Starts at the playhead. Video sound is muted while you record.',
              textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 16),
          GestureDetector(
            key: const Key('recordButton'),
            onTap: _recording ? _stop : _start,
            child: Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 4)),
              child: Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: _recording ? 28 : 56,
                  height: _recording ? 28 : 56,
                  decoration: BoxDecoration(
                    color: Colors.redAccent,
                    borderRadius: BorderRadius.circular(_recording ? 6 : 28),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: () => _stop(keep: false), child: Text(_recording ? 'Discard' : 'Cancel')),
        ]),
      ),
    );
  }
}

// Project -----------------------------------------------------------------------------------------

Future<void> showCanvasSheet(EditorScreenState ed) => _toolSheet(ed, 'Canvas', (set) {
      final p = ed.project;
      void apply(VoidCallback f) {
        f();
        set(() {});
        ed.live();
      }

      const names = {'original': 'Original', '9:16': '9:16 TikTok/Reels', '16:9': '16:9 YouTube', '1:1': '1:1 Square', '4:5': '4:5 Post', '3:4': '3:4'};
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        _chips({for (final a in aspects.keys) a: names[a] ?? a}, p.aspect, (k) => apply(() => p.aspect = k)),
        const SizedBox(height: 12),
        const Text('Background behind clips', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 6),
        _chips({'black': 'Black', 'blur': 'Blurred'}, p.background, (k) => apply(() => p.background = k)),
        const SizedBox(height: 10),
        Row(children: [
          const Text('All clips:', style: TextStyle(color: Colors.white70)),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () => apply(() {
              for (final s in p.segments) {
                s.fill = false;
              }
            }),
            child: const Text('Fit'),
          ),
          TextButton(
            onPressed: () => apply(() {
              for (final s in p.segments) {
                s.fill = true;
              }
            }),
            child: const Text('Fill'),
          ),
        ]),
        const Text('Fit shows the whole picture; Fill crops it to cover the frame.',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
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
  int? sizeBytes; // estimate of the exported file
  var freeBytes = -1;
  var quality = p.quality;
  var customMbps = p.customMbps;
  var format = p.format;
  final (canvasW, canvasH) = p.canvas('original');
  final widths = gifWidthChoices(canvasW);
  // The width chosen last time, or the nearest one this picture allows.
  var gifWidth = widths.reduce((a, b) => (a - p.gifWidth).abs() <= (b - p.gifWidth).abs() ? a : b);
  var gifFps = p.gifFps;
  var gifLoop = p.gifLoop;
  final (hevc, sourceBitrate) = exportSource(p);
  // The iPhone's encoder chooses its own rate; the app can only hold it below a limit. So
  // there "Automatic" is already the highest quality, and the other choices are limits.
  final ios = Platform.isIOS;
  final choices = {
    for (final e in qualities.entries)
      if (!(ios && e.key == 'high')) e.key: ios && e.key == 'auto' ? 'Highest' : e.value,
  };
  if (!choices.containsKey(quality)) quality = 'auto';

  int rateFor(int w, int h) =>
      qualityBitrate(quality, customMbps, w, h, hevc: hevc, sourceBitrate: sourceBitrate);
  // What the engine is told: 0 leaves the choice to it.
  int engineRate(int w, int h) => quality == 'auto' ? 0 : rateFor(w, h);

  Future<void> replan(StateSetter set) async {
    final my = ++token;
    planText = null;
    sizeBytes = null;
    final (w, h) = p.canvas(res);
    final dummyTexts = [
      for (final t in p.texts) textSpec(t, '', 0)
    ];
    try {
      final (mode, reason) =
          await Engine.plan(buildSpec(p, w, h, texts: dummyTexts, original: p.aspect == 'original' && res == 'original'));
      if (my != token) return;
      lossless = mode != 'encode';
      final size = estimateExportBytes(p, w, h, lossless: lossless, bitrate: rateFor(w, h));
      freeBytes = await Engine.freeBytes();
      if (my != token) return;
      sizeBytes = size;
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
      final gif = format == 'gif';
      final (gw, gh) = gifSize(gifWidth, canvasW, canvasH);
      final gifFrames = gifFrameCount(p.durationMs, gifFps);
      final gifBytes = estimateGifBytes(gw, gh, gifFrames);
      final gifTooLong = gifFrames > gifMaxFrames;
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Export', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [
              for (final f in const {'video': 'Video', 'gif': 'GIF'}.entries)
                ChoiceChip(
                  key: Key('format-${f.key}'),
                  label: Text(f.value),
                  selected: format == f.key,
                  onSelected: (_) => set(() => format = f.key),
                ),
            ]),
            const SizedBox(height: 12),
            if (gif) ...[
              const Text('Width', style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 4, children: [
                for (final w in widths)
                  Builder(builder: (_) {
                    final (cw, ch) = gifSize(w, canvasW, canvasH);
                    return ChoiceChip(
                      key: Key('gifWidth-$w'),
                      label: Text('$cw×$ch'),
                      selected: gifWidth == w,
                      onSelected: (_) => set(() => gifWidth = w),
                    );
                  }),
              ]),
              const SizedBox(height: 12),
              const Text('Frames per second', style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 4, children: [
                for (final r in gifRates)
                  ChoiceChip(
                    key: Key('gifFps-$r'),
                    label: Text('$r'),
                    selected: gifFps == r,
                    onSelected: (_) => set(() => gifFps = r),
                  ),
              ]),
              const SizedBox(height: 12),
              const Text('Repeat', style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 4, children: [
                ChoiceChip(
                  key: const Key('gifLoop-forever'),
                  label: const Text('Forever'),
                  selected: gifLoop,
                  onSelected: (_) => set(() => gifLoop = true),
                ),
                ChoiceChip(
                  key: const Key('gifLoop-once'),
                  label: const Text('Play once'),
                  selected: !gifLoop,
                  onSelected: (_) => set(() => gifLoop = false),
                ),
              ]),
              const SizedBox(height: 12),
              Text(
                '${formatTime(p.durationMs)} · $gifFrames frames · no sound · saved to '
                '${Platform.isIOS ? 'Photos' : 'your gallery in Pictures/Lossless Studio'}',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              const SizedBox(height: 4),
              Text(
                'Roughly ${formatBytes(gifBytes)}. A calm picture gives a much smaller file, a busy one a bigger one.',
                key: const Key('gifSize'),
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              if (gifTooLong || gifFrames > 450 || gifBytes > 40000000) ...[
                const SizedBox(height: 8),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Icon(Icons.warning_amber_rounded, color: Colors.orangeAccent, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      gifTooLong
                          ? 'Too long for a GIF: more than $gifMaxFrames frames. Shorten the video, lower the frames per second, or export a video.'
                          : 'GIFs get big quickly. For a video this long, a smaller width, fewer frames per second or a normal video is the better choice.',
                      key: const Key('gifWarning'),
                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
                    ),
                  ),
                ]),
              ],
            ] else ...[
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
            if (planText != null && !lossless) ...[
              const SizedBox(height: 14),
              const Text('Quality', style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 4, children: [
                for (final e in choices.entries)
                  ChoiceChip(
                    key: Key('quality-${e.key}'),
                    label: Text(e.value),
                    selected: quality == e.key,
                    onSelected: (_) {
                      quality = e.key;
                      final (w, h) = p.canvas(res);
                      if (quality == 'custom' && customMbps <= 0) {
                        customMbps = (qualityBitrate('auto', 0, w, h, hevc: hevc, sourceBitrate: sourceBitrate) / 1e6).roundToDouble();
                      }
                      sizeBytes = estimateExportBytes(p, w, h, lossless: false, bitrate: rateFor(w, h));
                      set(() {});
                    },
                  ),
              ]),
              Builder(builder: (_) {
                final (w, h) = p.canvas(res);
                String mbps(int bits) => '${(bits / 1e6).toStringAsFixed(bits < 9950000 ? 1 : 0)} Mbps';
                final best = recommendedMaxBitrate(w, h, hevc: hevc);
                final top = ios ? best : customMaxBitrate(w, h, hevc: hevc);
                final limit = 'More than about ${mbps(best)} makes the file bigger without a visible gain'
                    '${sourceBitrate > 0 && sourceBitrate < best ? ', and more than the original\'s ${mbps(sourceBitrate)} cannot add quality' : ''}.';
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (quality == 'custom')
                    _slider(
                        label: ios ? 'At most' : 'Bit rate',
                        value: customMbps.clamp(1, top / 1e6).toDouble(), min: 1, max: math.max(2, (top / 1e6).roundToDouble()),
                        format: (v) => '${v.round()} Mbps',
                        onChanged: (v) {
                          customMbps = v.roundToDouble();
                          sizeBytes = estimateExportBytes(p, w, h, lossless: false, bitrate: rateFor(w, h));
                          set(() {});
                        }),
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      switch (quality) {
                        'custom' => ios ? 'The iPhone keeps the video at or below this. $limit' : limit,
                        'auto' => ios
                            ? 'The best the iPhone can make. The size below is an estimate.'
                            : 'About ${mbps(rateFor(w, h))}: follows the original, up to the recommended limit of ${mbps(best)}.',
                        'high' => '${mbps(rateFor(w, h))}, the recommended upper limit. $limit',
                        _ => '${ios ? 'At most ' : ''}${mbps(rateFor(w, h))}. Recommended upper limit: ${mbps(best)}.',
                      },
                      key: const Key('qualityNote'),
                      style: const TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                  ),
                ]);
              }),
            ],
            const SizedBox(height: 8),
            Text('${formatTime(p.durationMs)} · saved to ${Platform.isIOS ? 'Photos' : 'your gallery in Movies/Lossless Studio'}',
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
            if (sizeBytes != null) ...[
              const SizedBox(height: 4),
              Text(
                'About ${formatBytes(sizeBytes!)}${freeBytes < 0 ? '' : ' · ${formatBytes(freeBytes)} free on this phone'}',
                key: const Key('exportSize'),
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              if (freeBytes >= 0 && exportSpaceNeeded(sizeBytes!) > freeBytes) ...[
                const SizedBox(height: 8),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Icon(Icons.warning_amber_rounded, color: Colors.orangeAccent, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'This may not fit. While the video is being saved it needs about '
                      '${formatBytes(exportSpaceNeeded(sizeBytes!))} of free storage. '
                      'Free up some space or choose a smaller size.',
                      key: const Key('exportSpaceWarning'),
                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
                    ),
                  ),
                ]),
              ],
            ],
            ],
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('exportGo'),
                onPressed: gif && gifTooLong ? null : () => Navigator.pop(c, true),
                style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                child: Text(gif ? 'Export GIF' : 'Export video', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
          ]),
        ),
      );
    }),
  );
  if (go != true || !ed.mounted) return;
  final gif = format == 'gif';
  if (format != p.format || (gif && (gifWidth != p.gifWidth || gifFps != p.gifFps || gifLoop != p.gifLoop))) {
    p
      ..format = format
      ..gifWidth = gif ? gifWidth : p.gifWidth
      ..gifFps = gifFps
      ..gifLoop = gifLoop;
    ed.commit(preview: false);
  }
  if (gif) {
    await exportGif(ed, width: gifWidth, fps: gifFps, loop: gifLoop);
    return;
  }
  if (res != p.resolution || quality != p.quality || customMbps != p.customMbps) {
    p
      ..resolution = res
      ..quality = quality
      ..customMbps = customMbps;
    ed.commit(preview: false);
  }
  final (w, h) = p.canvas(res);
  final dir = await Store.tempDir('texts');
  final texts = [for (final t in p.texts) await renderTextPng(t, w, dir)];
  final spec = buildSpec(p, w, h,
      texts: texts, original: p.aspect == 'original' && res == 'original', bitrate: engineRate(w, h));
  final name = exportFileName(p, 'mp4');
  if (!ed.mounted) return;
  await showDialog<void>(
    context: ed.context,
    barrierDismissible: false,
    builder: (_) => _ExportDialog(spec: spec, name: name),
  );
}

/// "My_trip_20261228_165301.gif": the project's name and the time, safe for any file system.
String exportFileName(Project p, String ext) {
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final safe = p.name.replaceAll(RegExp(r'[^\w\- ]+'), '').trim().replaceAll(' ', '_');
  return '${safe.isEmpty ? 'LosslessStudio' : safe}_${now.year}${two(now.month)}${two(now.day)}_'
      '${two(now.hour)}${two(now.minute)}${two(now.second)}.$ext';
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
  bool _restarted = false; // iPhone: the export was interrupted and has started again
  StreamSubscription? _sub;
  final _watch = Stopwatch()..start();
  final _eta = Eta();
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // The clock and the countdown move every second, also between progress reports.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _uri == null && _error == null) setState(() {});
    });
    _sub = Engine.events.listen((e) {
      switch (e['type']) {
        case 'exportProgress':
          setState(() {
            _progress = (e['progress'] as num).toDouble();
            if (e['restarted'] == true) _restarted = true;
            _eta.add(_watch.elapsedMilliseconds, _progress);
          });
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
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final done = _uri != null;
    final secs = _watch.elapsed.inSeconds;
    final left = _eta.remainingSeconds(_watch.elapsedMilliseconds);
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
            Text(
              '${(_progress * 100).round()}%  ·  ${clock(secs)} elapsed'
              '${left == null ? '' : '  ·  about ${clock(left)} left'}',
              key: const ValueKey('export-progress'),
              style: const TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 4),
            Text(
              // Android: a foreground service. iPhone: iOS stops the encoder when the app leaves
              // the screen, so the screen is kept on and an interrupted export starts again.
              Platform.isIOS
                  ? 'Keep the app open until this finishes. The screen stays on.'
                  : 'You can leave the app while this finishes.',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
            if (_restarted) ...[
              const SizedBox(height: 8),
              const Text(
                'The export was interrupted when the app left the screen, so it started again from the beginning.',
                key: ValueKey('export-restarted'),
                style: TextStyle(color: Colors.orangeAccent, fontSize: 12),
              ),
            ],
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
