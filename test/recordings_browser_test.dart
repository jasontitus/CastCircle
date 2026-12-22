import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/recording_paths.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/features/recording_studio/recording_sharing.dart';
import 'package:castcircle/features/recording_studio/studio_recorder.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_harness.dart';
import 'support/recording_fakes.dart';

class _Queue extends SyncQueue {
  _Queue() : super.forTesting(SlowUploads());

  final calls = <String>[];
  bool failCancel = false;
  Future<void> Function()? duringRetry;

  @override
  Future<void> cancel(String productionId, String lineId) async {
    calls.add('cancel $productionId $lineId');
    if (failCancel) throw StateError('no queue');
  }

  @override
  Future<void> deleteFromCloud({
    required String productionId,
    required String lineId,
    required String audioUrl,
    String? userId,
  }) async => calls.add('delete $audioUrl');

  @override
  Future<void> retryNow() async {
    calls.add('retry');
    await duringRetry?.call();
  }
}

void main() {
  late _Queue queue;
  late FakePlayer player;
  var signedIn = true;

  setUp(() {
    queue = _Queue();
    player = FakePlayer();
    signedIn = true;
  });
  tearDown(() => queue.stop());

  /// Two Hamlet takes, only the second one shared.
  Future<(AppHarness, List<ScriptLine>)> openBrowser(
    WidgetTester tester, {
    String organizerId = 'organizer',
    Size size = const Size(390, 844),
    double textScale = 1,
  }) async {
    final script = demoScript();
    final app = await AppHarness.pump(
      tester,
      size: size,
      textScale: textScale,
      production: testProduction(organizerId: organizerId),
      script: script,
      overrides: [
        studioRecorderFactoryProvider.overrideWithValue(FakeRecorder.new),
        takePlayerFactoryProvider.overrideWithValue(() => player),
        recordingUploadQueueProvider.overrideWithValue(queue),
        recordingUploadsReadyProvider.overrideWithValue(() => signedIn),
      ],
    );
    final lines = script.linesForCharacter('HAMLET').take(2).toList();
    final recordings = app.container.read(recordingsProvider.notifier);
    await tester.runAsync(() async {
      await recordings.loadForProduction('p1');
      final folder = await RecordingPaths.directory();
      for (final (index, line) in lines.indexed) {
        final file = File(p.join(folder.path, 'take$index.m4a'))
          ..writeAsBytesSync(List.filled(2048, 1));
        await recordings.add(
          Recording(
            id: 'take$index',
            scriptLineId: line.id,
            character: 'HAMLET',
            localPath: file.path,
            remoteUrl: index == 0 ? null : 'https://example.test/take1.m4a',
            durationMs: 1000,
            recordedAt: DateTime(2026),
          ),
        );
      }
    });
    await app.open('/recordings');
    return (app, lines);
  }

  Future<void> choose(AppHarness app, String item) async {
    await app.tester.tap(find.byTooltip('Recording options').first);
    await app.settle();
    await app.tester.tap(find.text(item));
    await app.settle();
  }

  testWidgets('Re-record opens the studio on exactly that line', (t) async {
    final (app, lines) = await openBrowser(t);
    await choose(app, 'Re-record');
    expect(app.location, contains('/recording-studio'));
    expect(find.text('Recording: HAMLET'), findsOneWidget);
    expect(find.text(lines.first.text), findsOneWidget);
    expect(find.byTooltip('Record again'), findsOneWidget);
    await app.close();
  });

  testWidgets('Play from the menu plays that take', (t) async {
    final (app, _) = await openBrowser(t);
    await choose(app, 'Play');
    expect(player.played.single, endsWith('take0.m4a'));
    await app.close();
  });

  for (final failCancel in [false, true]) {
    testWidgets('Delete asks, cancels the upload, then removes the take '
        '(cancel fails: $failCancel)', (t) async {
      final (app, lines) = await openBrowser(t);
      queue.failCancel = failCancel;
      final takes = app.container.read(recordingsProvider);
      final path = takes[lines.first.id]!.localPath;

      await choose(app, 'Delete');
      expect(find.text('Delete Recording?'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await app.settle();
      expect(app.container.read(recordingsProvider), hasLength(2));
      expect(queue.calls, isEmpty);

      await choose(app, 'Delete');
      await t.tap(find.text('Delete'));
      await app.settle();
      expect(queue.calls, ['cancel p1 ${lines.first.id}']);
      expect(app.container.read(recordingsProvider).keys, [lines.last.id]);
      expect(File(path).existsSync(), isFalse);
      await app.close();
    });
  }

  testWidgets('a take shared while the question was open goes from the cloud '
      'too', (t) async {
    final (app, lines) = await openBrowser(t);
    await choose(app, 'Delete');
    await t.runAsync(
      () => app.container
          .read(recordingsProvider.notifier)
          .markUploaded('p1', lines.first.id, 'https://example.test/0.m4a'),
    );
    await t.tap(find.text('Delete'));
    await app.settle();
    expect(queue.calls, [
      'cancel p1 ${lines.first.id}',
      'delete https://example.test/0.m4a',
    ]);
    await app.close();
  });

  testWidgets('so does one that is stored as shared while it is deleted', (
    t,
  ) async {
    final (app, lines) = await openBrowser(t);
    await choose(app, 'Delete');
    // The upload has reached the database, not yet the list.
    await t.runAsync(
      () => app.container
          .read(productionRepositoryProvider)
          .markRecordingUploaded(
            'p1',
            lines.first.id,
            'https://example.test/0.m4a',
          ),
    );
    await t.tap(find.text('Delete'));
    await app.settle();
    expect(queue.calls.last, 'delete https://example.test/0.m4a');
    await app.close();
  });

  for (final swipe in [false, true]) {
    testWidgets('a line recorded again while the question was open keeps the '
        'new take (swipe: $swipe)', (t) async {
      final (app, lines) = await openBrowser(t);
      if (swipe) {
        await t.drag(find.byType(Dismissible).first, const Offset(-380, 0));
        await app.settle();
      } else {
        await choose(app, 'Delete');
      }
      await t.runAsync(
        () => app.container
            .read(recordingsProvider.notifier)
            .add(
              Recording(
                id: 'again',
                scriptLineId: lines.first.id,
                character: 'HAMLET',
                localPath: '/nowhere/again.m4a',
                durationMs: 1000,
                recordedAt: DateTime(2026, 2),
              ),
            ),
      );
      await t.tap(find.text('Delete'));
      await app.settle();
      expect(
        app.container.read(recordingsProvider)[lines.first.id]!.id,
        'again',
      );
      expect(queue.calls, isEmpty);
      expect(find.textContaining('recorded again'), findsOneWidget);
      expect(t.takeException(), isNull);
      await app.close();
    });
  }

  testWidgets('swiping a row away still asks first', (t) async {
    final (app, lines) = await openBrowser(t);
    await t.drag(find.byType(Dismissible).first, const Offset(-380, 0));
    await app.settle();
    expect(find.text('Delete Recording?'), findsOneWidget);
    await t.tap(find.text('Delete'));
    await app.settle();
    expect(app.container.read(recordingsProvider).keys, [lines.last.id]);
    expect(t.takeException(), isNull);
    await app.close();
  });

  testWidgets('takes the cast cannot hear yet are marked and retried', (
    t,
  ) async {
    final (app, lines) = await openBrowser(t);
    expect(find.text('Not shared yet'), findsOneWidget);
    expect(
      find.text('1 recording is not shared with the cast yet.'),
      findsOneWidget,
    );
    await t.tap(find.text('Retry uploads'));
    await app.settle();
    expect(queue.calls, ['retry']);
    // It was not queued at all, so it is queued now.
    expect(queue.pending.single.lineId, lines.first.id);

    await app.settle();
    await t.runAsync(
      () => app.container
          .read(recordingsProvider.notifier)
          .markUploaded('p1', lines.first.id, 'https://example.test/0.m4a'),
    );
    await app.settle();
    expect(find.text('Not shared yet'), findsNothing);
    expect(find.text('Retry uploads'), findsNothing);
    await app.close();
  });

  testWidgets('a retry does not claim that a refused take is shared', (
    t,
  ) async {
    final (app, lines) = await openBrowser(t);
    final recordings = app.container.read(recordingsProvider.notifier);
    queue.duringRetry = () =>
        recordings.markSuperseded(lines.first.id, 'take0');
    await t.tap(find.text('Retry uploads'));
    await app.settle();
    expect(find.textContaining('All your recordings'), findsNothing);
    expect(find.textContaining('made on another device'), findsOneWidget);
    await app.close();
  });

  testWidgets('a take that a later one replaced is not waiting to be shared', (
    t,
  ) async {
    final (app, lines) = await openBrowser(t);
    await t.runAsync(() async {
      final recordings = app.container.read(recordingsProvider.notifier);
      await recordings.markSuperseded(lines.first.id, 'take0');
    });
    await app.settle();
    for (final reread in [false, true]) {
      if (reread) {
        await t.runAsync(
          () => app.container
              .read(recordingsProvider.notifier)
              .loadForProduction('p1'),
        );
        await app.settle();
      }
      expect(find.text('Newer take on another device'), findsOneWidget);
      expect(find.text('Not shared yet'), findsNothing);
      expect(find.text('Retry uploads'), findsNothing);
    }

    await t.runAsync(
      () => app.container
          .read(recordingsProvider.notifier)
          .markUploaded('p1', lines.first.id, 'https://example.test/0.m4a'),
    );
    await app.settle();
    expect(find.text('Newer take on another device'), findsNothing);
    await app.close();
  });

  testWidgets('signed out, Retry uploads says to sign in', (t) async {
    signedIn = false;
    final (app, _) = await openBrowser(t);
    await t.tap(find.text('Retry uploads'));
    await app.settle();
    expect(find.textContaining('Sign in to share'), findsOneWidget);
    expect(queue.calls, isEmpty);
    await app.close();
  });

  testWidgets('a production on this device only never mentions sharing', (
    t,
  ) async {
    final (app, _) = await openBrowser(t, organizerId: 'local');
    expect(find.text('Not shared yet'), findsNothing);
    expect(find.text('Retry uploads'), findsNothing);
    await choose(app, 'Delete');
    expect(find.textContaining('cloud'), findsNothing);
    await app.close();
  });

  for (final layout in layouts.entries) {
    testWidgets('the list fits: ${layout.key}', (t) async {
      final (app, _) = await openBrowser(
        t,
        size: layout.value.$1,
        textScale: layout.value.$2,
      );
      expect(t.takeException(), isNull);
      await app.close();
    });
  }

  testWidgets('the list meets the accessibility guidelines', (t) async {
    final handle = t.ensureSemantics();
    final (app, _) = await openBrowser(t);
    await expectLater(t, meetsGuideline(androidTapTargetGuideline));
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
    await expectLater(t, meetsGuideline(textContrastGuideline));
    handle.dispose();
    await app.close();
  });
}
