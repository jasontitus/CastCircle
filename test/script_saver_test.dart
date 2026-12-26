import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/providers/script_saver.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_script_server.dart';

class _NoUploads implements RecordingUploader {
  @override
  bool get isReady => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

Production _production(String id, {String organizer = 'me'}) => Production(
  id: id,
  title: 'Play $id',
  organizerId: organizer,
  createdAt: DateTime(2026),
  status: ProductionStatus.scriptImported,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late FakeScriptServer server;
  late List<ScriptSyncIssue> asked;
  late StreamController<List<ConnectivityResult>> connectivity;
  ScriptSyncDecision Function(ScriptSyncIssue issue)? answer;
  late bool rehearsing;

  /// One run of the app; a second one is a restart.
  ProviderContainer launch({String account = 'me'}) {
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        scriptCloudProvider.overrideWithValue(server),
        connectivityChangesProvider.overrideWithValue(connectivity.stream),
        syncQueueProvider.overrideWithValue(SyncQueue.forTesting(_NoUploads())),
        activeAccountNamespaceProvider.overrideWith((ref) => account),
        isRehearsingOrRecordingProvider.overrideWithValue(() => rehearsing),
        scriptIssuePresenterProvider.overrideWithValue((issue) {
          asked.add(issue);
          final decide = answer;
          return decide == null ? null : Future.value(decide(issue));
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    server = FakeScriptServer();
    asked = [];
    connectivity = StreamController.broadcast();
    addTearDown(connectivity.close);
    answer = null;
    rehearsing = false;
  });
  tearDown(() => db.close());

  ProductionRepository repository([String account = 'me']) =>
      ProductionRepository(db, accountNamespace: account);

  Future<List<String>> stored(String id) async => [
    for (final line in await repository().getScriptLines(id)) line.text,
  ];

  void open(
    ProviderContainer app,
    Production production,
    ParsedScript? script,
  ) {
    app.read(scriptSaverProvider);
    app.read(currentScriptProvider.notifier).state = null;
    app.read(currentProductionProvider.notifier).state = production;
    app.read(currentScriptProvider.notifier).state = script;
  }

  Future<ScriptPersistStatus> save(
    ProviderContainer app,
    Production production,
    ParsedScript script,
  ) async {
    app.read(currentScriptProvider.notifier).state = script;
    return (await app.read(scriptSaverProvider).save(production, script))
        .status;
  }

  Future<void> settle() => pumpEventQueue(times: 200);

  Future<void> diskFull() => db.customStatement(
    'CREATE TRIGGER full BEFORE INSERT ON script_lines '
    "BEGIN SELECT RAISE(ABORT, 'disk is full'); END",
  );
  Future<void> spaceFreed() => db.customStatement('DROP TRIGGER full');

  final p = _production('p');
  final a = testLine('a', 'To be');
  final b = testLine('b', 'or not to be');
  final c = testLine('c', 'that is the question');
  final original = testScript([a, b, c], [testScene('s1', 0, 2)]);

  /// The script is on this device and in the cloud, in the same version.
  Future<ProviderContainer> synced() async {
    await repository().saveProduction(p);
    final app = launch();
    open(app, p, original);
    expect(await save(app, p, original), ScriptPersistStatus.cloudSynced);
    server.calls.clear();
    return app;
  }

  ParsedScript edited(String text) =>
      testScript([a, b.copyWith(text: text), c], original.scenes);

  group('local save', () {
    test('an edit is stored for the production it was made in', () async {
      final q = _production('q');
      await repository().saveProduction(p);
      await repository().saveProduction(q);
      final other = testScript([testLine('z', 'Other play')]);
      final app = launch();
      await save(app, q, other);
      open(app, p, original);
      app
          .read(scriptSaverProvider)
          .schedule(p, original, const Duration(milliseconds: 800));

      open(app, q, other); // well within the delay
      await settle();

      expect(await stored('p'), [
        'To be',
        'or not to be',
        'that is the question',
      ]);
      expect(await stored('q'), ['Other play']);
    });

    test('leaving the app stores and sends a waiting edit at once', () async {
      final app = await synced();
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('or maybe'), const Duration(minutes: 1));

      saver.didChangeAppLifecycleState(AppLifecycleState.paused);
      await settle();

      expect(await stored('p'), contains('or maybe'));
      expect(server.texts('p'), contains('or maybe'));
    });

    test('leaving the app sends an edit that was only stored', () async {
      final app = await synced();
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('or maybe'), Duration.zero);
      await settle();
      expect(await stored('p'), contains('or maybe'));
      expect(server.calls, isEmpty, reason: 'still collecting edits');

      saver.didChangeAppLifecycleState(AppLifecycleState.paused);
      await settle();
      expect(server.texts('p'), contains('or maybe'));
    });

    test('signing out stores a waiting edit for its own account', () async {
      final app = await synced();
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('or maybe'), const Duration(minutes: 1));

      final saving = saver.prepareForSignOut();
      app.read(currentScriptProvider.notifier).state = null;
      app.read(currentProductionProvider.notifier).state = null;
      server.userId = null;
      app.read(activeAccountNamespaceProvider.notifier).state =
          guestAccountNamespace;
      await saving;

      expect(await stored('p'), contains('or maybe'));
      expect(
        (await repository().getScriptPushes('me')).single.productionId,
        'p',
      );

      // Somebody else signs in on this device: not theirs to send.
      server.userId = 'someone';
      final theirs = launch(account: 'someone');
      await theirs.read(scriptSaverProvider).drain();
      expect(server.texts('p'), isNot(contains('or maybe')));

      server.userId = 'me';
      final mine = launch();
      await mine.read(scriptSaverProvider).drain();
      expect(server.texts('p'), contains('or maybe'));
    });

    test('an edit made while the one before is being written', () async {
      final app = await synced();
      final saver = app.read(scriptSaverProvider);
      final busy = Completer<void>();
      final other = db.transaction(() => busy.future);
      final first = saver.save(p, edited('first'));
      await settle();
      saver.schedule(p, edited('second'), const Duration(minutes: 1));
      busy.complete();
      await other;
      await first;
      expect(await stored('p'), contains('first'));

      await saver.flush();
      expect(await stored('p'), contains('second'));
      expect(server.texts('p'), contains('second'));
    });

    test('an import that cannot be stored leaves everything as it was, '
        'also later', () async {
      final app = await synced();
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('waiting'), const Duration(minutes: 1));
      app.read(currentScriptProvider.notifier).state = edited('waiting');
      final before = app.read(currentScriptProvider);
      final imported = testScript([
        testLine('n1', 'To be'),
        testLine('n2', 'Another play entirely'),
      ]);
      await diskFull();
      await expectLater(saver.replace(p, imported), throwsA(anything));
      expect(app.read(currentScriptProvider), same(before));

      await spaceFreed();
      saver.didChangeAppLifecycleState(AppLifecycleState.paused);
      await settle();
      expect(await stored('p'), contains('waiting'));
      expect(server.texts('p'), contains('waiting'));
    });

    test('a first import that cannot be stored is not on screen', () async {
      await repository().saveProduction(p);
      final app = launch();
      open(app, p, null);
      await diskFull();
      final saver = app.read(scriptSaverProvider);
      await expectLater(saver.replace(p, original), throwsA(anything));
      expect(app.read(currentScriptProvider), isNull);
      await spaceFreed();
      await saver.flush();
      expect(await stored('p'), isEmpty);
    });

    test('a failed save is tried again and lines never change owner', () async {
      final app = await synced();
      final q = _production('q');
      await repository().saveProduction(q);

      // The same lines under another production would leave p empty.
      await expectLater(save(app, q, original), throwsStateError);
      expect(await stored('p'), hasLength(3));
      expect(await stored('q'), isEmpty);
    });

    test('a castmate keeps edits local and never pushes', () async {
      final theirs = _production('p', organizer: 'director');
      await repository().saveProduction(theirs);
      final app = launch();
      expect(
        await save(app, theirs, original),
        ScriptPersistStatus.cloudSkipped,
      );
      await app.read(scriptSaverProvider).drain();
      expect(server.calls, isEmpty);
      expect(await stored('p'), hasLength(3));
    });
  });

  group('sending', () {
    test('one edited line sends one line', () async {
      final app = await synced();
      expect(
        await save(app, p, edited('or maybe')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(server.calls, ['changes']);
      expect(server.lastUpserts.single['id'], 'b');
      expect(server.texts('p'), ['To be', 'or maybe', 'that is the question']);
    });

    test('nothing is sent when nothing changed', () async {
      final app = await synced();
      expect(await save(app, p, original), ScriptPersistStatus.cloudSynced);
      expect(server.calls, isEmpty);
    });

    test('an unmigrated server gets the whole script', () async {
      final app = await synced();
      server.migrated = false;
      expect(
        await save(app, p, edited('or maybe')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(server.calls, ['replace']);
      expect(server.texts('p'), contains('or maybe'));
    });

    test('an offline edit is sent after a restart', () async {
      final first = await synced();
      server.offline = StateError('no network');
      expect(
        await save(first, p, edited('or maybe')),
        ScriptPersistStatus.cloudFailed,
      );
      first.dispose();

      server.offline = null;
      await launch().read(scriptSaverProvider).drain();
      expect(server.texts('p'), contains('or maybe'));
      expect(await repository().getScriptPushes('me'), isEmpty);
    });

    test('an offline edit is sent when the network returns', () async {
      final app = await synced();
      server.offline = StateError('no network');
      await save(app, p, edited('or maybe'));
      connectivity.add([ConnectivityResult.none]);
      await settle();
      expect(server.texts('p'), isNot(contains('or maybe')));

      server.offline = null;
      connectivity.add([ConnectivityResult.wifi]);
      await settle();
      expect(server.texts('p'), contains('or maybe'));
    });

    test("an account change in the middle keeps the other's edits", () async {
      final app = await synced();
      final q = _production('q');
      await repository().saveProduction(q);
      server.offline = StateError('no network');
      await save(app, p, edited('or maybe'));
      await save(app, q, testScript([testLine('z', 'Other play')]));
      server.offline = null;
      server.duringNextSave = () async => server.userId = 'someone';
      await app.read(scriptSaverProvider).drain();
      expect(server.texts('p'), contains('or maybe'));
      expect(server.texts('q'), isEmpty, reason: 'someone may not send it');

      server.userId = 'me';
      await app.read(scriptSaverProvider).drain();
      expect(server.texts('q'), ['Other play']);
    });

    test('an edit made during a push is not marked as sent', () async {
      final app = await synced();
      server.duringNextSave = () => repository().saveEditedScript(
        'p',
        edited('second').lines,
        original.scenes,
        account: 'me',
      );
      await save(app, p, edited('first'));
      expect(server.texts('p'), contains('first'));
      expect(await repository().getScriptPushes('me'), hasLength(1));

      await app.read(scriptSaverProvider).drain();
      expect(server.texts('p'), contains('second'));
      expect(await repository().getScriptPushes('me'), isEmpty);
      expect(asked, isEmpty);
    });

    test('a lost reply is not mistaken for somebody else', () async {
      final app = await synced();
      server.loseNextReply = true;
      expect(
        await save(app, p, edited('first')),
        ScriptPersistStatus.cloudFailed,
      );
      expect(
        await save(app, p, edited('second')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(server.texts('p'), contains('second'));
      expect(asked, isEmpty);
    });

    test('two failed pushes after a lost reply still recognize it', () async {
      final app = await synced();
      server.loseNextReply = true;
      await save(app, p, edited('first'));
      server.offline = StateError('no network');
      await save(app, p, edited('second'));
      server.offline = null;
      expect(
        await save(app, p, edited('third')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(asked, isEmpty);
    });
  });

  group('conflict', () {
    final theirs = testScript([
      a.copyWith(text: 'THEIRS'),
      b,
      c,
    ], original.scenes);

    Future<ProviderContainer> conflicted() async {
      final app = await synced();
      server.editElsewhere('p', theirs);
      expect(
        await save(app, p, edited('mine')),
        ScriptPersistStatus.cloudFailed,
      );
      return app;
    }

    test('nothing is overwritten and autosave stops asking', () async {
      final app = await conflicted();
      expect(server.texts('p').first, 'THEIRS');
      expect(await stored('p'), contains('mine'));
      expect(asked.first, isA<ScriptConflictIssue>());

      server.calls.clear();
      await save(app, p, edited('mine again'));
      expect(server.calls, isEmpty, reason: 'no blind retry');
      expect(await stored('p'), contains('mine again'));
    });

    test('keep mine', () async {
      answer = (_) => ScriptSyncDecision.keepMine;
      await conflicted();
      await settle();
      expect(server.texts('p'), ['To be', 'mine', 'that is the question']);
      expect(await repository().getScriptPushes('me'), isEmpty);
      expect(asked, hasLength(1));
    });

    test("use the cast's version", () async {
      answer = (_) => ScriptSyncDecision.useCastVersion;
      final app = await conflicted();
      await settle();
      expect(server.texts('p').first, 'THEIRS');
      expect(await stored('p'), [
        'THEIRS',
        'or not to be',
        'that is the question',
      ]);
      expect(app.read(currentScriptProvider)!.lines.first.text, 'THEIRS');
      expect(await repository().getScriptPushes('me'), isEmpty);
    });

    test('decide later asks again when the production is reopened', () async {
      answer = (_) => ScriptSyncDecision.later;
      final app = await conflicted();
      await settle();
      await save(app, p, edited('more'));
      await settle();
      expect(asked, hasLength(1));

      final script = app.read(currentScriptProvider);
      app.read(currentProductionProvider.notifier).state = null;
      open(app, p, script);
      await settle();
      expect(asked, hasLength(2));
      expect(server.texts('p').first, 'THEIRS');
    });

    test('decide later asks again when it is opened from Home', () async {
      answer = (_) => ScriptSyncDecision.later;
      final app = await conflicted();
      await settle();
      expect(asked, hasLength(1));

      // Home leaves the production and its script in place.
      await app.read(scriptSaverProvider).reopened('p');
      await settle();
      expect(asked, hasLength(2));
      expect(server.texts('p').first, 'THEIRS');
    });

    test('is still found after a restart', () async {
      await conflicted();
      asked.clear();
      final app = launch();
      open(app, p, edited('mine'));
      await settle();
      expect(asked.first, isA<ScriptConflictIssue>());
      expect(server.texts('p').first, 'THEIRS');
    });
  });

  group('first sync after updating from a version without sync state', () {
    /// What build 168 left behind: rows on this device and nothing else.
    Future<ProviderContainer> updated() async {
      await repository().saveProduction(p);
      await db.transaction(() async {
        await repository().saveScriptLines('p', original.lines);
        await repository().saveScenes('p', original.scenes);
      });
      await db.customStatement('DELETE FROM script_sync_state');
      return launch();
    }

    test('an edit on top of what the cloud has is simply sent', () async {
      server.editElsewhere('p', original);
      final app = await updated();
      open(app, p, original);
      expect(
        await save(app, p, edited('or maybe')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(server.texts('p'), contains('or maybe'));
      expect(asked, isEmpty);
    });

    test('scenes the cloud never had are not a conflict', () async {
      server.editElsewhere('p', testScript(original.lines));
      final app = await updated();
      expect(
        await save(app, p, edited('or maybe')),
        ScriptPersistStatus.cloudSynced,
      );
      expect(server.scenes['p'], hasLength(1));
      expect(asked, isEmpty);
    });

    test('a cloud version edited elsewhere is not overwritten', () async {
      server.editElsewhere('p', testScript([a, b], []));
      final app = await updated();
      open(app, p, original);
      expect(
        await save(app, p, edited('or maybe')),
        ScriptPersistStatus.cloudFailed,
      );
      expect(server.texts('p'), hasLength(2));
      expect(asked.first, isA<ScriptConflictIssue>());
    });

    test('a push that never arrived is found on opening', () async {
      final app = await updated(); // the cloud has nothing
      open(app, p, original);
      await settle();
      expect(server.texts('p'), hasLength(3));
      expect(asked, isEmpty);
    });

    test('opening an identical script only records the version', () async {
      server.editElsewhere('p', original);
      final app = await updated();
      open(app, p, original);
      await settle();
      expect(server.calls, isNot(contains('replace')));
      expect(
        (await repository().getScriptSyncState('p'))!.revision,
        server.revisions['p'],
      );
      expect(await repository().getScriptPushes('me'), isEmpty);
    });
  });

  group('opening', () {
    test('takes a newer cloud version when nothing changed here', () async {
      await synced();
      server.editElsewhere('p', edited('from the web editor'));
      final app = launch();
      open(app, p, original);
      await settle();
      expect(await stored('p'), contains('from the web editor'));
      expect(
        app.read(currentScriptProvider)!.lines[1].text,
        'from the web editor',
      );
      expect(asked, isEmpty);
    });

    test('takes it when opened from Home once more, too', () async {
      final app = await synced();
      await settle();
      server.editElsewhere('p', edited('from the web editor'));
      await app.read(scriptSaverProvider).reopened('p');
      expect(await stored('p'), contains('from the web editor'));
      expect(
        app.read(currentScriptProvider)!.lines[1].text,
        'from the web editor',
      );
      expect(asked, isEmpty);
    });

    test('an edit made just before is not lost to it', () async {
      answer = (_) => ScriptSyncDecision.later;
      final app = await synced();
      await settle();
      server.editElsewhere('p', edited('from the web editor'));
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('mine'), const Duration(seconds: 1));
      await saver.reopened('p');
      await settle();
      expect(await stored('p'), contains('mine'));
      expect(asked.single, isA<ScriptConflictIssue>());
      expect(server.texts('p'), contains('from the web editor'));
    });

    test('keeps the local script when the cloud cannot be read', () async {
      await synced();
      server.editElsewhere('p', edited('from the web editor'));
      server.offline = const IncompleteReadException(
        what: 'script',
        got: 1000,
        expected: 1400,
      );
      final app = launch();
      open(app, p, original);
      await settle();
      expect(await stored('p'), contains('or not to be'));
      expect(app.read(currentScriptProvider), same(original));
    });

    test('a background download never replaces an unsent edit', () async {
      final app = await synced();
      server.offline = StateError('no network');
      await save(app, p, edited('mine'));
      server.offline = null;

      final cloud = await server.fetchScript('p');
      final downloaded = scriptFromCloud('Hamlet', cloud);
      await expectLater(
        app.read(scriptSaverProvider).storeWithoutPush('p', downloaded),
        throwsA(isA<ScriptCloudException>()),
      );
      expect(await stored('p'), contains('mine'));

      // Chosen by the user, and therefore already on screen: stored.
      app.read(currentScriptProvider.notifier).state = downloaded;
      expect(
        await app.read(scriptSaverProvider).storeWithoutPush('p', downloaded),
        isTrue,
      );
      expect(await stored('p'), contains('or not to be'));
      expect(await repository().getScriptPushes('me'), isEmpty);
    });

    test("one account never overwrites another's unsent edits", () async {
      final app = await synced();
      server.offline = StateError('no network');
      await save(app, p, edited('mine'));
      server.offline = null;

      server.userId = 'castmate';
      final theirs = launch(account: 'castmate');
      final cloud = await server.fetchScript('p');
      final downloaded = scriptFromCloud('Hamlet', cloud);
      theirs.read(currentScriptProvider.notifier).state = downloaded;
      expect(
        await theirs
            .read(scriptSaverProvider)
            .storeWithoutPush('p', downloaded),
        isFalse,
      );
      expect(await stored('p'), contains('mine'));
    });
  });

  group("a castmate's edits on the organizer's device", () {
    Future<void> castmateEdits(ParsedScript script) async {
      server.userId = 'castmate';
      expect(
        await save(launch(account: 'castmate'), p, script),
        ScriptPersistStatus.cloudSkipped,
      );
      server.userId = 'me';
    }

    test('are not sent without asking', () async {
      await synced();
      await castmateEdits(edited('theirs'));

      final mine = launch();
      open(mine, p, edited('theirs'));
      await settle();
      expect(server.texts('p'), contains('or not to be'));
      expect(
        (asked.single as ScriptConflictIssue).localLines[1].text,
        'theirs',
      );

      // Not decided, and the organizer goes on working after a restart.
      final later = launch();
      await save(
        later,
        p,
        testScript([a, b.copyWith(text: 'theirs'), c.copyWith(text: 'mine')]),
      );
      expect(server.texts('p'), contains('or not to be'));

      answer = (_) => ScriptSyncDecision.useCastVersion;
      open(later, p, later.read(currentScriptProvider));
      await settle();
      expect(await stored('p'), contains('or not to be'));
      expect(server.texts('p'), contains('or not to be'));
    });

    test('are asked about too when the organizer edits first', () async {
      await synced();
      await castmateEdits(edited('theirs'));
      expect(
        await save(
          launch(),
          p,
          testScript([a, b.copyWith(text: 'theirs'), c.copyWith(text: 'mine')]),
        ),
        ScriptPersistStatus.cloudFailed,
      );
      expect(server.texts('p'), contains('or not to be'));
    });

    test('raise no question when nothing changed', () async {
      await synced();
      await castmateEdits(original);
      open(launch(), p, original);
      await settle();
      expect(asked, isEmpty);
    });
  });

  test('a new version from the web keeps pages and scan quality', () async {
    ScriptLine scanned(ScriptLine line, int page) => line.copyWith(
      sourcePage: () => page,
      sourceLineOnPage: () => 7,
      ocrConfidence: () => 0.5,
    );
    final imported = testScript([
      scanned(a, 1),
      scanned(b, 2),
      scanned(c, 3),
    ], original.scenes);
    await repository().saveProduction(p);
    final app = launch();
    open(app, p, imported);
    await save(app, p, imported);
    server.editElsewhere('p', edited('or maybe'));

    open(app, _production('q'), null);
    open(app, p, imported);
    await settle();
    for (final lines in [
      app.read(currentScriptProvider)!.lines,
      await repository().getScriptLines('p'),
    ]) {
      expect(lines[1].text, 'or maybe');
      expect([for (final l in lines) l.sourcePage], [1, 2, 3]);
      expect([for (final l in lines) l.sourceLineOnPage], [7, 7, 7]);
      // The doubt was about the words that have been replaced.
      expect([for (final l in lines) l.ocrConfidence], [0.5, null, 0.5]);
    }
    server.calls.clear();
    final adopted = app.read(currentScriptProvider);
    open(app, _production('q'), null);
    open(app, p, adopted);
    await settle();
    expect(server.calls, ['head'], reason: 'nothing to send');

    // The same when it is fetched from the menu.
    server.editElsewhere('p', edited('or perhaps'));
    final cloud = scriptFromCloud('Hamlet', await server.fetchScript('p'));
    app.read(currentScriptProvider.notifier).state = cloud;
    await app.read(scriptSaverProvider).storeWithoutPush('p', cloud);
    final shown = app.read(currentScriptProvider)!.lines;
    expect(shown[1].text, 'or perhaps');
    expect([for (final l in shown) l.sourcePage], [1, 2, 3]);
  });

  group('the session ends while the script is open', () {
    Future<ProviderContainer> signedOutWithUnsentEdit() async {
      final app = await synced();
      server.offline = StateError('no network');
      await save(app, p, edited('mine'));
      server
        ..offline = null
        ..userId = null;
      app.read(activeAccountNamespaceProvider.notifier).state =
          guestAccountNamespace;
      return app;
    }

    test('later edits are stored and sent after signing in again', () async {
      final app = await signedOutWithUnsentEdit();
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('mine, later'), Duration.zero);
      await settle();
      expect(await stored('p'), contains('mine, later'));
      expect(await repository().getScriptPushes('me'), hasLength(1));

      server.userId = 'me';
      app.read(activeAccountNamespaceProvider.notifier).state = 'me';
      saver.signedIn();
      await settle();
      expect(server.texts('p'), contains('mine, later'));
    });

    test('so is the first edit after it ended', () async {
      final app = await synced();
      server.userId = null;
      app.read(activeAccountNamespaceProvider.notifier).state =
          guestAccountNamespace;
      app
          .read(scriptSaverProvider)
          .schedule(p, edited('after the end'), Duration.zero);
      await settle();
      expect(await stored('p'), contains('after the end'));
      expect(await repository().getScriptPushes('me'), hasLength(1));
    });

    test('an edit that cannot be stored yet is kept', () async {
      final app = await signedOutWithUnsentEdit();
      server.userId = 'castmate';
      app.read(activeAccountNamespaceProvider.notifier).state = 'castmate';
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('theirs'), Duration.zero);
      await settle();
      expect(await stored('p'), contains('mine'));

      await db.removeScriptPush('p'); // the owner's edits are in the cloud
      await saver.flush();
      expect(await stored('p'), contains('theirs'));
    });

    test('an edit refused until the sign-out never undoes the other '
        "account's changes", () async {
      final app = await signedOutWithUnsentEdit();
      server.userId = 'castmate';
      app.read(activeAccountNamespaceProvider.notifier).state = 'castmate';
      final saver = app.read(scriptSaverProvider)
        ..schedule(p, edited('theirs'), Duration.zero);
      await settle();
      await saver.prepareForSignOut();
      await db.removeScriptPush('p');
      await saver.flush();
      expect(await stored('p'), contains('mine'));
    });
  });

  test("a castmate's local edit never replaces them either", () async {
    final app = await synced();
    server.offline = StateError('no network');
    await save(app, p, edited('mine'));
    server.userId = 'castmate';
    await save(launch(account: 'castmate'), p, edited('theirs'));
    expect(await stored('p'), contains('mine'));
  });

  group('recorded lines', () {
    Future<ProviderContainer> removedRecordedLine() async {
      final app = await synced();
      server.recorded['p'] = {'b'};
      expect(
        await save(
          app,
          p,
          testScript([a, c.copyWith(text: 'new end')], [testScene('s1', 0, 1)]),
        ),
        ScriptPersistStatus.cloudFailed,
      );
      return app;
    }

    test('names the line and who recorded it', () async {
      await removedRecordedLine();
      final issue = asked.first as RecordedLinesIssue;
      expect(issue.lines.single.text, 'or not to be');
      expect(issue.lines.single.recordedBy, ['Ann']);
      expect(server.texts('p'), hasLength(3));
    });

    test('putting the line back sends the other edits', () async {
      answer = (_) => ScriptSyncDecision.restoreLines;
      final app = await removedRecordedLine();
      await settle();
      expect(server.texts('p'), ['To be', 'or not to be', 'new end']);
      expect(await stored('p'), ['To be', 'or not to be', 'new end']);
      expect(app.read(currentScriptProvider)!.scenes.single.endLineIndex, 2);
      expect(server.recorded['p'], {'b'});
    });

    test('removing the line removes its recordings, own take too', () async {
      final folder = Directory.systemTemp.createTempSync('script_saver_test');
      addTearDown(() => folder.deleteSync(recursive: true));
      final file = File('${folder.path}/take.m4a')..createSync();
      await repository().saveRecording(
        'p',
        Recording(
          id: 'take',
          scriptLineId: 'b',
          character: 'HAMLET',
          localPath: file.path,
          durationMs: 1,
          recordedAt: DateTime(2026),
        ),
      );
      answer = (_) => ScriptSyncDecision.removeLinesAndRecordings;
      await removedRecordedLine();
      await settle();
      expect(server.texts('p'), ['To be', 'new end']);
      expect(server.recorded['p'], isEmpty);
      expect(await repository().getRecordings('p'), isEmpty);
      expect(file.existsSync(), isFalse);
    });

    group('more than the server names at once', () {
      final many = [
        for (var i = 0; i < 120; i++) testLine('l$i', 'Line number $i'),
      ];

      Future<ProviderContainer> cutAnAct() async {
        await repository().saveProduction(p);
        final app = launch();
        open(app, p, testScript([a, ...many]));
        await save(app, p, testScript([a, ...many]));
        server.recorded['p'] = {for (final line in many) line.id};
        await save(app, p, testScript([a]));
        await settle();
        return app;
      }

      test('confirming every part removes them all', () async {
        answer = (_) => asked.length > 6
            ? ScriptSyncDecision.later
            : ScriptSyncDecision.removeLinesAndRecordings;
        await cutAnAct();
        expect(asked, hasLength(3));
        expect((asked.first as RecordedLinesIssue).mayBeMore, isTrue);
        expect((asked.last as RecordedLinesIssue).mayBeMore, isFalse);
        expect(server.texts('p'), ['To be']);
        expect(server.recorded['p'], isEmpty);
      });

      test('a confirmed line that came back is asked about again', () async {
        answer = (_) => asked.length == 1
            ? ScriptSyncDecision.removeLinesAndRecordings
            : ScriptSyncDecision.later;
        final app = await cutAnAct();
        expect(asked, hasLength(2));

        // Back in the script, now at the end, then removed once more.
        final moved = [...many.skip(50), ...many.take(50)];
        await save(app, p, testScript([a, ...moved]));
        await save(app, p, testScript([a]));
        asked.clear();
        answer = (_) => asked.length == 1
            ? ScriptSyncDecision.removeLinesAndRecordings
            : ScriptSyncDecision.later;
        open(app, _production('q'), null);
        open(app, p, testScript([a]));
        await settle();

        Set<String> named(ScriptSyncIssue issue) => {
          for (final line in (issue as RecordedLinesIssue).lines) line.lineId,
        };
        expect(asked, hasLength(2));
        expect(named(asked.first), isNot(contains('l0')));
        expect(
          named(asked.last),
          contains('l0'),
          reason: 'the first answer was about the earlier removal',
        );
        expect(server.recorded['p'], hasLength(120));
      });
    });

    test('an old server still names the lines, without removal', () async {
      final app = await synced();
      server
        ..migrated = false
        ..recorded['p'] = {'b'};
      await save(app, p, testScript([a, c]));
      final issue = asked.first as RecordedLinesIssue;
      expect(issue.lines.single.lineId, 'b');
      expect(issue.canRemove, isFalse);
    });

    test('importing again keeps line ids, so takes stay attached', () async {
      final app = await synced();
      server.recorded['p'] = {'a', 'b', 'c'};
      final again = testScript(
        [
          testLine('n1', 'To be,'),
          testLine('n2', 'A new line entirely'),
          testLine('n3', 'or not to be'),
          testLine('n4', 'THAT is the question'),
        ],
        [testScene('s2', 0, 3)],
      );
      expect(await save(app, p, again), ScriptPersistStatus.cloudSynced);
      expect(
        [for (final l in app.read(currentScriptProvider)!.lines) l.id],
        ['a', 'n2', 'b', 'c'],
      );
      expect(
        [for (final row in server.lines['p']!) row['id']],
        ['a', 'n2', 'b', 'c'],
      );
      expect(server.texts('p').first, 'To be,');
    });

    group('importing the wrong file first', () {
      List<ScriptLine> file(String prefix, List<String> texts) => [
        for (final (i, text) in texts.indexed) testLine('$prefix$i', text),
      ];
      final wrong = testScript(
        file('w', ['Now is the winter', 'made glorious']),
      );
      final right = testScript(
        file('n', [
          'To be',
          'or NOT to be',
          'that is the question',
          'A new end',
        ]),
        [testScene('s2', 0, 3)],
      );
      List<Object?> cloudIds() => [
        for (final row in server.lines['p']!) row['id'],
      ];
      List<String> shownIds(ProviderContainer app) => [
        for (final line in app.read(currentScriptProvider)!.lines) line.id,
      ];

      Future<ProviderContainer> importedWrong() async {
        final app = await synced();
        server.recorded['p'] = {'a', 'b', 'c'};
        answer = (_) => ScriptSyncDecision.later;
        expect(await save(app, p, wrong), ScriptPersistStatus.cloudFailed);
        await settle();
        expect(asked, hasLength(1));
        asked.clear();
        return app;
      }

      test('then the right one keeps all recordings', () async {
        final app = await importedWrong();
        app.read(currentScriptProvider.notifier).state = right;
        final result = await app.read(scriptSaverProvider).replace(p, right);
        expect(result.status, ScriptPersistStatus.cloudSynced);
        await settle();

        expect(asked, isEmpty);
        expect(cloudIds(), ['a', 'b', 'c', 'n3']);
        expect(shownIds(app), ['a', 'b', 'c', 'n3']);
        expect(
          [for (final line in await repository().getScriptLines('p')) line.id],
          ['a', 'b', 'c', 'n3'],
        );
        expect(server.texts('p')[1], 'or NOT to be');
        expect(server.scenes['p']!.single['end_line_index'], 3);
        expect(server.recorded['p'], {'a', 'b', 'c'});
        expect(await repository().getScriptPushes('me'), isEmpty);
      });

      test('both offline, sent after a restart', () async {
        var app = await synced();
        server
          ..recorded['p'] = {'a', 'b', 'c'}
          ..offline = StateError('no network');
        await save(app, p, wrong);
        await save(app, p, right);
        app = launch();
        server.offline = null;
        open(app, p, testScript(await repository().getScriptLines('p')));
        await settle();

        expect(asked, isEmpty);
        expect(cloudIds(), ['a', 'b', 'c', 'n3']);
        expect(shownIds(app), ['a', 'b', 'c', 'n3']);
      });

      test('asks only about the line that is really gone', () async {
        final app = await importedWrong();
        final shorter = testScript(right.lines.take(2).toList());
        await app.read(scriptSaverProvider).replace(p, shorter);
        await settle();
        final issue = asked.single as RecordedLinesIssue;
        expect(issue.lines.single.lineId, 'c');
        expect(shownIds(app), ['a', 'b']);
        expect(server.recorded['p'], {'a', 'b', 'c'});
      });

      test('a similar line elsewhere does not get the recording', () async {
        final app = await synced();
        const said = 'I have never in my life seen a ghost here';
        final before = testScript(
          file('l', ['To be', said, 'or not to be', 'that is the question']),
        );
        expect(await save(app, p, before), ScriptPersistStatus.cloudSynced);
        server.recorded['p'] = {'l1'};
        // The recorded line goes, and he says something like it at the end.
        final after = testScript([
          before.lines[0],
          before.lines[2],
          before.lines[3],
          testLine('new', 'I have never in my life seen a man here'),
        ]);
        answer = (_) => ScriptSyncDecision.later;
        await save(app, p, after);
        await settle();
        expect(shownIds(app).last, 'new');
        expect((asked.single as RecordedLinesIssue).lines.single.lineId, 'l1');
      });

      test('a take made for a new line in between keeps its line', () async {
        final app = await importedWrong();
        server.offline = StateError('no network');
        await save(app, p, right);
        await repository().saveRecording(
          'p',
          Recording(
            id: 'take',
            scriptLineId: 'n1',
            character: 'HAMLET',
            localPath: '/take.m4a',
            durationMs: 1,
            recordedAt: DateTime(2026),
          ),
        );
        server.offline = null;
        open(app, _production('q'), null);
        open(app, p, testScript(await repository().getScriptLines('p')));
        await settle();
        expect(shownIds(app), ['a', 'n1', 'c', 'n3']);
        expect((asked.single as RecordedLinesIssue).lines.single.lineId, 'b');
      });

      test('waits while a scene or a take is going on', () async {
        final app = await importedWrong();
        rehearsing = true;
        expect(await save(app, p, right), ScriptPersistStatus.cloudFailed);
        await settle();
        expect(shownIds(app), ['n0', 'n1', 'n2', 'n3']);
        expect(asked, isEmpty);
        rehearsing = false;
        await app.read(scriptSaverProvider).drain();
        expect(cloudIds(), ['a', 'b', 'c', 'n3']);
      });
    });
  });
}
