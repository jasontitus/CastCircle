import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/rehearsal/rehearsal_takes.dart';
import 'package:castcircle/features/rehearsal/save_takes_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('takes');
    PathProviderPlatform.instance = _Paths(root.path);
  });
  tearDown(() => root.deleteSync(recursive: true));

  RehearsalTake take(
    String lineId, {
    bool matched = true,
    int sequence = 1,
    String words = 'new',
    bool voiceHeard = true,
  }) {
    final path = '${root.path}/${RehearsalTake.temporaryFileName(lineId)}';
    File(path).writeAsStringSync(words);
    return RehearsalTake(
      lineId: lineId,
      path: path,
      durationMs: 1000,
      matched: matched,
      sequence: sequence,
      voiceHeard: voiceHeard,
    );
  }

  Recording studioTake(String lineId, {String? path}) {
    final file = File(path ?? '${root.path}/recordings/$lineId.m4a')
      ..createSync(recursive: true)
      ..writeAsStringSync('studio');
    return Recording(
      id: 'studio-$lineId',
      scriptLineId: lineId,
      character: 'ANNE',
      localPath: file.path,
      durationMs: 1000,
      recordedAt: DateTime(2026),
    );
  }

  group('saving', () {
    final saved = <String, Recording>{};
    final log = <String>[];
    setUp(() {
      saved.clear();
      log.clear();
    });

    RehearsalTakeSaver saver({
      Map<String, Recording> existing = const {},
      bool Function(Recording)? rowFails,
      Set<String> inUse = const {},
    }) => RehearsalTakeSaver(
      character: 'ANNE',
      previousRecording: (lineId) => existing[lineId],
      saveRow: (recording) async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (rowFails?.call(recording) ?? false) throw StateError('disk full');
        saved[recording.scriptLineId] = recording;
        log.add('row ${recording.scriptLineId}');
      },
      enqueueUpload: (recording) {
        // The row must exist, and the file must be the final one.
        expect(File(recording.localPath).existsSync(), isTrue);
        log.add('upload ${recording.scriptLineId}');
      },
      isFileInUse: inUse.contains,
    );

    test('a take gets its own file, a row, then an upload', () async {
      final a = take('a');
      expect(await saver().save([a]), isEmpty);
      expect(log, ['row a', 'upload a']);
      expect(File(saved['a']!.localPath).readAsStringSync(), 'new');
      expect(File(a.path).existsSync(), isFalse);
    });

    test('when the row fails, both takes survive', () async {
      final old = studioTake('a');
      final a = take('a');
      final b = take('b');
      final failed = await saver(
        existing: {'a': old},
        rowFails: (recording) => recording.scriptLineId == 'a',
      ).save([a, b]);

      expect(failed, [a]);
      expect(File(a.path).existsSync(), isTrue, reason: 'can be retried');
      expect(File(old.localPath).readAsStringSync(), 'studio');
      expect(log, ['row b', 'upload b']);
      expect(
        Directory('${root.path}/recordings').listSync(),
        hasLength(2),
        reason: 'no stray copy of the failed one',
      );
    });

    test('a replaced file goes only when nothing else needs it', () async {
      final free = studioTake('a');
      final uploading = studioTake('b');
      final elsewhere = studioTake('c', path: '${root.path}/other/c.m4a');
      await saver(
        existing: {'a': free, 'b': uploading, 'c': elsewhere},
        inUse: {uploading.localPath},
      ).save([take('a'), take('b'), take('c')]);
      expect(File(free.localPath).existsSync(), isFalse);
      expect(File(uploading.localPath).existsSync(), isTrue);
      expect(File(elsewhere.localPath).existsSync(), isTrue);
    });
  });

  test('a matched take is kept over a later one that is not', () {
    final good = take('a', sequence: 1);
    expect(take('a', sequence: 2, matched: false).isBetterThan(good), isFalse);
    expect(take('a', sequence: 2).isBetterThan(good), isTrue);
    expect(good.isBetterThan(take('a', sequence: 2)), isFalse);

    // Unchecked takes: one with a voice in it over one that sounded silent.
    final spoken = take('a', matched: false);
    final silent = take('a', matched: false, sequence: 2, voiceHeard: false);
    expect(silent.isBetterThan(spoken), isFalse);
    expect(spoken.isBetterThan(silent), isTrue);
  });

  test('old captures are swept, other files are not', () async {
    final old = File(take('a').path);
    final unfinished = File(
      p.join(root.path, '.${p.basename(old.path)}.1234.recovery.caf'),
    )..writeAsStringSync('x');
    final recent = File(take('b').path);
    final other = File('${root.path}/something.m4a')..writeAsStringSync('x');
    final longAgo = DateTime.now().subtract(const Duration(days: 3));
    old.setLastModifiedSync(longAgo);
    unfinished.setLastModifiedSync(longAgo);
    other.setLastModifiedSync(longAgo);
    await RehearsalTake.sweepLeftovers(root);
    expect(old.existsSync(), isFalse);
    expect(unfinished.existsSync(), isFalse);
    expect(recent.existsSync(), isTrue);
    expect(other.existsSync(), isTrue);
  });

  group('the save question', () {
    Future<Future<SaveTakesDecision?>> ask(
      WidgetTester tester,
      List<RehearsalTake> takes, {
      Set<String> recorded = const {},
    }) async {
      late Future<SaveTakesDecision?> decision;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => decision = SaveTakesDialog.show(
                context,
                plan: SaveTakesPlan(takes, hasRecording: recorded.contains),
              ),
              child: const Text('ask'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('ask'));
      await tester.pumpAndSettle();
      return decision;
    }

    testWidgets('saves only new, matched lines unless told otherwise', (
      tester,
    ) async {
      final fresh = take('new');
      final fumbled = take('fumbled', matched: false);
      final recorded = take('recorded');
      final decision = await ask(
        tester,
        [fresh, fumbled, recorded],
        recorded: {'recorded'},
      );
      await tester.tap(find.text('Save 1 line'));
      await tester.pumpAndSettle();
      expect(((await decision)! as SaveTakes).takes, [fresh]);
    });

    testWidgets('replacing has to be chosen', (tester) async {
      final recorded = take('recorded');
      final decision = await ask(tester, [recorded], recorded: {'recorded'});
      final save = find.widgetWithText(FilledButton, 'Save');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);

      await tester.tap(find.text('Replace 1 line already recorded'));
      await tester.pump();
      await tester.tap(find.text('Save 1 line'));
      await tester.pumpAndSettle();
      expect(((await decision)! as SaveTakes).takes, [recorded]);
    });

    testWidgets('fits a small phone with large text', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await ask(
        tester,
        [take('a'), take('b', matched: false), take('c', matched: false)],
        recorded: {'c'},
      );
      expect(tester.takeException(), isNull);
    });
  });
}
