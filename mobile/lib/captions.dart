// Auto captions: speech recognition runs on the phone (whisper.cpp on Android, Apple's speech
// recognizer on iPhone). Results become ordinary text items in a caption style.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'editor.dart';
import 'engine.dart';
import 'model.dart';

const captionLanguages = <String, String>{
  'auto': 'Detect automatically', 'en': 'English', 'ka': 'Georgian', 'ru': 'Russian', 'de': 'German',
  'fr': 'French', 'es': 'Spanish', 'it': 'Italian', 'pt': 'Portuguese', 'tr': 'Turkish', 'uk': 'Ukrainian',
  'pl': 'Polish', 'nl': 'Dutch', 'ar': 'Arabic', 'hi': 'Hindi', 'zh': 'Chinese', 'ja': 'Japanese', 'ko': 'Korean',
};

class Cue {
  int start, end;
  String text;
  Cue(this.start, this.end, this.text);
}

/// Merges immediate repeats and drops hallucination loops (the same line over and over), a known
/// failure of speech models on music or noise. Same rules as the desktop app.
List<Cue> cleanCues(List<Cue> cues) {
  final out = <Cue>[];
  var run = 0;
  for (final c in cues) {
    if (out.isNotEmpty && c.text == out.last.text && c.start - out.last.end < 1000) {
      out.last.end = math.max(out.last.end, c.end);
      run++;
      continue;
    }
    if (run >= 3) out.removeLast();
    run = 0;
    out.add(c);
  }
  if (run >= 3 && out.isNotEmpty) out.removeLast();
  bool looping(String text) {
    final words = [for (final w in text.split(RegExp(r'\s+'))) w.replaceAll(RegExp(r'[,.!?]'), '').toLowerCase()];
    return words.length >= 6 && words.toSet().length / words.length < 0.35;
  }

  return [for (final c in out) if (c.end - c.start >= 200 && !looping(c.text)) c];
}

/// What to listen to: clip sound (not muted) and voice-overs, on the output timeline.
List<Map<String, dynamic>> captionSources(Project p) {
  final starts = p.starts();
  return [
    for (var i = 0; i < p.segments.length; i++)
      if (!p.segments[i].isImage && p.segments[i].media.hasAudio && !p.segments[i].muted && p.segments[i].volume > 0 && !p.segments[i].isReversed &&
          !p.segments[i].isTimelapse)
        {
          'uri': p.segments[i].media.uri, 'in': p.segments[i].inMs, 'out': p.segments[i].outMs,
          'start': starts[i], 'speed': p.segments[i].speed,
        },
    for (final a in p.audios)
      if (a.isVoice) {'uri': a.media.uri, 'in': a.inMs, 'out': a.outMs, 'start': a.startMs, 'speed': 1.0},
  ];
}

Future<void> showCaptionsSheet(EditorScreenState ed) async {
  final p = ed.project;
  if (captionSources(p).isEmpty) {
    ed.toast('There is no speech to caption (no clip sound or voice-over)');
    return;
  }
  var language = 'auto';
  var model = 'base';
  final go = await showModalBottomSheet<bool>(
    context: ed.context,
    isScrollControlled: true,
    builder: (c) => StatefulBuilder(
      builder: (c, set) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Auto captions', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            const Text('Speech is recognised on your phone; nothing is uploaded.',
                style: TextStyle(color: Colors.white60, fontSize: 13)),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: language,
              decoration: const InputDecoration(labelText: 'Language'),
              items: [for (final e in captionLanguages.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
              onChanged: (v) => set(() => language = v ?? 'auto'),
            ),
            const SizedBox(height: 12),
            const Text('Accuracy', style: TextStyle(color: Colors.white70)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              ChoiceChip(label: const Text('Fast (60 MB)'), selected: model == 'base', onSelected: (_) => set(() => model = 'base')),
              ChoiceChip(label: const Text('Best (190 MB)'), selected: model == 'small', onSelected: (_) => set(() => model = 'small')),
            ]),
            const SizedBox(height: 6),
            const Text('The speech model is downloaded once (Android). Existing auto captions are replaced.',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('captionsGo'),
                onPressed: () => Navigator.pop(c, true),
                style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                child: const Text('Create captions', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
          ]),
        ),
      ),
    ),
  );
  if (go != true || !ed.mounted) return;

  if (!await Engine.captionModelReady(model)) {
    final ok = await ed.runBusy('Downloading speech model', () => Engine.downloadCaptionModel(model));
    if (ok != true) return;
  }
  final raw = await ed.runBusy('Listening', () => Engine.transcribe(captionSources(p), model, language));
  if (raw == null || !ed.mounted) return;
  final cues = cleanCues([
    for (final m in (jsonDecode(raw) as List).cast<Map>())
      Cue((m['start'] as num).toInt(), (m['end'] as num).toInt(), (m['text'] as String).trim()),
  ]);
  if (cues.isEmpty) {
    ed.toast('No speech was found');
    return;
  }
  p.texts.removeWhere((t) => t.isCaption);
  final total = p.durationMs;
  for (final c in cues) {
    if (c.start >= total) continue;
    p.texts.add(TextItem(c.text, startMs: c.start, endMs: math.min(total, math.max(c.end, c.start + 400)))
      ..isCaption = true
      ..style = 'box'
      ..size = 0.05
      ..y = 0.86
      ..bold = true);
  }
  ed.commit(preview: false);
  ed.toast('Added ${cues.length} captions. Tap one to edit it; Style › Apply to all changes them all.');
}
