import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart' show Recording;
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/demo_production_service.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/main.dart'
    show databaseProvider, sharedPreferencesProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/providers/script_saver.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/documents_directory.dart';
import 'support/fake_script_server.dart';

class _Uploads implements RecordingUploader {
  @override
  bool get isReady => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

typedef AsyncResult<T> = ({T? value, Object? error});

Production _production(String id, {String organizer = 'local'}) => Production(
  id: id,
  title: id,
  organizerId: organizer,
  createdAt: DateTime(2026),
  status: ProductionStatus.scriptImported,
);

Recording _take(String id, {String? path, DateTime? at}) => Recording(
  id: id,
  scriptLineId: 'l1',
  character: 'HAMLET',
  localPath: path ?? '/nowhere/$id.m4a',
  durationMs: 1,
  recordedAt: at ?? DateTime(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late FakeScriptServer server;
  late StreamController<List<ConnectivityResult>> connectivity;
  late int listeners;
  late Directory documents;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    server = FakeScriptServer()..userId = null;
    listeners = 0;
    documents = Directory.systemTemp.createTempSync('account_switch_test');
    useDocumentsDirectory(documents);
    connectivity = StreamController.broadcast();
  });
  tearDown(() async {
    await connectivity.close();
    await db.close();
    documents.deleteSync(recursive: true);
  });

  Stream<List<ConnectivityResult>> counted() => Stream.multi((controller) {
    listeners++;
    final subscription = connectivity.stream.listen(controller.add);
    controller.onCancel = () {
      listeners--;
      return subscription.cancel();
    };
  });

  /// The app, reduced to the ref that its screens and account handling use.
  Future<WidgetRef> launch(WidgetTester tester, {Widget? home}) async {
    late WidgetRef captured;
    final preferences = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          sharedPreferencesProvider.overrideWithValue(preferences),
          scriptCloudProvider.overrideWithValue(server),
          connectivityChangesProvider.overrideWithValue(counted()),
          scriptIssuePresenterProvider.overrideWithValue((_) => null),
          syncQueueProvider.overrideWithValue(
            SyncQueue.forTesting(
              _Uploads(),
              currentUserId: () => server.userId,
            ),
          ),
        ],
        child: Consumer(
          builder: (_, ref, _) {
            captured = ref;
            return home ?? const SizedBox();
          },
        ),
      ),
    );
    return captured;
  }

  /// Real time, for the database and the isolate that writes the backup.
  Future<T> real<T>(WidgetTester tester, Future<T> Function() body) async {
    late AsyncResult<T> result;
    await tester.runAsync(() async {
      result = await body().then(
        (value) => (value: value, error: null),
        onError: (Object error) => (value: null, error: error),
      );
      await pumpEventQueue();
    });
    if (result.error case final error?) throw error;
    return result.value as T;
  }

  Future<List<String>> productionsOf(String account) async => [
    for (final production in await ProductionRepository(
      db,
      accountNamespace: account,
    ).getAllProductions())
      production.id,
  ];

  Future<void> signIn(WidgetRef ref, String userId) {
    server.userId = userId;
    return setAccountIdentity(ref, userId);
  }

  Future<void> signOut(WidgetRef ref) async {
    await teardownAccountState(ref);
    server.userId = null;
    await setAccountIdentity(ref, null);
  }

  testWidgets('signing in keeps what was made as a guest visible', (
    tester,
  ) async {
    final ref = await launch(tester);
    await real(tester, () async {
      await ref.read(productionsProvider.notifier).add(_production('guest'));
      await signIn(ref, 'anna');
      await ref
          .read(productionsProvider.notifier)
          .add(_production('second', organizer: 'anna'));
    });
    expect(
      ref.read(productionsProvider).map((p) => p.id),
      unorderedEquals(['guest', 'second']),
    );
    expect(await real(tester, () => productionsOf('anna')), hasLength(2));
  });

  testWidgets('the next account saves under its own name', (tester) async {
    final ref = await launch(tester);
    await real(tester, () async {
      await signIn(ref, 'anna');
      final notifier = ref.read(productionsProvider.notifier);
      await notifier.add(_production('annas', organizer: 'anna'));
      await signOut(ref);
      expect(ref.read(productionsProvider), isEmpty);
      await signIn(ref, 'ben');
      await ref.read(productionsProvider.notifier).addAll([
        _production('bens', organizer: 'ben'),
      ]);
    });
    expect(ref.read(productionsProvider).map((p) => p.id), ['bens']);
    expect(await real(tester, () => productionsOf('anna')), ['annas']);
    expect(await real(tester, () => productionsOf('ben')), ['bens']);
  });

  testWidgets('connectivity listeners do not pile up', (tester) async {
    final ref = await launch(tester);
    await real(tester, () async {
      await signIn(ref, 'user-0');
      await pumpEventQueue();
    });
    final after = listeners;
    await real(tester, () async {
      for (var i = 1; i < 4; i++) {
        await signOut(ref);
        await signIn(ref, 'user-$i');
        await pumpEventQueue();
      }
    });
    expect(listeners, after);
  });

  testWidgets('an edit that could not be stored is still there after opening '
      'another production', (tester) async {
    final ref = await launch(tester);
    await real(tester, () async {
      await signIn(ref, 'anna');
      final p = _production('p', organizer: 'anna');
      final q = _production('q', organizer: 'anna');
      await ref.read(productionsProvider.notifier).addAll([p, q]);
      setCurrentProduction(ref, p, script: testScript([testLine('l1', 'Old')]));
      await persistScript(ref);

      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON script_lines '
        "BEGIN SELECT RAISE(ABORT, 'disk is full'); END",
      );
      ref.read(currentScriptProvider.notifier).state = testScript([
        testLine('l1', 'New'),
      ]);
      await flushScriptSave(ref);
      setCurrentProduction(ref, q);
      await pumpEventQueue();
      setCurrentProduction(ref, p);
      final script = await loadPersistedScript(ref, 'p');
      expect(script!.lines.single.text, 'New');

      // Somebody else on this device sees what is stored.
      await signOut(ref);
      await signIn(ref, 'ben');
      final stored = await loadPersistedScript(ref, 'p');
      expect(stored!.lines.single.text, 'Old');
      await db.customStatement('DROP TRIGGER full');
    });
  });

  testWidgets('an edit survives leaving the editor at once', (tester) async {
    final open = ValueNotifier(true);
    addTearDown(open.dispose);
    late WidgetRef editor;
    final ref = await launch(
      tester,
      home: ValueListenableBuilder(
        valueListenable: open,
        builder: (_, isOpen, _) => isOpen
            ? Consumer(
                builder: (_, ref, _) {
                  editor = ref;
                  return const SizedBox();
                },
              )
            : const SizedBox(),
      ),
    );
    final line = testLine('l1', 'before');
    await real(tester, () async {
      await ref.read(productionsProvider.notifier).add(_production('p'));
      setCurrentProduction(ref, _production('p'), script: testScript([line]));
      await persistScript(ref);
    });

    editor.read(currentScriptProvider.notifier).state = testScript([
      line.copyWith(text: 'AFTER'),
    ]);
    scheduleScriptSave(editor);
    await tester.pump(const Duration(milliseconds: 100));
    open.value = false;
    await tester.pump(const Duration(seconds: 2));
    for (var i = 0; i < 10; i++) {
      await real(tester, pumpEventQueue);
      await tester.pump();
    }

    final saved = await real(
      tester,
      () => ProductionRepository(db).getScriptLines('p'),
    );
    expect(saved.single.text, 'AFTER');
  });

  testWidgets('sharing a guest production moves it to the account', (
    tester,
  ) async {
    final ref = await launch(tester);
    final line = testLine('l1', 'To be');
    await real(tester, () async {
      await ref.read(productionsProvider.notifier).add(_production('p'));
      setCurrentProduction(ref, _production('p'), script: testScript([line]));
      await persistScript(ref);
    });
    await expectLater(
      real(tester, () => shareLocalProduction(ref, _production('p'))),
      throwsA(isA<ScriptCloudException>()),
    );

    final shared = await real(tester, () async {
      await signIn(ref, 'anna');
      return shareLocalProduction(ref, _production('p'));
    });
    expect(shared.organizerId, 'anna');
    expect(shared.joinCode, hasLength(6));
    expect(ref.read(currentProductionProvider)!.organizerId, 'anna');
    expect(ref.read(productionsProvider).single.organizerId, 'anna');
    // Not in the cloud yet, so the script waits for it.
    expect(server.calls, isNot(contains('replace')));

    // The server confirms the production.
    await real(tester, () async {
      await ProductionRepository(db).markProductionCloudCreateSynced('p');
      // Nobody has to ask for the script: it follows by itself.
      await ref.read(productionCloudCreationProvider.notifier).reload();
      await pumpEventQueue(times: 200);
    });
    expect(server.texts('p'), ['To be']);
  });

  testWidgets('the demo is never shared, and reopening keeps its lines', (
    tester,
  ) async {
    final ref = await launch(tester);
    final demo = await real(tester, () async {
      await signIn(ref, 'anna');
      return DemoProductionService.instance.load(ref);
    });
    await expectLater(
      real(tester, () => shareLocalProduction(ref, demo)),
      throwsA(isA<ScriptCloudException>()),
    );
    final before = [
      for (final line in ref.read(currentScriptProvider)!.lines) line.id,
    ];
    await real(tester, () => DemoProductionService.instance.load(ref));
    expect([
      for (final line in ref.read(currentScriptProvider)!.lines) line.id,
    ], before);
  });

  testWidgets('a single invitation waits for a connection', (tester) async {
    final ref = await launch(tester);
    final rows = await real(tester, () async {
      await signIn(ref, 'anna');
      await ref
          .read(productionsProvider.notifier)
          .add(_production('p', organizer: 'anna'));
      final cast = ref.read(castMembersProvider.notifier);
      await cast.loadForProduction('p');
      await cast.saveInvitation(
        const CastMemberModel(
          id: 'm1',
          productionId: 'p',
          characterName: 'HAMLET',
          displayName: 'Ben',
          role: CastRole.primary,
        ),
      );
      return ProductionRepository(
        db,
        accountNamespace: 'anna',
      ).getPendingCastInvitations();
    });
    expect(rows.single.localMemberId, 'm1');
    expect(ref.read(castMembersProvider).single.displayName, 'Ben');
  });

  testWidgets('two people see their own takes', (tester) async {
    final ref = await launch(tester);
    Future<List<String>> takesOf(String user) async {
      await signIn(ref, user);
      await ref.read(productionsProvider.notifier).addAll([
        _production('p', organizer: 'anna'),
      ]);
      ref.read(currentProductionProvider.notifier).state = _production('p');
      await ref.read(recordingsProvider.notifier).loadForProduction('p');
      return [for (final take in ref.read(recordingsProvider).values) take.id];
    }

    await real(tester, () async {
      expect(await takesOf('anna'), isEmpty);
      await ref.read(recordingsProvider.notifier).add(_take('annas'));
      await signOut(ref);
      expect(await takesOf('ben'), isEmpty);
      await ref.read(recordingsProvider.notifier).add(_take('bens'));
      await signOut(ref);
      expect(await takesOf('anna'), ['annas']);
      await signOut(ref);
      expect(await takesOf('ben'), ['bens']);
    });
  });

  testWidgets('removing a production ends its uploads and waiting edits', (
    tester,
  ) async {
    final ref = await launch(tester);
    await real(tester, () async {
      await signIn(ref, 'anna');
      final production = _production('p', organizer: 'anna');
      await ref.read(productionsProvider.notifier).add(production);
      ref
          .read(syncQueueProvider)
          .enqueue(
            productionId: 'p',
            characterName: 'HAMLET',
            lineId: 'l1',
            localPath: (File('${documents.path}/a.m4a')..createSync()).path,
            durationMs: 1,
          );
      final saver = ref.read(scriptSaverProvider)
        ..schedule(
          production,
          testScript([testLine('l1', 'To be')]),
          const Duration(hours: 1),
        );
      await ref.read(productionsProvider.notifier).remove('p');
      await saver.flush();

      expect(ref.read(syncQueueProvider).pendingCount, 0);
      final repository = ProductionRepository(db, accountNamespace: 'anna');
      expect(await repository.getScriptLines('p'), isEmpty);
      expect(await repository.getScriptPushes('anna'), isEmpty);
    });
  });

  testWidgets('takes in a production found again belong to who found it', (
    tester,
  ) async {
    final ref = await launch(tester);
    await real(tester, () async {
      // Joined in a very old version, which stored neither account nor cast.
      final production = _production('p', organizer: 'director');
      final old = ProductionRepository(db, accountNamespace: '__legacy__');
      await old.saveProduction(production);
      await db.customStatement(
        'INSERT INTO recordings (id, production_id, script_line_id, '
        'character, local_path, duration_ms, recorded_at) '
        "VALUES ('annas', 'p', 'l1', 'HAMLET', '/nowhere/a.m4a', 1, 0)",
      );
      Future<Iterable<String>> takesOf(String user) async {
        await signIn(ref, user);
        await ref.read(productionsProvider.notifier).addAll([production]);
        final takes = await ref
            .read(productionRepositoryProvider)
            .getRecordings('p');
        await signOut(ref);
        return takes.values.map((take) => take.id);
      }

      expect(await takesOf('anna'), ['annas']);
      expect(await takesOf('ben'), isEmpty);
      expect(await takesOf('anna'), ['annas']);
    });
  });

  group('takes', () {
    late ProductionRepository repository;
    late RecordingsNotifier notifier;
    setUp(() async {
      repository = ProductionRepository(db);
      notifier = RecordingsNotifier(repository);
      addTearDown(notifier.dispose);
      await repository.saveProduction(_production('p'));
      await notifier.loadForProduction('p');
    });

    test('a new take is not marked with the upload of the old one', () async {
      await notifier.add(_take('take1'));
      await notifier.add(_take('take2'));
      await notifier.markUploaded(
        'p',
        'l1',
        'https://x/recordings/take1.m4a',
        expectedRecordingId: 'take1',
      );
      expect(notifier.state['l1']!.remoteUrl, isNull);
      expect((await repository.getRecordings('p'))['l1']!.remoteUrl, isNull);
    });

    group('changed while a background upload was running', () {
      const url = 'https://x/recordings/take1.m4a';
      late SyncQueue queue;

      setUp(() async {
        await repository.saveProduction(_production('p', organizer: 'anna'));
        queue = SyncQueue.forTesting(
          _Uploads(),
          database: db,
          currentUserId: () => 'anna',
        );
        addTearDown(queue.reset);
      });

      Future<Set<String>> uploaded([Recording? take]) async {
        await reconcileUploadedTake(
          repository: repository,
          queue: queue,
          productionId: 'p',
          uploaded: take ?? _take('take1'),
          audioUrl: url,
          userId: 'anna',
          onResend: (take) => notifier.refresh('p', take),
        );
        return queue.pendingCloudDeletes();
      }

      test('the cloud copy goes too', () async {
        await notifier.add(_take('take1'));
        expect(await uploaded(), isEmpty);
        await notifier.remove('l1');
        expect(await uploaded(), {url});
      });

      test('a newer take replaces it by itself', () async {
        await notifier.add(_take('take1'));
        await notifier.remove('l1');
        await notifier.add(_take('take2'));
        expect(await uploaded(), isEmpty);
      });

      group('and the actor kept the old take:', () {
        final rejected = _take('take2', at: DateTime(2026, 2));
        late Recording old;
        setUp(() {
          final file = File('${documents.path}/take1.m4a')..createSync();
          old = _take('take1', path: file.path);
        });

        for (final shared in [true, false]) {
          test('the old one goes up again as the latest '
              '(shared before: $shared)', () async {
            await notifier.add(shared ? old.copyWith(remoteUrl: url) : old);
            expect(await uploaded(rejected), isEmpty);

            final job = queue.pending.single;
            expect(job.recordingId, 'take1');
            expect(job.localPath, old.localPath);
            expect(job.userId, 'anna');
            expect(job.recordedAt.isAfter(rejected.recordedAt), isTrue);
            // Not uploaded yet, so a sync sends it if this job is lost.
            for (final take in [
              notifier.state['l1']!,
              (await repository.getRecordings('p'))['l1']!,
            ]) {
              expect(take.id, 'take1');
              expect(take.remoteUrl, isNull);
              expect(take.recordedAt.isAfter(rejected.recordedAt), isTrue);
            }
          });
        }

        test('nothing is sent when its file is gone', () async {
          await notifier.add(_take('take1').copyWith(remoteUrl: url));
          await uploaded(rejected);
          expect(queue.pending, isEmpty);
          expect(notifier.state['l1']!.remoteUrl, url);
        });

        test('nothing is sent while the actor still has the new one', () async {
          await notifier.add(rejected.copyWith(remoteUrl: url));
          await uploaded(rejected);
          expect(queue.pending, isEmpty);
        });
      });

      test('leaving the production is not deleting the take', () async {
        await notifier.add(_take('take1'));
        await repository.deleteProduction('p');
        expect(await uploaded(), isEmpty);
      });
    });

    test('a take without a production is an error, not a silent loss', () {
      final homeless = RecordingsNotifier(repository);
      addTearDown(homeless.dispose);
      expect(homeless.add(_take('take1')), throwsStateError);
    });
  });
}
