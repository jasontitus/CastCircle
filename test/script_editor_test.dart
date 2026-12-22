import 'dart:async';

import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/voice_config_service.dart';
import 'package:castcircle/features/script_editor/line_editor.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/providers/script_saver.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';

void main() {
  const tablet = Size(800, 1280);

  Future<AppHarness> openEditor(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1,
    ParsedScript? script,
    String route = '/editor',
    String productionId = 'p1',
  }) async {
    final app = await AppHarness.pump(
      tester,
      size: size,
      textScale: textScale,
      production: testProduction(id: productionId),
      script: script ?? demoScript(),
    );
    await app.open(route);
    return app;
  }

  final lineText = find.widgetWithText(TextField, 'Line text');
  final split = find.widgetWithText(TextButton, 'Split at cursor');
  bool enabled(WidgetTester t, Finder button) =>
      t.widget<ButtonStyleButton>(button).onPressed != null;

  Future<void> tap(AppHarness app, Finder finder) async {
    await app.tester.ensureVisible(finder);
    await app.tester.pump();
    await app.tester.tap(finder);
    await app.settle();
  }

  Future<void> openLine(AppHarness app, ScriptLine line) async {
    final card = find.descendant(
      of: find.byType(ListView),
      matching: find.text(line.text),
    );
    await app.tester.scrollUntilVisible(
      card,
      300,
      scrollable: find
          .descendant(
            of: find.byType(ListView).last,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tap(app, card);
  }

  Finder dropdown(String label) => find.ancestor(
    of: find.text(label),
    matching: find.byWidgetPredicate((w) => w is DropdownButtonFormField),
  );

  Future<void> chooseIn(AppHarness app, String field, String value) async {
    await tap(app, dropdown(field));
    await app.tester.tap(find.text(value).last);
    await app.settle();
  }

  ScriptLine firstOf(ParsedScript script, LineType type) =>
      script.lines.firstWhere((l) => l.lineType == type);

  for (final (name, size) in [
    ('phone', const Size(390, 844)),
    ('tablet', tablet),
  ]) {
    group(name, () {
      testWidgets('delete can be undone', (t) async {
        final app = await openEditor(t, size: size);
        final before = app.script;
        final line = firstOf(before, LineType.dialogue);
        await openLine(app, line);
        await tap(app, find.byTooltip('Delete line'));
        expect(app.script.lines.length, before.lines.length - 1);
        expect(find.byType(LineEditor), findsNothing);
        expect(find.text('Line deleted'), findsOneWidget);

        await t.tap(find.text('Undo'));
        await app.settle();
        expect(
          app.script.lines.map((l) => l.id),
          before.lines.map((l) => l.id),
        );
        expect(app.script, same(before));
        // Undo is saved like any other edit.
        await t.pump(const Duration(seconds: 1));
        await app.settle();
        final saved = await t.runAsync(
          () => app.container
              .read(productionRepositoryProvider)
              .getScriptLines('p1'),
        );
        expect(saved, hasLength(before.lines.length));
        await app.close();
      });

      testWidgets('Undo is offered for six seconds', (t) async {
        final app = await openEditor(t, size: size);
        await openLine(app, firstOf(app.script, LineType.dialogue));
        await tap(app, find.byTooltip('Delete line'));
        await t.pump(const Duration(seconds: 4));
        expect(find.text('Undo'), findsOneWidget);
        await t.pump(const Duration(seconds: 2));
        await app.settle();
        expect(find.text('Undo'), findsNothing);
        await app.close();
      });

      testWidgets('a stage direction can become dialogue again', (t) async {
        final app = await openEditor(t, size: size);
        final line = firstOf(app.script, LineType.dialogue);
        await openLine(app, line);
        await chooseIn(app, 'Type', 'Stage direction');
        expect(find.text('Character'), findsNothing);
        await tap(app, find.widgetWithText(FilledButton, 'Save'));
        ScriptLine now() => app.script.lines.firstWhere((l) => l.id == line.id);
        expect(now().lineType, LineType.stageDirection);
        expect(now().character, isEmpty);
        expect(find.text('Changed to stage direction'), findsOneWidget);

        if (find.byType(LineEditor).evaluate().isEmpty) {
          await openLine(app, now());
        }
        await chooseIn(app, 'Type', 'Dialogue');
        await tap(app, find.widgetWithText(FilledButton, 'Save'));
        expect(find.text('Choose who says this line'), findsOneWidget);
        expect(now().lineType, LineType.stageDirection);
        await chooseIn(app, 'Character', 'HAMLET');
        await tap(app, find.widgetWithText(FilledButton, 'Save'));
        expect(now().lineType, LineType.dialogue);
        expect(now().character, 'HAMLET');
        await app.close();
      });

      testWidgets('a heading opens too', (t) async {
        final app = await openEditor(t, size: size);
        final heading = firstOf(app.script, LineType.header);
        await openLine(app, heading);
        expect(find.byType(LineEditor), findsOneWidget);
        await t.enterText(lineText, 'Act One');
        await tap(app, find.widgetWithText(FilledButton, 'Save'));
        expect(
          app.script.lines.firstWhere((l) => l.id == heading.id).text,
          'Act One',
        );
        await app.close();
      });

      testWidgets('split needs the cursor inside the text', (t) async {
        final app = await openEditor(t, size: size);
        final before = app.script;
        final line = firstOf(before, LineType.dialogue);
        await openLine(app, line);
        final field = t.widget<TextField>(lineText).controller!;
        expect(enabled(t, split), isFalse);
        field.selection = const TextSelection.collapsed(offset: 0);
        await t.pump();
        expect(enabled(t, split), isFalse);
        field.selection = TextSelection.collapsed(offset: line.text.length);
        await t.pump();
        expect(enabled(t, split), isFalse);

        final at = line.text.indexOf(' ');
        field.selection = TextSelection.collapsed(offset: at);
        await t.pump();
        expect(enabled(t, split), isTrue);
        await tap(app, split);

        final i = app.script.lines.indexWhere((l) => l.id == line.id);
        final (first, second) = (app.script.lines[i], app.script.lines[i + 1]);
        expect('${first.text} ${second.text}', line.text);
        expect(second.character, line.character);
        expect(second.id, isNot(line.id));
        expect(second.orderIndex, greaterThan(first.orderIndex));
        expect(app.script.lines.length, before.lines.length + 1);

        await t.tap(find.text('Undo'));
        await app.settle();
        expect(app.script, same(before));
        await app.close();
      });
    });
  }

  testWidgets('tablet: every tool the phone has, and a list that can be '
      'put in order', (t) async {
    final app = await openEditor(t, size: tablet);
    final lines = app.script.lines;
    await openLine(app, firstOf(app.script, LineType.dialogue));
    expect(find.text('Character'), findsOneWidget);
    expect(find.text('Type'), findsOneWidget);
    expect(split, findsOneWidget);
    expect(find.byTooltip('Delete line'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Save'), findsOneWidget);

    await tap(app, find.byTooltip('Reorder lines'));
    final list = find.byType(ReorderableListView);
    expect(list, findsOneWidget);
    final dragged = find.descendant(
      of: list,
      matching: find.text(lines[0].text),
    );
    final drag = await t.startGesture(t.getCenter(dragged));
    await t.pump(const Duration(milliseconds: 700));
    for (var i = 0; i < 8; i++) {
      await drag.moveBy(const Offset(0, 20));
      await t.pump(const Duration(milliseconds: 50));
    }
    await drag.up();
    await app.settle();
    expect(app.script.lines.first.id, isNot(lines[0].id));
    expect(app.script.lines.map((l) => l.id).toSet(), {
      for (final l in lines) l.id,
    });
    expect(app.script.lines.map((l) => l.orderIndex), [
      for (var i = 0; i < lines.length; i++) i,
    ]);
    await app.close();
  });

  testWidgets('tablet: choosing another line keeps what was typed', (t) async {
    final app = await openEditor(t, size: tablet);
    final spoken = app.script.lines
        .where((l) => l.lineType == LineType.dialogue)
        .toList();
    await openLine(app, spoken[0]);
    await t.enterText(lineText, 'Changed here');
    await openLine(app, spoken[1]);
    expect(
      app.script.lines.firstWhere((l) => l.id == spoken[0].id).text,
      'Changed here',
    );
    // So does leaving the screen.
    await t.enterText(lineText, 'And here');
    await tap(app, find.byTooltip('Back'));
    expect(
      app.script.lines.firstWhere((l) => l.id == spoken[1].id).text,
      'And here',
    );
    await app.close();
  });

  group('unclear lines', () {
    ParsedScript flagged() {
      final script = demoScript();
      var left = 3;
      return ParsedScript(
        title: script.title,
        lines: [
          for (final l in script.lines)
            if (l.lineType == LineType.dialogue && left-- > 0)
              l.copyWith(ocrConfidence: () => 0.4)
            else
              l,
        ],
        characters: script.characters,
        scenes: script.scenes,
        rawText: '',
      );
    }

    testWidgets('Next and Prev save what was typed', (t) async {
      final app = await openEditor(t, script: flagged());
      final spoken = app.script.lines
          .where((l) => l.ocrConfidence == 0.4)
          .toList();
      String textOf(ScriptLine line) =>
          app.script.lines.firstWhere((l) => l.id == line.id).text;
      await openLine(app, spoken[0]);
      expect(find.text('Low OCR 1 of 3'), findsOneWidget);
      await t.enterText(lineText, 'First corrected');
      await tap(app, find.widgetWithText(FilledButton, 'Next'));
      expect(find.text('Low OCR 2 of 3'), findsOneWidget);
      expect(textOf(spoken[0]), 'First corrected');
      await t.enterText(lineText, 'Second corrected');
      await tap(app, find.widgetWithText(TextButton, 'Prev'));
      expect(textOf(spoken[1]), 'Second corrected');
      expect(find.text('First corrected'), findsWidgets);

      // An empty line is not saved over the text.
      await t.enterText(lineText, '');
      await tap(app, find.widgetWithText(FilledButton, 'Next'));
      expect(find.text('Low OCR 1 of 3'), findsOneWidget);
      expect(find.textContaining('or delete the line'), findsOneWidget);
      expect(textOf(spoken[0]), 'First corrected');
      await app.close();
    });

    testWidgets('Remove moves on, and can be undone in the sheet', (t) async {
      final app = await openEditor(t, script: flagged());
      final before = app.script;
      await openLine(
        app,
        before.lines.firstWhere((l) => l.ocrConfidence == 0.4),
      );
      await tap(app, find.widgetWithText(TextButton, 'Remove'));
      expect(find.text('Low OCR 1 of 2'), findsOneWidget);
      final undo = find.descendant(
        of: find.byType(LineEditor),
        matching: find.text('Undo'),
      );
      expect(undo, findsOneWidget);
      await tap(app, undo);
      expect(app.script, same(before));
      expect(undo, findsNothing);
      await app.close();
    });
  });

  testWidgets('a shared line keeps its speakers unless given to one', (
    t,
  ) async {
    final script = demoScript();
    final spoken = firstOf(script, LineType.dialogue);
    final names = script.characters.take(2).map((c) => c.name).toList();
    final app = await openEditor(
      t,
      script: ParsedScript(
        title: script.title,
        lines: [
          for (final l in script.lines)
            l.id == spoken.id
                ? l.copyWith(
                    character: names.join(', '),
                    multiCharacters: names,
                  )
                : l,
        ],
        characters: script.characters,
        scenes: script.scenes,
        rawText: '',
      ),
    );
    ScriptLine now() => app.script.lines.firstWhere((l) => l.id == spoken.id);
    await openLine(app, now());
    await t.enterText(lineText, 'Together');
    await tap(app, find.widgetWithText(FilledButton, 'Save'));
    expect(now().multiCharacters, names);
    expect(now().text, 'Together');

    await openLine(app, now());
    await chooseIn(app, 'Character', names.last);
    await tap(app, find.widgetWithText(FilledButton, 'Save'));
    expect(now().character, names.last);
    expect(now().multiCharacters, isEmpty);
    await app.close();
  });

  testWidgets('a new edit ends the offer to undo the one before', (t) async {
    final app = await openEditor(t);
    final spoken = app.script.lines
        .where((l) => l.lineType == LineType.dialogue)
        .toList();
    await openLine(app, spoken[0]);
    await tap(app, find.byTooltip('Delete line'));
    await openLine(app, spoken[1]);
    await t.enterText(lineText, 'Changed');
    await tap(app, find.widgetWithText(FilledButton, 'Save'));
    expect(find.text('Undo'), findsNothing);
    await app.close();
  });

  testWidgets('Undo does not overwrite a script that has moved on', (t) async {
    final app = await openEditor(t);
    await openLine(app, firstOf(app.script, LineType.dialogue));
    await tap(app, find.byTooltip('Delete line'));
    final other = demoScript();
    app.container.read(currentScriptProvider.notifier).state = other;
    await app.settle();
    await t.tap(find.text('Undo'));
    await app.settle();
    expect(app.script, same(other));
    expect(find.textContaining("can't be undone"), findsOneWidget);
    await app.close();
  });

  testWidgets('Undo leaves with its screen', (t) async {
    final app = await openEditor(t);
    await openLine(app, firstOf(app.script, LineType.dialogue));
    await tap(app, find.byTooltip('Delete line'));
    await tap(app, find.byTooltip('Back'));
    expect(find.text('Undo'), findsNothing);
    await app.close();
  });

  for (final layout in layouts.entries) {
    testWidgets('every control can be reached: ${layout.key}', (t) async {
      final app = await openEditor(
        t,
        size: layout.value.$1,
        textScale: layout.value.$2,
      );
      expect(t.takeException(), isNull);
      await openLine(app, firstOf(app.script, LineType.dialogue));
      expect(t.takeException(), isNull);
      for (final control in [
        dropdown('Type'),
        dropdown('Character'),
        lineText,
        split,
        find.widgetWithText(FilledButton, 'Save'),
      ]) {
        await t.ensureVisible(control);
        await t.pump();
        expect(control.hitTestable(), findsOneWidget, reason: '$control');
      }

      // And with the keyboard open.
      t.view.viewInsets = FakeViewPadding(
        bottom: layout.value.$1.height * 0.45,
      );
      await app.settle();
      expect(t.takeException(), isNull);
      t.view.resetViewInsets();
      await app.settle();
      await app.close();
    });
  }

  testWidgets('the editor meets the accessibility guidelines', (t) async {
    final handle = t.ensureSemantics();
    for (final size in [const Size(390, 844), tablet]) {
      final app = await openEditor(t, size: size);
      Future<void> check() async {
        await expectLater(t, meetsGuideline(androidTapTargetGuideline));
        await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(t, meetsGuideline(textContrastGuideline));
      }

      await check();
      await openLine(app, firstOf(app.script, LineType.dialogue));
      await check();
      await app.close();
    }
    handle.dispose();
  });

  group('characters', () {
    // The voice settings queue their writes per production and outlive a test,
    // so each test has a production of its own.
    Future<AppHarness> openCharacters(WidgetTester t, String production) async {
      final app = await openEditor(
        t,
        route: '/characters',
        productionId: production,
      );
      await t.runAsync(() async {
        final cast = app.container.read(castMembersProvider.notifier);
        await cast.loadForProduction(production);
        await cast.save(
          CastMemberModel(
            id: 'm1',
            productionId: production,
            characterName: 'HAMLET',
            displayName: 'Ada',
            role: CastRole.primary,
          ),
        );
        await VoiceConfigService.instance.setLocale(
          production,
          'HAMLET',
          'en-GB',
        );
        await VoiceConfigService.instance.setLocale(
          production,
          'OPHELIA',
          'en-US',
        );
      });
      return app;
    }

    Future<Map<String, String>> locales(WidgetTester t, String id) async =>
        (await t.runAsync(() => VoiceConfigService.instance.getLocales(id)))!;

    Finder menuOf(String name) => find.descendant(
      of: find.widgetWithText(ListTile, name),
      matching: find.byTooltip('Character options'),
    );

    testWidgets('a rename can be undone, with its actor and voice', (t) async {
      final app = await openCharacters(t, 'rename');
      final before = app.script;
      await tap(app, menuOf('HAMLET'));
      await tap(app, find.text('Rename'));
      await t.enterText(find.byType(TextField), 'PRINCE');
      await tap(app, find.widgetWithText(FilledButton, 'Rename'));
      String actorOf() =>
          app.container.read(castMembersProvider).single.characterName;
      expect(actorOf(), 'PRINCE');
      expect((await locales(t, 'rename'))['PRINCE'], 'en-GB');
      expect(app.script.linesForCharacter('HAMLET'), isEmpty);

      expect(find.text('HAMLET renamed to PRINCE'), findsOneWidget);
      await tap(app, find.text('Undo'));
      expect(app.script, same(before));
      expect(actorOf(), 'HAMLET');
      expect(await locales(t, 'rename'), {
        'HAMLET': 'en-GB',
        'OPHELIA': 'en-US',
      });
      await app.close();
    });

    testWidgets('a merge can be undone without mixing the two up', (t) async {
      final app = await openCharacters(t, 'merge');
      final before = app.script;
      await tap(app, menuOf('HAMLET'));
      await tap(app, find.text('Merge into another'));
      await tap(app, find.widgetWithText(ListTile, 'OPHELIA').last);
      expect(app.script.linesForCharacter('HAMLET'), isEmpty);
      expect(find.text('HAMLET merged into OPHELIA'), findsOneWidget);
      await tap(app, find.text('Undo'));
      expect(app.script, same(before));
      expect(await locales(t, 'merge'), {
        'HAMLET': 'en-GB',
        'OPHELIA': 'en-US',
      });
      expect(
        app.container.read(castMembersProvider).single.characterName,
        'HAMLET',
      );
      await app.close();
    });

    testWidgets('a deleted character stays deleted when an earlier edit was '
        'still waiting', (t) async {
      ScriptLine line(String id, String who, String text) => ScriptLine(
        id: id,
        act: 'ACT I',
        scene: '',
        lineNumber: 0,
        orderIndex: 0,
        character: who,
        text: text,
        lineType: LineType.dialogue,
      );
      final before = [
        line('l1', 'GHOSST', 'Remember me'),
        line('l2', 'HAMLET', 'To be'),
        line('l3', 'HAMLET', 'or not to be'),
      ];
      final app = await openEditor(
        t,
        script: buildParsedScript('Hamlet', before),
        route: '/characters',
        productionId: 'delete',
      );
      final edited = buildParsedScript('Hamlet', [
        ...before.take(2),
        before.last.copyWith(text: 'or maybe not'),
      ]);
      app.container.read(currentScriptProvider.notifier).state = edited;
      final saver = app.container.read(scriptSaverProvider)
        ..schedule(
          app.container.read(currentProductionProvider)!,
          edited,
          const Duration(hours: 1),
        );
      await app.settle();

      await tap(app, menuOf('GHOSST'));
      await tap(app, find.text('Delete'));
      // Left before the deletion is stored, because the database is busy.
      final busy = Completer<void>();
      final other = app.container
          .read(databaseProvider)
          .transaction(() => busy.future);
      await tap(app, find.widgetWithText(FilledButton, 'Delete'));
      app.router.pop();
      await app.settle();
      expect(find.byTooltip('Character options'), findsNothing);
      busy.complete();
      await app.settle();
      await t.runAsync(() => other);
      await t.runAsync(saver.flush);

      final stored = await t.runAsync(
        () => app.container
            .read(productionRepositoryProvider)
            .getScriptLines('delete'),
      );
      expect([for (final l in stored!) l.text], ['To be', 'or maybe not']);
      await app.close();
    });
  });

  testWidgets('scenes: split, merge and rename can be undone', (t) async {
    final app = await openEditor(t, route: '/scenes');
    Future<void> undoes(String button, String confirm, String message) async {
      final before = app.script;
      if (find.text(button).evaluate().isEmpty) {
        await tap(app, find.byType(ExpansionTile).first);
      }
      await tap(app, find.text(button).first);
      await tap(app, find.widgetWithText(FilledButton, confirm));
      expect(find.text(message), findsOneWidget);
      expect(app.script, isNot(same(before)));
      await tap(app, find.text('Undo'));
      expect(app.script, same(before));
    }

    await undoes('Split', 'Split', 'Scene split in two');
    await undoes('Rename', 'Save', 'Scene renamed');
    await undoes('Merge Next', 'Merge', 'Scenes merged');
    await app.close();
  });
}
