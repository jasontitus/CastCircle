import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart' show Recording;
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/demo_production_service.dart';
import 'package:castcircle/data/services/stt_adaptation_service.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/features/recording_studio/studio_take.dart';
import 'package:castcircle/main.dart'
    show databaseProvider, rootScaffoldMessengerKey, sharedPreferencesProvider;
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

SyncJob _job(String take, {String line = 'l1'}) => SyncJob(
  id: take,
  productionId: 'p',
  characterName: 'HAMLET',
  lineId: line,
  recordingId: take,
  localPath: '/nowhere/$take.m4a',
  durationMs: 1,
  createdAt: DateTime(2026),
);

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
  Future<WidgetRef> launch(
    WidgetTester tester, {
    Widget? home,
    Future<Map<String, dynamic>> Function(Production)? create,
  }) async {
    late WidgetRef captured;
    final preferences = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          sharedPreferencesProvider.overrideWithValue(preferences),
          scriptCloudProvider.overrideWithValue(server),
          connectivityChangesProvider.overrideWithValue(counted()),
          productionCreatorProvider.overrideWithValue(() => create),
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
    await teardownAccountState(
      ProviderScope.containerOf(ref.context, listen: false),
    );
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

  testWidgets('sharing sends the lines that were recorded before', (
    tester,
  ) async {
    final ref = await launch(tester);
    final file = File('${documents.path}/take.m4a')..writeAsStringSync('audio');
    await real(tester, () async {
      await signIn(ref, 'anna');
      for (final id in ['p', 'other']) {
        await ref.read(productionsProvider.notifier).add(_production(id));
      }
      final repository = ref.read(productionRepositoryProvider);
      await repository.saveRecording('p', _take('mine', path: file.path));
      await repository.saveRecording('other', _take('o', path: file.path));
      // Nothing is open: the takes are read from the device.
      await shareLocalProduction(ref, _production('p'));
    });
    final queue = ref.read(syncQueueProvider);
    final job = queue.pending.single;
    expect(job.recordingId, 'mine');
    expect(job.productionId, 'p');
    expect(job.userId, 'anna');

    // Sharing twice does not send them twice.
    await real(tester, () => shareLocalProduction(ref, _production('p')));
    expect(queue.pending, hasLength(1));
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

  group('a production whose join code was taken', () {
    late Production production;
    late Map<String, dynamic> reply;

    Future<WidgetRef> createIt(WidgetTester tester) async {
      final ref = await launch(tester, create: (_) async => reply);
      await real(tester, () async {
        await signIn(ref, 'anna');
        production = _production(
          'p',
          organizer: 'anna',
        ).copyWith(joinCode: 'TAKEN2');
        ref.read(currentProductionProvider.notifier).state = production;
        await ref
            .read(productionsProvider.notifier)
            .addPendingCloudCreation(production);
        await pumpEventQueue();
        await ref.read(productionCloudCreationProvider.notifier).retry('p');
      });
      return ref;
    }

    testWidgets('gets the one the cloud chose', (tester) async {
      reply = {'id': 'p', 'join_code': 'FRESH3'};
      final ref = await createIt(tester);
      expect(ref.read(productionCloudCreationProvider), isEmpty);
      expect(ref.read(currentProductionProvider)!.joinCode, 'FRESH3');
      expect(ref.read(productionsProvider).single.joinCode, 'FRESH3');
      final repository = ProductionRepository(db, accountNamespace: 'anna');
      await real(tester, () async {
        expect((await repository.getProduction('p'))!.joinCode, 'FRESH3');
        expect(await repository.getProductionCloudCreates(), isEmpty);
      });
    });

    for (final wrong in [
      {'id': 'other', 'join_code': 'FRESH3'},
      {'id': 'p', 'join_code': null},
    ]) {
      testWidgets('stays waiting after the reply $wrong', (tester) async {
        reply = wrong;
        final ref = await createIt(tester);
        expect(ref.read(productionCloudCreationProvider), contains('p'));
        expect(ref.read(currentProductionProvider)!.joinCode, 'TAKEN2');
      });
    }
  });

  testWidgets('upload problems are told once, with their number, until an '
      'upload succeeds', (tester) async {
    final ref = await launch(
      tester,
      home: MaterialApp(
        scaffoldMessengerKey: rootScaffoldMessengerKey,
        home: const Scaffold(),
      ),
    );
    await real(tester, () => signIn(ref, 'anna'));
    final queue = ref.read(syncQueueProvider);

    /// The messages shown until there are no more.
    Future<List<String>> messages() async {
      final shown = <SnackBar>{};
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(seconds: 1));
        shown.addAll(tester.widgetList(find.byType(SnackBar)));
        await tester.pump(const Duration(seconds: 8));
      }
      return [for (final bar in shown) (bar.content as Text).data!];
    }

    Future<void> run(Future<void> Function() body) => real(tester, () async {
      await body();
      queue.onRunEnded?.call();
    });
    Future<void> supersede(int count) => run(() async {
      for (var i = 0; i < count; i++) {
        await queue.onSuperseded!(_job('take$i'));
      }
    });

    final recordings = ref.read(recordingsProvider.notifier);
    await real(tester, () async {
      final production = _production('p', organizer: 'anna');
      await ref.read(productionsProvider.notifier).add(production);
      await recordings.loadForProduction('p');
      await recordings.add(_take('take0'));
    });
    await supersede(150);
    expect(await messages(), [contains('for 150 lines')]);
    expect(ref.read(recordingsProvider)['l1']!.superseded, isTrue);
    await supersede(1);
    expect(await messages(), isEmpty);
    await run(() async => queue.onFileMissing!(_job('gone')));
    expect(await messages(), [contains('A HAMLET recording is missing')]);

    for (var i = 0; i < 3; i++) {
      queue.enqueue(
        productionId: 'p',
        characterName: 'HAMLET',
        lineId: 'line$i',
        localPath: '/nowhere/$i.m4a',
        durationMs: 1,
      );
    }
    for (final job in queue.pending) {
      queue.onGaveUp!(job, 'offline');
    }
    expect(await messages(), [contains('3 recordings could not be sent')]);

    // An upload succeeds, so the superseded take kept quiet above is told.
    Future<void> uploaded(String line) => run(
      () => queue.onUploaded!(_job('take', line: line), 'https://x/a.m4a'),
    );
    await uploaded('l2');
    expect(await messages(), [contains('a newer HAMLET recording')]);

    // Not when it no longer matters.
    await supersede(1);
    await uploaded('l1');
    expect(await messages(), isEmpty, reason: 'recorded again');

    await supersede(1);
    expect(await messages(), hasLength(1));
    await supersede(1);
    await real(tester, () => recordings.remove('l1'));
    await uploaded('l2');
    expect(await messages(), isEmpty, reason: 'take deleted');

    await supersede(1);
    expect(await messages(), hasLength(1));
    await supersede(1);
    await real(tester, () async {
      await ref.read(productionsProvider.notifier).remove('p');
    });
    await run(() async {
      queue.onUploaded!(_job('take', line: 'l2'), 'https://x/a.m4a').ignore();
    });
    expect(await messages(), isEmpty, reason: 'production removed');
    queue.stop();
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

    test('keeping the old take while a sync sends the new one sends the old '
        'one again', () async {
      await repository.saveProduction(_production('p', organizer: 'anna'));
      final queue = SyncQueue.forTesting(
        _Uploads(),
        database: db,
        currentUserId: () => 'anna',
      );
      addTearDown(queue.reset);
      String file(String name) =>
          (File('${documents.path}/$name')..createSync()).path;
      final old = _take(
        'old',
        path: file('old.m4a'),
      ).copyWith(remoteUrl: 'https://x/recordings/old.m4a');
      final rejected = _take(
        'rejected',
        path: file('new.m4a'),
        at: DateTime(2026, 2),
      );
      await notifier.add(old);
      await notifier.add(rejected);
      await queue.enqueueMissing(
        account: 'anna',
        productionId: 'p',
        take: rejected,
      );
      final studio = StudioTake(
        line: testLine('l1', 'To be'),
        character: 'HAMLET',
        productionId: 'p',
        shared: true,
        partialPath: '/nowhere/partial.m4a',
        previous: old,
        recordings: notifier,
        queue: queue,
        adaptation: SttAdaptationService(db),
      )..saved = rejected;
      await studio.keepOld(notifier.state['l1']);

      final job = queue.pending.single;
      expect(job.localPath, old.localPath);
      expect(job.userId, 'anna');
      expect(job.recordedAt.isAfter(rejected.recordedAt), isTrue);
      // Not uploaded yet, so a sync sends it if this job is lost.
      final stored = (await repository.getRecordings('p'))['l1']!;
      expect(stored.id, job.recordingId);
      expect(stored.remoteUrl, isNull);
    });

    test('a take without a production is an error, not a silent loss', () {
      final homeless = RecordingsNotifier(repository);
      addTearDown(homeless.dispose);
      expect(homeless.add(_take('take1')), throwsStateError);
    });
  });
}
