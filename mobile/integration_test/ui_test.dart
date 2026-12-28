// Drives the real editor screen on a phone, emulator or simulator:
//
//   flutter test integration_test/ui_test.dart -d <device>
//
// Checks the Style tool (styles, pixelate), the quality and GIF choices in the export sheet and the
// warning about clips that lie the other way. A layout that does not fit the screen fails too.

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lossless_studio/editor.dart';
import 'package:lossless_studio/engine.dart';
import 'package:lossless_studio/model.dart';
import 'package:lossless_studio/sheets.dart';
import 'package:lossless_studio/timeline.dart';
import 'package:path_provider/path_provider.dart';

import 'fixtures.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late MediaInfo video;

  setUpAll(() async {
    final dir = await getTemporaryDirectory();
    final v = File('${dir.path}/ui_video.mp4')..writeAsBytesSync(videoBytes);
    video = await Engine.importPath(v.path);
  });

  Future<EditorScreenState> open(WidgetTester t, Project p) async {
    await t.pumpWidget(MaterialApp(theme: ThemeData.dark(useMaterial3: true), home: EditorScreen(project: p)));
    await t.pump(const Duration(seconds: 1));
    return t.state<EditorScreenState>(find.byType(EditorScreen));
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 150));
    }
  }

  testWidgets('the Style tool sets a style and pixelation, for one clip or all', (t) async {
    final a = Segment(video), b = Segment(video);
    final ed = await open(t, Project(name: 'ui-style')..segments.addAll([a, b]));
    ed.select(Selection(Sel.segment, a.id));
    await settle(t);

    // The tool bar scrolls sideways; the Style tool is in it for a selected clip.
    await t.scrollUntilVisible(find.byKey(const Key('tool-Style')), 200,
        scrollable: find.ancestor(of: find.byKey(const Key('tool-Split')), matching: find.byType(Scrollable)).first);
    unawaited(showStyleSheet(ed, a));
    await settle(t);
    await t.tap(find.byKey(const Key('fx-glitch')));
    await settle(t);
    expect(a.fx, 'glitch');
    expect(b.fx, 'none');
    expect(find.text('Strength'), findsOneWidget);

    await t.tap(find.byKey(const Key('pixels8')));
    await settle(t);
    expect(a.pixels, 8);
    expect(t.widget<Text>(find.byKey(const Key('pixelsNote'))).data, 'Pixelate: 8 pixels (4 × 2)');
    await t.tap(find.byKey(const Key('pixelsAll')));
    await settle(t);
    expect(b.pixels, 8);
    expect(b.fx, 'none'); // only the pixelation went to all clips

    await t.tap(find.byKey(const Key('fxAll')));
    await settle(t);
    expect(b.fx, 'glitch');

    Navigator.of(t.element(find.byKey(const Key('fx-glitch')))).pop();
    await settle(t);
    expect(ed.canUndo, isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the export sheet offers a quality and a custom bit rate with its upper limit', (t) async {
    final ed = await open(t, Project(name: 'ui-quality')..segments.add(Segment(video)..brightness = 0.2));
    await t.tap(find.byKey(const Key('export')));
    for (var i = 0; i < 40 && find.byKey(const Key('exportSize')).evaluate().isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.byKey(const Key('quality-auto')), findsOneWidget);
    expect(find.byKey(const Key('quality-small')), findsOneWidget);
    expect(find.byKey(const Key('quality-high')), Platform.isIOS ? findsNothing : findsOneWidget);
    String size() => t.widget<Text>(find.byKey(const Key('exportSize'))).data!;
    String note() => t.widget<Text>(find.byKey(const Key('qualityNote'))).data!;
    final auto = size();

    await t.tap(find.byKey(const Key('quality-custom')));
    await settle(t);
    expect(find.byType(Slider), findsOneWidget);
    expect(note(), contains('makes the file bigger without a visible gain'));

    await t.tap(find.byKey(const Key('quality-small')));
    await settle(t);
    expect(find.byType(Slider), findsNothing);
    expect(note(), contains('Recommended upper limit'));
    debugPrint('export size: automatic "$auto", smaller "${size()}"');

    Navigator.of(t.element(find.byKey(const Key('exportGo')))).pop(false);
    await settle(t);
    expect(ed.project.quality, 'auto'); // nothing is saved unless the export is started
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the export sheet offers a GIF with its size, frame rate and repeat choices', (t) async {
    final ed = await open(t, Project(name: 'ui-gif')..segments.add(Segment(video)));
    await t.tap(find.byKey(const Key('export')));
    for (var i = 0; i < 40 && find.byKey(const Key('exportSize')).evaluate().isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.text('Export video'), findsOneWidget);
    await t.tap(find.byKey(const Key('format-gif')));
    await settle(t);
    expect(find.text('Export GIF'), findsOneWidget);
    expect(find.byKey(const Key('exportSize')), findsNothing, reason: 'the video choices are hidden');
    // The clip is 320 wide: only the widths that fit are offered.
    expect(find.byKey(const Key('gifWidth-240')), findsOneWidget);
    expect(find.byKey(const Key('gifWidth-320')), findsOneWidget);
    expect(find.byKey(const Key('gifWidth-480')), findsNothing);
    expect(find.text('320×180'), findsOneWidget);
    for (final r in const [10, 15, 20, 25]) {
      expect(find.byKey(Key('gifFps-$r')), findsOneWidget);
    }
    String size() => t.widget<Text>(find.byKey(const Key('gifSize'))).data!;
    expect(find.textContaining('60 frames · no sound'), findsOneWidget); // 4 s at 15 a second
    final before = size();
    await t.tap(find.byKey(const Key('gifWidth-240')));
    await t.tap(find.byKey(const Key('gifFps-10')));
    await t.tap(find.byKey(const Key('gifLoop-once')));
    await settle(t);
    expect(find.textContaining('40 frames · no sound'), findsOneWidget);
    expect(size(), isNot(before));
    expect(find.byKey(const Key('gifWarning')), findsNothing);
    debugPrint('gif size note: "$before" -> "${size()}"');

    Navigator.of(t.element(find.byKey(const Key('exportGo')))).pop(false);
    await settle(t);
    expect(ed.project.format, 'video'); // nothing is saved unless the export is started
    await t.pumpWidget(const SizedBox());

    // A long video: a warning, and past the limit no GIF at all.
    final long = await open(t, Project(name: 'ui-gif-long')..segments.addAll([for (var i = 0; i < 12; i++) Segment(video)]));
    await t.tap(find.byKey(const Key('export')));
    await settle(t);
    await t.tap(find.byKey(const Key('format-gif')));
    await settle(t);
    await t.ensureVisible(find.byKey(const Key('gifWarning')));
    expect(t.widget<Text>(find.byKey(const Key('gifWarning'))).data, contains('GIFs get big quickly'));
    expect(t.widget<FilledButton>(find.byKey(const Key('exportGo'))).onPressed, isNotNull);
    Navigator.of(t.element(find.byKey(const Key('exportGo')))).pop(false);
    await settle(t);
    await t.pumpWidget(const SizedBox());

    final tooLong = await open(t, Project(name: 'ui-gif-too-long')..segments.addAll([for (var i = 0; i < 60; i++) Segment(video)]));
    await t.tap(find.byKey(const Key('export')));
    await settle(t);
    await t.tap(find.byKey(const Key('format-gif')));
    await settle(t);
    await t.ensureVisible(find.byKey(const Key('gifWarning')));
    expect(t.widget<Text>(find.byKey(const Key('gifWarning'))).data, contains('Too long for a GIF'));
    expect(t.widget<FilledButton>(find.byKey(const Key('exportGo'))).onPressed, isNull);
    Navigator.of(t.element(find.byKey(const Key('exportGo')))).pop(false);
    await settle(t);
    expect(long.project.format, 'video');
    expect(tooLong.project.format, 'video');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a GIF export from the sheet runs to the end and remembers the choices', (t) async {
    final p = Project(name: 'ui-gif-run')..segments.add(Segment(video)..outMs = 1000);
    final ed = await open(t, p);
    await t.tap(find.byKey(const Key('export')));
    await settle(t);
    await t.tap(find.byKey(const Key('format-gif')));
    await settle(t);
    await t.tap(find.byKey(const Key('gifWidth-240')));
    await t.tap(find.byKey(const Key('gifFps-10')));
    await settle(t);
    await t.ensureVisible(find.byKey(const Key('exportGo')));
    await t.tap(find.byKey(const Key('exportGo')));
    for (var i = 0; i < 480 && find.byKey(const ValueKey('gif-done')).evaluate().isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('gif-error')), findsNothing,
          reason: find.byKey(const ValueKey('gif-error')).evaluate().isEmpty
              ? ''
              : t.widget<Text>(find.byKey(const ValueKey('gif-error'))).data);
    }
    expect(t.widget<Text>(find.byKey(const ValueKey('gif-done'))).data, contains('240×135'));
    expect(t.widget<Text>(find.byKey(const ValueKey('gif-done'))).data, contains('repeats forever'));
    expect(find.text('Open'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    await t.tap(find.text('Done'));
    await settle(t);
    expect((ed.project.format, ed.project.gifWidth, ed.project.gifFps, ed.project.gifLoop), ('gif', 240, 10, true));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a clip that lies the other way is reported and can be rotated', (t) async {
    final odd = Segment(video)..rotate = 90; // portrait among landscape clips
    final p = Project(name: 'ui-turned')..segments.addAll([Segment(video), Segment(video), Segment(video), odd]);
    final ed = await open(t, p);
    unawaited(ed.warnTurned([odd]));
    await settle(t);
    expect(find.byKey(const Key('turnedDialog')), findsOneWidget);
    expect(find.textContaining('1 of 4 videos is portrait while the rest are landscape'), findsOneWidget);
    await t.tap(find.byKey(const Key('turnLeft')));
    await settle(t);
    expect(odd.rotate, 0);
    expect(turnedOtherWay(p.segments), isEmpty);

    // Nothing to say when the clips that were added are fine.
    unawaited(ed.warnTurned([p.segments.first]));
    await settle(t);
    expect(find.byKey(const Key('turnedDialog')), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
