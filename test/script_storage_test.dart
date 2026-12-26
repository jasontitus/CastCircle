import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/repositories/script_backup.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/documents_directory.dart';
import 'support/fake_script_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late ProductionRepository repository;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repository = ProductionRepository(db, accountNamespace: 'me');
  });
  tearDown(() => db.close());

  Production production(String id, {String organizer = 'me'}) => Production(
    id: id,
    title: id,
    organizerId: organizer,
    createdAt: DateTime(2026),
    status: ProductionStatus.scriptImported,
  );

  final lines = [for (var i = 0; i < 5; i++) testLine('l$i', 'text $i')];
  final scenes = [testScene('s1', 0, 4)];

  Future<List<String>> ids(String id) async => [
    for (final line in await repository.getScriptLines(id)) line.id,
  ];

  group('saving a script', () {
    test('reorders, inserts and removes without touching other rows', () async {
      await repository.saveEditedScript('p', lines, scenes, account: 'me');
      final extra = testLine('new', 'new');
      final edited = [lines[3], lines[0], extra, lines[4]];
      await repository.saveEditedScript('p', edited, [
        testScene('s1', 0, 3),
      ], account: 'me');
      expect(await ids('p'), ['l3', 'l0', 'new', 'l4']);
      expect((await repository.getScenes('p')).single.endLineIndex, 3);
    });

    test('a failure leaves lines, scenes and queue as they were', () async {
      await repository.saveEditedScript('p', lines, scenes, account: 'me');
      final push = await repository.getScriptPush('p');
      // Scenes come after the lines.
      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON scenes '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      await expectLater(
        repository.saveEditedScript(
          'p',
          [lines[0]],
          [testScene('x', 0, 0)],
          account: 'me',
        ),
        throwsA(anything),
      );
      expect(await ids('p'), hasLength(5));
      expect((await repository.getScenes('p')).single.id, 's1');
      expect((await repository.getScriptPush('p'))!.version, push!.version);
    });

    test('duplicate ids are refused instead of dropping a line', () async {
      await expectLater(
        repository.saveScriptLines('p', [lines[0], lines[1], lines[0]]),
        throwsStateError,
      );
      expect(await ids('p'), isEmpty);
    });

    test('a confirmed push only clears the version it sent', () async {
      await repository.saveEditedScript('p', lines, scenes, account: 'me');
      final sent = (await repository.getScriptPush('p'))!;
      await repository.saveEditedScript(
        'p',
        lines.sublist(1),
        const [],
        account: 'me',
      );
      await repository.markScriptPushed(
        'p',
        version: sent.version,
        revision: 'r1',
        content: ScriptContent.of(lines, scenes),
      );
      expect(await repository.getScriptPush('p'), isNotNull);
      expect((await repository.getScriptSyncState('p'))!.revision, 'r1');
    });

    test('the first edit after an update remembers what was there', () async {
      await repository.saveScriptLines('p', lines);
      await repository.saveScenes('p', scenes);
      await db.customStatement('DELETE FROM script_sync_state');
      await repository.saveEditedScript(
        'p',
        [lines[0].copyWith(text: 'edited'), ...lines.sublist(1)],
        scenes,
        account: 'me',
      );
      final state = (await repository.getScriptSyncState('p'))!;
      expect(state.revision, isNull);
      expect(state.content!.sameLines(ScriptContent.of(lines, scenes)), isTrue);
    });
  });

  test('sharing keeps lines, cast and takes, and queues everything', () async {
    await repository.saveProduction(production('p', organizer: 'local'));
    await repository.saveScriptLines('p', lines);
    const invited = CastMemberModel(
      id: 'm1',
      productionId: 'p',
      characterName: 'HAMLET',
      displayName: 'Ann',
      role: CastRole.primary,
    );
    await repository.saveCastMember(invited);

    await repository.shareLocalProduction(production('p'), [invited]);

    expect((await repository.getProduction('p'))!.organizerId, 'me');
    expect(await ids('p'), hasLength(5));
    expect(
      (await repository.getProductionCloudCreates()).single.productionId,
      'p',
    );
    expect(await repository.getPendingCastInvitations(), hasLength(1));
    expect((await repository.getScriptPushes('me')).single.productionId, 'p');
  });

  group('rows an earlier version stored under the wrong production', () {
    setUp(() => repository.saveScriptLines('other', lines));

    test('are taken over by the version from the cloud', () async {
      expect(
        await repository.saveSyncedScript(
          'p',
          lines,
          scenes,
          account: 'me',
          revision: 'r1',
          content: ScriptContent.of(lines, scenes),
        ),
        isTrue,
      );
      expect(await ids('p'), hasLength(5));
      expect(await ids('other'), isEmpty);
    });

    test('are not taken by an edit on this device', () async {
      await expectLater(
        repository.saveEditedScript('p', lines, scenes, account: 'me'),
        throwsStateError,
      );
      expect(await ids('other'), hasLength(5));
    });
  });

  group('two people on one device', () {
    late ProductionRepository ann;
    late ProductionRepository ben;

    Recording take(String id) => Recording(
      id: id,
      scriptLineId: 'l1',
      character: 'HAMLET',
      localPath: '/nowhere/$id.m4a',
      durationMs: 1,
      recordedAt: DateTime(2026),
    );
    Future<String?> takeOf(ProductionRepository who) async =>
        (await who.getRecordings('p'))['l1']?.id;

    setUp(() async {
      ann = ProductionRepository(db, accountNamespace: 'ann');
      ben = ProductionRepository(db, accountNamespace: 'ben');
      await ann.saveProduction(production('p', organizer: 'ann'));
      await ann.saveScriptLines('p', lines);
      await ann.saveRecording('p', take('anns'));
      await ben.saveProduction(production('p', organizer: 'ann'));
    });

    test('each see and replace only their own take of a line', () async {
      expect(await takeOf(ben), isNull);
      await ben.saveRecording('p', take('bens'));
      await ben.saveRecording('p', take('bens second'));
      expect(await takeOf(ben), 'bens second');
      expect(await takeOf(ann), 'anns');
    });

    test('a session that ended keeps recording for its account', () async {
      final signedOut = ProductionRepository(db);
      expect(await takeOf(signedOut), isNull, reason: 'the production is his');
      await signedOut.saveRecording('p', take('bens'));
      expect(await takeOf(signedOut), 'bens');
      expect(await takeOf(ben), 'bens');
      expect(await takeOf(ann), 'anns');
    });

    test('leaving keeps what the other one has not sent', () async {
      await ben.saveRecording('p', take('bens'));
      await ann.addScriptPush('p', 'ann');
      await ben.deleteProduction('p', forEveryone: false);
      expect(await ben.getAllProductions(), isEmpty);
      expect(await takeOf(ben), isNull);
      expect(await takeOf(ann), 'anns');
      expect((await ann.getAllProductions()).single.id, 'p');
      expect(await ids('p'), hasLength(5));
      expect(await ann.getScriptPushes('ann'), hasLength(1));
    });

    test('leaving removes everything when nobody else needs it', () async {
      await ann.deleteRecording('anns');
      await ben.saveRecording('p', take('bens'));
      await ben.deleteProduction('p', forEveryone: false);
      expect(await ann.getAllProductions(), isEmpty);
      expect(await ids('p'), isEmpty);
      expect(await db.select(db.recordings).get(), isEmpty);
    });

    test('deleting it for everyone leaves nothing', () async {
      await ben.saveRecording('p', take('bens'));
      await ann.deleteProduction('p');
      expect(await ids('p'), isEmpty);
      expect(await db.select(db.recordings).get(), isEmpty);
    });
  });

  test('one person may hold several parts', () async {
    await repository.saveProduction(production('p'));
    for (final part in ['HAMLET', 'GHOST']) {
      await repository.saveCastMember(
        CastMemberModel(
          id: part,
          productionId: 'p',
          userId: 'ann',
          characterName: part,
          displayName: 'Ann',
          role: CastRole.primary,
        ),
      );
    }
    expect(
      (await repository.getCastMembers('p')).map((m) => m.characterName),
      unorderedEquals(['HAMLET', 'GHOST']),
    );
  });

  group('files', () {
    late Directory temp;
    late void Function(Directory) moveApp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('script_storage_test');
      moveApp = useDocumentsDirectory(
        Directory('${temp.path}/old')..createSync(),
      );
    });
    tearDown(() => temp.deleteSync(recursive: true));

    test('takes are found, and deleted, after the app folder moved', () async {
      final path = '${temp.path}/old/recordings/l1.m4a';
      File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync('take');
      await repository.saveProduction(production('p'));
      await repository.saveRecording(
        'p',
        Recording(
          id: 'r1',
          scriptLineId: 'l1',
          character: 'HAMLET',
          localPath: path,
          durationMs: 1,
          recordedAt: DateTime(2026),
        ),
      );
      final moved = Directory(
        '${temp.path}/old',
      ).renameSync('${temp.path}/new');
      moveApp(moved);

      final take = (await repository.getRecordings('p'))['l1']!;
      expect(take.localPath, '${temp.path}/new/recordings/l1.m4a');
      expect(File(take.localPath).readAsStringSync(), 'take');

      await repository.deleteProduction('p');
      expect(File(take.localPath).existsSync(), isFalse);
    });

    test(
      'the backup is a file and replaces the copy in the settings',
      () async {
        SharedPreferences.setMockInitialValues({
          'script_backup_p': jsonEncode([lines[0].toJson()]),
        });
        // Written by an earlier version: still readable.
        expect((await ScriptBackup.read('p')).single.id, 'l0');

        await ScriptBackup.write('p', lines);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('script_backup_p'), isFalse);
        expect(await ScriptBackup.read('p'), hasLength(5));

        await ScriptBackup.delete('p');
        expect(await ScriptBackup.read('p'), isEmpty);
      },
    );
  });
}
