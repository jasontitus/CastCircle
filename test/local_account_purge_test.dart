import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/local_account_purge.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Production _production(String id) => Production(
  id: id,
  title: id,
  organizerId: 'org',
  createdAt: DateTime(2026, 1, 1),
  status: ProductionStatus.draft,
);

Recording _recording(String id, String path, {String line = 'line-1'}) =>
    Recording(
      id: id,
      scriptLineId: line,
      character: 'HAMLET',
      localPath: path,
      durationMs: 10,
      recordedAt: DateTime(2026, 1, 1),
    );

/// Never ready: jobs stay queued, as they do offline.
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

void main() {
  late AppDatabase db;
  late Directory documents;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    documents = await Directory.systemTemp.createTemp('castcircle_purge');
  });

  tearDown(() async {
    await db.close();
    if (await documents.exists()) await documents.delete(recursive: true);
  });

  Future<File> file(String relative) async {
    final f = File('${documents.path}/$relative');
    await f.create(recursive: true);
    await f.writeAsBytes(const [1, 2, 3]);
    return f;
  }

  test("removes everything the deleted account kept on this device — and "
      'nothing of anyone else\'s', () async {
    final deleted = ProductionRepository(db, accountNamespace: 'user-a');
    final other = ProductionRepository(db, accountNamespace: 'user-b');
    final guest = ProductionRepository(db);
    final mine = await file('takes/mine.m4a');
    final theirs = await file('takes/theirs.m4a');
    final myPdf = await file('scripts/a1.pdf');
    final theirPdf = await file('scripts/b1.pdf');
    final myVoice = await file('voice_cache/a1/HAMLET/ref.wav');
    final theirVoice = await file('voice_cache/b1/HAMLET/ref.wav');

    await deleted.saveProduction(_production('a1'));
    await deleted.saveProduction(_production('a2'));
    await deleted.saveRecording('a1', _recording('rec-a', mine.path));
    await other.saveProduction(_production('b1'));
    await other.saveRecording('b1', _recording('rec-b', theirs.path));
    await guest.saveProduction(_production('g1'));

    SharedPreferences.setMockInitialValues({
      for (final prefix in productionPreferenceKeyPrefixes) ...{
        '${prefix}a1': 'x',
        '${prefix}a2': 'x',
        '${prefix}b1': 'x',
      },
      'rehearsal_history:user-a': '[]',
      'rehearsal_history:user-b': '[]',
    });
    final preferences = await SharedPreferences.getInstance();

    final queue = SyncQueue.forTesting(_OfflineUploader());
    queue.enqueue(
      productionId: 'a1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: mine.path,
      durationMs: 10,
    );
    queue.enqueue(
      productionId: 'b1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: theirs.path,
      durationMs: 10,
    );

    final complete = await purgeLocalAccountData(
      repository: deleted,
      preferences: preferences,
      documents: documents,
      syncQueue: queue,
    );

    expect(complete, isTrue);
    expect(await deleted.getAllProductions(), isEmpty);
    expect(await deleted.getRecordings('a1'), isEmpty);
    expect(await mine.exists(), isFalse);
    expect(await myPdf.exists(), isFalse);
    expect(await myVoice.parent.parent.exists(), isFalse);
    expect(
      preferences.getKeys().where((k) => k.endsWith('a1') || k.endsWith('a2')),
      isEmpty,
      reason: 'script_backup_<id> is a full copy of the script',
    );
    expect(preferences.containsKey('rehearsal_history:user-a'), isFalse);
    expect([for (final job in queue.pending) job.productionId], ['b1']);

    expect((await other.getAllProductions()).single.id, 'b1');
    expect(await other.getRecordings('b1'), hasLength(1));
    expect(await theirs.exists(), isTrue);
    expect(await theirPdf.exists(), isTrue);
    expect(await theirVoice.exists(), isTrue);
    expect(
      preferences.getKeys().where((k) => k.endsWith('b1')),
      hasLength(productionPreferenceKeyPrefixes.length),
    );
    expect(preferences.containsKey('rehearsal_history:user-b'), isTrue);
    expect((await guest.getAllProductions()).single.id, 'g1');
  });

  test('another account on this device keeps its part of a shared production, '
      'and the deleted one leaves nothing in it', () async {
    final deleted = ProductionRepository(db, accountNamespace: 'user-a');
    final other = ProductionRepository(db, accountNamespace: 'user-b');
    final mine = await file('takes/mine.m4a');
    final theirs = await file('takes/theirs.m4a');
    final mineElsewhere = await file('takes/mine-elsewhere.m4a');
    final pdf = await file('scripts/shared.pdf');

    // Both joined "shared"; user-a opened it last. "b1" is listed under
    // user-b, with a take of user-a still in it.
    await other.saveProduction(_production('shared'));
    await other.saveRecording(
      'shared',
      _recording('rec-b', theirs.path, line: 'line-2'),
    );
    await deleted.saveProduction(_production('shared'));
    await deleted.saveRecording('shared', _recording('rec-a', mine.path));
    await other.saveProduction(_production('b1'));
    await deleted.saveRecording('b1', _recording('rec-a2', mineElsewhere.path));
    SharedPreferences.setMockInitialValues({'voice_preset_shared': 'x'});
    final preferences = await SharedPreferences.getInstance();

    final complete = await purgeLocalAccountData(
      repository: deleted,
      preferences: preferences,
      documents: documents,
    );

    expect(complete, isTrue);
    expect(await deleted.getAllProductions(), isEmpty);
    expect([
      for (final p in await other.getAllProductions()) p.id,
    ], unorderedEquals(['shared', 'b1']));
    expect(await theirs.exists(), isTrue);
    expect(await pdf.exists(), isTrue);
    expect(preferences.containsKey('voice_preset_shared'), isTrue);
    expect(await mine.exists(), isFalse);
    expect(await mineElsewhere.exists(), isFalse);
    final owners = await db
        .customSelect('SELECT DISTINCT owner FROM recordings')
        .get();
    expect([for (final row in owners) row.read<String>('owner')], ['user-b']);
  });

  test('leaves guest productions alone', () async {
    final guest = ProductionRepository(db);
    await guest.saveProduction(_production('g1'));
    SharedPreferences.setMockInitialValues({'script_backup_g1': 'x'});
    final preferences = await SharedPreferences.getInstance();

    final complete = await purgeLocalAccountData(
      repository: guest,
      preferences: preferences,
      documents: documents,
    );

    expect(complete, isTrue);
    expect((await guest.getAllProductions()).single.id, 'g1');
    expect(preferences.containsKey('script_backup_g1'), isTrue);
  });

  test(
    'a recording file that would not delete is reported, not hidden',
    () async {
      final take = await file('takes/stubborn.m4a');
      final repository = ProductionRepository(
        db,
        accountNamespace: 'user-a',
        deleteRecordingFile: (path) async =>
            throw FileSystemException('injected unlink failure', path),
      );
      await repository.saveProduction(_production('a1'));
      await repository.saveRecording('a1', _recording('rec-a', take.path));
      SharedPreferences.setMockInitialValues({});

      final complete = await purgeLocalAccountData(
        repository: repository,
        preferences: await SharedPreferences.getInstance(),
        documents: documents,
      );

      expect(await take.exists(), isTrue);
      expect(complete, isFalse);
      // The rows are gone all the same.
      expect(await repository.getAllProductions(), isEmpty);
    },
  );

  test('an unsafe production id never reaches the file system', () async {
    final outside = await file('keep.pdf');
    SharedPreferences.setMockInitialValues({});

    // <documents>/x/scripts/../../keep.pdf is <documents>/keep.pdf.
    final complete = await removeProductionLocalExtras(
      '../../keep',
      preferences: await SharedPreferences.getInstance(),
      documents: Directory('${documents.path}/x'),
    );

    expect(complete, isTrue);
    expect(await outside.exists(), isTrue);
  });

  test('reports an incomplete purge instead of throwing', () async {
    final repository = ProductionRepository(db, accountNamespace: 'user-a');
    await repository.saveProduction(_production('a1'));
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await db.close();

    final complete = await purgeLocalAccountData(
      repository: repository,
      preferences: preferences,
    );

    expect(complete, isFalse);
    // Reopen so tearDown's close has something to close.
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
}
