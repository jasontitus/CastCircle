import 'dart:io';
import 'dart:typed_data';

import 'package:castcircle/data/database/app_database.dart';
import 'package:castcircle/data/models/production_models.dart' as models;
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('database_migration_test');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  AppDatabase open(File file) =>
      AppDatabase.forTesting(NativeDatabase(file, logStatements: false));

  Future<List<String>> indexColumns(AppDatabase db, String indexName) async {
    final rows = await db.customSelect('PRAGMA index_info("$indexName")').get();
    rows.sort((a, b) => a.read<int>('seqno').compareTo(b.read<int>('seqno')));
    return rows.map((row) => row.read<String>('name')).toList();
  }

  for (final previousVersion in [9, 10, 11]) {
    test(
      'v$previousVersion preserves assigned accounts, script data, and repeated opens',
      () async {
        final file = File('${tempDir.path}/assigned-$previousVersion.sqlite');
        var db = open(file);
        await db.customStatement(
          "INSERT INTO productions (id, title, organizer_id, account_namespace, created_at) "
          "VALUES ('alice', 'Alice script', 'alice', 'alice', 1700000000), "
          "('bob', 'Bob script', 'bob', 'bob', 1700000000), "
          "('joined', 'Joined script', 'other-owner', '__guest__', 1700000000)",
        );
        await db.customStatement(
          "INSERT INTO script_lines (id, production_id, line_number, order_index, line_text, line_type) "
          "VALUES ('line', 'alice', 1, 0, 'Keep this dialogue.', 'dialogue')",
        );
        await db.customStatement(
          "INSERT INTO cast_members (id, production_id, user_id, character_name, role) "
          "VALUES ('member', 'joined', 'alice', 'CALVIN', 'primary')",
        );
        await db.customStatement('PRAGMA user_version = $previousVersion');
        await db.close();
        for (var attempt = 0; attempt < 2; attempt++) {
          db = open(file);
          expect(await db.getAllProductions('__guest__'), isEmpty);
          await db.claimLegacyProductions('alice');
          expect(
            (await db.getAllProductions('alice')).map((p) => p.id),
            unorderedEquals(['alice', 'joined']),
          );
          expect((await db.getAllProductions('bob')).single.id, 'bob');
          expect(
            (await db.getScriptLines('alice')).single.lineText,
            'Keep this dialogue.',
          );
          await db.close();
        }
      },
    );
  }

  test('an interrupted first start can be repeated', () async {
    final file = File('${tempDir.path}/interrupted.sqlite');
    // A table name that is taken makes the end of the creation fail.
    var db = AppDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) => raw.execute(
          'CREATE VIEW IF NOT EXISTS recording_delete_outbox AS SELECT 1',
        ),
      ),
    );
    await expectLater(db.getAllProductions('__guest__'), throwsA(anything));
    await db.close();

    db = AppDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) =>
            raw.execute('DROP VIEW IF EXISTS recording_delete_outbox'),
      ),
    );
    expect(await db.getAllProductions('__guest__'), isEmpty);
    await db.close();
  });

  test('v12 keeps every row and gains the sync tables', () async {
    const added = [
      'script_push_outbox',
      'script_sync_state',
      'recording_delete_outbox',
    ];
    final file = File('${tempDir.path}/v12.sqlite');
    var db = open(file);
    await db.customStatement(
      'INSERT INTO productions (id, title, organizer_id, account_namespace) '
      "VALUES ('p', 'Hamlet', 'alice', 'alice'), "
      "('guest', 'Macbeth', 'local', '__guest__'), "
      "('legacy', 'Lear', 'carol', '__legacy__')",
    );
    await db.customStatement(
      'INSERT INTO script_lines '
      '(id, production_id, line_number, order_index, line_text, line_type) '
      "VALUES ('l1', 'p', 1, 0, 'To be', 'dialogue')",
    );
    await db.customStatement(
      'INSERT INTO recordings '
      '(id, production_id, script_line_id, character, local_path, duration_ms) '
      "VALUES ('r1', 'p', 'l1', 'HAMLET', '/old/r1.m4a', 900), "
      "('r2', 'guest', 'g1', 'MACBETH', '/old/r2.m4a', 900), "
      "('r3', 'legacy', 'k1', 'LEAR', '/old/r3.m4a', 900), "
      "('r4', 'deleted', 'd1', 'NOBODY', '/old/r4.m4a', 900)",
    );
    await db.customStatement(
      'INSERT INTO production_cloud_creates '
      '(production_id, status, attempt_count, updated_at) '
      "VALUES ('p', 'pending', 2, 1700000000)",
    );
    await db.customStatement(
      'INSERT INTO sync_queue_jobs (queue_key, payload, state, updated_at) '
      "VALUES ('p-l1', '{}', 'pending', 1700000000)",
    );
    for (final table in added) {
      await db.customStatement('DROP TABLE $table');
    }
    await db.customStatement('ALTER TABLE recordings DROP COLUMN owner');
    await db.customStatement('ALTER TABLE recordings DROP COLUMN superseded');
    await db.customStatement('PRAGMA user_version = 12');
    await db.close();

    for (var attempt = 0; attempt < 2; attempt++) {
      db = open(file);
      final repository = ProductionRepository(db, accountNamespace: 'alice');
      expect((await repository.getAllProductions()).single.title, 'Hamlet');
      expect((await repository.getScriptLines('p')).single.text, 'To be');
      expect((await repository.getRecordings('p')).keys, ['l1']);
      expect(await repository.getProductionCloudCreates(), hasLength(1));
      expect(
        await db.customSelect('SELECT * FROM sync_queue_jobs').get(),
        hasLength(1),
      );
      final owners = await db
          .customSelect('SELECT id, owner FROM recordings ORDER BY id')
          .get();
      expect(
        {
          for (final row in owners)
            row.read<String>('id'): row.readNullable<String>('owner'),
        },
        {'r1': 'alice', 'r2': null, 'r3': null, 'r4': null},
      );
      // Nothing is known about earlier pushes, and that is what it says.
      expect(await repository.getScriptSyncState('p'), isNull);
      expect(await repository.getScriptPushes('alice'), isEmpty);
      expect(await db.loadRecordingDeletes(), isEmpty);
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), 13);
      await db.close();
    }
  });

  test('bad namespace index does not advance version or erase rows', () async {
    final file = File('${tempDir.path}/namespace-index-failure.sqlite');
    var db = open(file);
    await db.customStatement(
      "INSERT INTO productions (id, title) VALUES ('keep', 'Keep me')",
    );
    await db.customStatement('DROP INDEX idx_productions_account_created');
    await db.customStatement(
      'CREATE INDEX idx_productions_account_created ON productions (title)',
    );
    await db.customStatement('PRAGMA user_version = 10');
    await db.close();
    db = open(file);
    await expectLater(db.getAllProductions('__guest__'), throwsStateError);
    await db.close();
    int? observedVersion;
    db = AppDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) {
          observedVersion = raw.userVersion;
          raw.execute('DROP INDEX idx_productions_account_created');
        },
      ),
    );
    addTearDown(db.close);
    expect((await db.getAllProductions('__guest__')).single.id, 'keep');
    expect(observedVersion, 10);
    expect(await indexColumns(db, 'idx_productions_account_created'), [
      'account_namespace',
      'created_at',
    ]);
  });

  test(
    'migration does not expose legacy account rows to a guest or another user',
    () async {
      final file = File('${tempDir.path}/legacy-accounts.sqlite');
      var db = open(file);
      for (final row in [
        ['guest', 'local'],
        ['alice', 'alice'],
        ['bob', 'bob'],
      ]) {
        await db.customStatement(
          'INSERT INTO productions (id, title, organizer_id, created_at) VALUES (?, ?, ?, ?)',
          [row[0], row[0], row[1], 1700000000],
        );
      }
      await db.customStatement('DROP INDEX idx_productions_account_created');
      await db.customStatement(
        'ALTER TABLE productions DROP COLUMN account_namespace',
      );
      await db.customStatement('PRAGMA user_version = 10');
      await db.close();
      db = open(file);
      addTearDown(db.close);
      expect((await db.getAllProductions('__guest__')).map((p) => p.id), [
        'guest',
      ]);
      await db.claimLegacyProductions('alice');
      expect(
        (await db.getAllProductions('alice')).map((p) => p.id),
        unorderedEquals(['guest', 'alice']),
      );
      expect(await db.getAllProductions('__guest__'), isEmpty);
      await db.claimLegacyProductions('bob');
      expect((await db.getAllProductions('bob')).map((p) => p.id), ['bob']);
    },
  );

  for (final previousVersion in [9, 10, 11]) {
    test(
      'repairs branch schema v$previousVersion without losing productions',
      () async {
        final file = File('${tempDir.path}/branch-$previousVersion.sqlite');
        var db = open(file);
        await db.customStatement(
          "INSERT INTO productions (id, title, organizer_id, created_at) "
          "VALUES ('existing', 'Existing script', 'local', 1700000000)",
        );
        await db.customStatement('DROP INDEX idx_productions_account_created');
        await db.customStatement(
          'ALTER TABLE productions DROP COLUMN account_namespace',
        );
        await db.customStatement('PRAGMA user_version = $previousVersion');
        await db.close();

        db = open(file);
        addTearDown(db.close);
        final guest = ProductionRepository(db);
        expect((await guest.getAllProductions()).single.id, 'existing');
        await guest.saveProduction(
          models.Production(
            id: 'guest-new',
            title: 'Guest production',
            organizerId: 'local',
            createdAt: DateTime.now(),
            status: models.ProductionStatus.draft,
          ),
        );
        final signedIn = ProductionRepository(db, accountNamespace: 'user-1');
        await signedIn.saveProductionPendingCloudCreate(
          models.Production(
            id: 'cloud-new',
            title: 'Cloud production',
            organizerId: 'user-1',
            createdAt: DateTime.now(),
            status: models.ProductionStatus.draft,
          ),
        );
        expect(
          (await guest.getAllProductions()).map((p) => p.id),
          unorderedEquals(['existing', 'guest-new']),
        );
        expect((await signedIn.getAllProductions()).single.id, 'cloud-new');
        expect(
          (await signedIn.getProductionCloudCreates()).single.productionId,
          'cloud-new',
        );
        expect(await indexColumns(db, 'idx_productions_account_created'), [
          'account_namespace',
          'created_at',
        ]);
        final version = await db
            .customSelect('PRAGMA user_version')
            .getSingle();
        expect(version.read<int>('user_version'), db.schemaVersion);
      },
    );
  }

  test('a new database gets its tables and its version together', () async {
    // Closed in between, the next start would create the tables again and
    // fail for good.
    final file = File('${tempDir.path}/new.sqlite');
    final versions = <int>[];
    final db = AppDatabase.forTesting(
      NativeDatabase(
        file,
        // Called before each commit: the file is as the last one left it.
        setup: (raw) => raw.commitFilter = () {
          final bytes = file.readAsBytesSync();
          if (bytes.length > 64) {
            versions.add(ByteData.sublistView(bytes).getUint32(60));
          }
          return true;
        },
      ),
    );
    await db.getAllProductions('__guest__');
    await db.customStatement('CREATE TABLE another_commit (id INTEGER)');
    expect(versions, isNotEmpty);
    expect(versions.toSet(), {db.schemaVersion});
    await db.close();
  });

  test(
    'already-applied migration targets advance only after verification',
    () async {
      final file = File('${tempDir.path}/partial.sqlite');
      var db = open(file);
      await db.getAllProductions('__guest__');
      await db.customStatement('PRAGMA user_version = 1');
      await db.close();

      db = open(file);
      await db.getAllProductions('__guest__');
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), db.schemaVersion);
      expect(await indexColumns(db, 'idx_script_lines_production_order'), [
        'production_id',
        'order_index',
      ]);
      final queueColumns = await db
          .customSelect('PRAGMA table_info("sync_queue_jobs")')
          .get();
      expect(
        queueColumns.map((row) => row.read<String>('name')),
        containsAll(['queue_key', 'payload', 'state', 'remote_url']),
      );
      await db.close();
    },
  );

  test('missing prior index is recreated with its exact structure', () async {
    final file = File('${tempDir.path}/missing-index.sqlite');
    var db = open(file);
    await db.getAllProductions('__guest__');
    await db.customStatement('DROP INDEX idx_recordings_production_line');
    await db.customStatement('PRAGMA user_version = 5');
    await db.close();

    db = open(file);
    await db.getAllProductions('__guest__');
    expect(await indexColumns(db, 'idx_recordings_production_line'), [
      'production_id',
      'script_line_id',
    ]);
    await db.close();
  });

  test('same index name with a wrong definition aborts the upgrade', () async {
    final file = File('${tempDir.path}/wrong-index.sqlite');
    var db = open(file);
    await db.getAllProductions('__guest__');
    await db.customStatement('DROP INDEX idx_recordings_production_line');
    await db.customStatement(
      'CREATE INDEX idx_recordings_production_line '
      'ON recordings (script_line_id)',
    );
    await db.customStatement('PRAGMA user_version = 5');
    await db.close();

    db = open(file);
    await expectLater(db.getAllProductions('__guest__'), throwsStateError);
    await db.close();
  });
}
