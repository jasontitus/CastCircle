import 'dart:io';

import 'package:castcircle/app.dart' show authGatePassedProvider;
import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/account_deletion_service.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/features/auth/auth_screen.dart';
import 'package:castcircle/features/settings/account_deletion_flow.dart';
import 'package:castcircle/main.dart'
    show databaseProvider, sharedPreferencesProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Production _production(String id) => Production(
  id: id,
  title: id,
  organizerId: 'org',
  createdAt: DateTime(2026, 1, 1),
  status: ProductionStatus.draft,
);

class _OfflineUploader implements RecordingUploader {
  @override
  bool get isReady => false;
  @override
  Future<String> upload(SyncJob job) async => throw StateError('offline');
  @override
  Future<void> saveMetadata(SyncJob job, String remoteUrl) async {}
  @override
  Future<void> discardUpload(SyncJob job, String remoteUrl) async {}
}

/// The server as the launch-time check sees it.
class _Server implements AccountDeletionBackend {
  _Server({this.sessionUser, this.exists = true});

  String? sessionUser;
  bool? exists;
  final calls = <String>[];

  @override
  String? get userId => sessionUser;
  @override
  Future<bool?> accountExists() async {
    calls.add('probe');
    return exists;
  }

  @override
  Future<List<String>> confirmRemoved() async {
    calls.add('confirm');
    return const [];
  }

  @override
  Future<List<String>> deleteAccount() async {
    calls.add('delete');
    return const [];
  }

  @override
  Future<void> removeObjects(List<String> names) async => calls.add('remove');
  @override
  Future<List<OwnedProduction>> ownedProductions() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory documents;
  late SharedPreferences preferences;
  late ProviderContainer container;

  Future<void> start(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    preferences = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        databaseProvider.overrideWithValue(db),
        authStateProvider.overrideWith((ref) => true),
        authGatePassedProvider.overrideWith((ref) => true),
      ],
    );
  }

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    documents = await Directory.systemTemp.createTemp('castcircle_flow');
    // RecordingSyncService and the debug log resolve their directories
    // through path_provider.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => documents.path,
        );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    if (await documents.exists()) await documents.delete(recursive: true);
  });

  group('finalizeDeletedAccount', () {
    test("clears the deleted account's data and closes the gate, whatever "
        'namespace is active by then', () async {
      await start({
        'auth_skipped': true,
        accountDeletionMarkerKey: 'user-a',
        'script_backup_a1': '{"lines":[]}',
        'rehearsal_history:user-a': '[]',
      });
      await ProductionRepository(
        db,
        accountNamespace: 'user-a',
      ).saveProduction(_production('a1'));
      await ProductionRepository(db).saveProduction(_production('g1'));
      await ProductionRepository(
        db,
        accountNamespace: 'user-b',
      ).saveProduction(_production('b1'));
      // The session has already ended, as it has when the server drops it:
      // the active namespace is the guest one, not the deleted account's.
      container.read(activeAccountNamespaceProvider.notifier).state =
          guestAccountNamespace;

      final clean = await finalizeDeletedAccount(
        container,
        userId: 'user-a',
        syncQueue: SyncQueue.forTesting(_OfflineUploader()),
        documentsDirectory: () async => documents,
      );

      expect(clean, isTrue);
      expect(
        await ProductionRepository(
          db,
          accountNamespace: 'user-a',
        ).getAllProductions(),
        isEmpty,
      );
      expect(
        (await ProductionRepository(db).getAllProductions()).single.id,
        'g1',
      );
      expect(
        (await ProductionRepository(
          db,
          accountNamespace: 'user-b',
        ).getAllProductions()).single.id,
        'b1',
      );
      expect(preferences.containsKey('script_backup_a1'), isFalse);
      expect(preferences.containsKey('rehearsal_history:user-a'), isFalse);
      expect(preferences.containsKey('auth_skipped'), isFalse);
      expect(preferences.containsKey(accountDeletionMarkerKey), isFalse);
      expect(container.read(authStateProvider), isFalse);
      expect(container.read(authGatePassedProvider), isFalse);
      expect(
        container.read(activeAccountNamespaceProvider),
        guestAccountNamespace,
      );
    });

    test('what is created afterwards belongs to the guest, not to the '
        'deleted account', () async {
      await start({});
      container.read(activeAccountNamespaceProvider.notifier).state = 'user-a';
      // Built while signed in, so bound to the account's repository.
      container.read(productionsProvider);

      await finalizeDeletedAccount(
        container,
        userId: 'user-a',
        syncQueue: SyncQueue.forTesting(_OfflineUploader()),
        documentsDirectory: () async => documents,
      );
      await container
          .read(productionsProvider.notifier)
          .add(_production('after-delete'));

      expect(
        (await ProductionRepository(db).getAllProductions()).single.id,
        'after-delete',
      );
      expect(
        await ProductionRepository(
          db,
          accountNamespace: 'user-a',
        ).getAllProductions(),
        isEmpty,
      );
    });
  });

  test('a write in flight when the account changes finishes in the account '
      'it started under, and does not put that list on screen', () async {
    await start({});
    final namespace = container.read(activeAccountNamespaceProvider.notifier);
    namespace.state = 'user-a';
    final notifier = container.read(productionsProvider.notifier);

    // A cloud restore for user-a is saving rows when they sign out.
    final restoring = notifier.addAll([
      _production('cloud-1'),
      _production('cloud-2'),
      _production('cloud-3'),
    ]);
    namespace.state = guestAccountNamespace;
    await restoring;

    expect(await ProductionRepository(db).getAllProductions(), isEmpty);
    expect(
      (await ProductionRepository(
        db,
        accountNamespace: 'user-a',
      ).getAllProductions()).map((p) => p.id).toSet(),
      {'cloud-1', 'cloud-2', 'cloud-3'},
    );
    expect(container.read(productionsProvider), isEmpty);
  });

  group('resumeInterruptedAccountDeletion', () {
    final finalized = <String>[];
    Future<bool> finalize(
      ProviderContainer container, {
      required String userId,
    }) async {
      finalized.add(userId);
      return true;
    }

    setUp(finalized.clear);

    Future<InterruptedDeletion> resume(_Server server) =>
        resumeInterruptedAccountDeletion(
          container,
          service: AccountDeletionService.forTesting(server),
          finalize: finalize,
        );

    test('does nothing when no deletion was pending', () async {
      await start({});
      final server = _Server(sessionUser: 'user-a');

      expect(await resume(server), InterruptedDeletion.none);
      expect(server.calls, isEmpty);
      expect(finalized, isEmpty);
    });

    test('the account is gone: finishes the cleanup that never ran', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      final server = _Server(sessionUser: 'user-a', exists: false);

      expect(await resume(server), InterruptedDeletion.finalized);
      expect(finalized, ['user-a']);
      expect(server.calls, ['probe', 'confirm']);
    });

    test('the account still exists: stands down and deletes nothing', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      final server = _Server(sessionUser: 'user-a');

      expect(await resume(server), InterruptedDeletion.notDeleted);
      expect(finalized, isEmpty);
      expect(preferences.containsKey(accountDeletionMarkerKey), isFalse);
    });

    test('never sends the delete request on its own', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      for (final exists in [true, false, null]) {
        final server = _Server(sessionUser: 'user-a', exists: exists);
        await preferences.setString(accountDeletionMarkerKey, 'user-a');
        await resume(server);
        expect(server.calls, isNot(contains('delete')), reason: '$exists');
      }
    });

    test('offline: left pending for the next launch', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      final server = _Server(sessionUser: 'user-a', exists: null);

      expect(await resume(server), InterruptedDeletion.unknown);
      expect(finalized, isEmpty);
      expect(preferences.getString(accountDeletionMarkerKey), 'user-a');
    });

    test('no session to ask with: nothing is cleared on a guess', () async {
      // What a deleted account looks like once its token has expired, and
      // also what a live account looks like after its session was revoked,
      // rate-limited away, or not restored yet. The device may hold the
      // only copy of work that was never uploaded.
      await start({accountDeletionMarkerKey: 'user-a'});
      final server = _Server(sessionUser: null);

      expect(await resume(server), InterruptedDeletion.unknown);
      expect(finalized, isEmpty);
      expect(server.calls, isEmpty);
      expect(preferences.getString(accountDeletionMarkerKey), 'user-a');
    });

    test('someone else is signed in now: nothing of anyone is cleared, and '
        'they are not told an account was deleted', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      final server = _Server(sessionUser: 'user-b');

      expect(await resume(server), InterruptedDeletion.notDeleted);
      expect(finalized, isEmpty);
      expect(server.calls, isEmpty);
      expect(preferences.containsKey(accountDeletionMarkerKey), isFalse);
    });

    test('with the real cleanup wired in and no session, local work that was '
        'never uploaded survives', () async {
      await start({accountDeletionMarkerKey: 'user-a'});
      await ProductionRepository(
        db,
        accountNamespace: 'user-a',
      ).saveProduction(_production('never-uploaded'));

      final outcome = await resumeInterruptedAccountDeletion(
        container,
        service: AccountDeletionService.forTesting(_Server(sessionUser: null)),
      );

      expect(outcome, InterruptedDeletion.unknown);
      expect(
        (await ProductionRepository(
          db,
          accountNamespace: 'user-a',
        ).getAllProductions()).single.id,
        'never-uploaded',
      );
    });
  });
}
