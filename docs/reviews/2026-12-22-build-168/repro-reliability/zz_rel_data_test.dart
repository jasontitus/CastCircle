// Data-integrity repros. Each test states the behaviour users need; every one
// fails at 41143d0.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/recording_sync_service.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Production prod(String id, {String org = 'u'}) => Production(
    id: id, title: id, organizerId: org, createdAt: DateTime(2026),
    status: ProductionStatus.scriptImported);

ScriptLine line(String id, {String text = 'x', int i = 0}) => ScriptLine(
    id: id, act: '', scene: '', lineNumber: i, orderIndex: i, character: 'A',
    text: text, lineType: LineType.dialogue);

ScriptScene scene(String id, int a, int b) => ScriptScene(
    id: id, act: '', sceneName: id, location: '', description: '',
    startLineIndex: a, endLineIndex: b, characters: const ['A']);

class SlowCloud implements RecordingCloud {
  final gate = Completer<void>();
  final saved = <String>[];
  @override
  bool get isReady => true;
  @override
  String? get currentUserId => 'me';
  @override
  Future<List<Map<String, dynamic>>> fetchRecordings(String p) async => [];
  @override
  Future<String> uploadRecording({required String productionId, required String characterName,
      required String lineId, required File audioFile}) async {
    final body = await audioFile.readAsString();
    await gate.future;
    return 'https://x/recordings/$body';
  }
  @override
  Future<void> saveRecordingMetadata({required String productionId, required String lineId,
      required String userId, required String audioUrl, required int durationMs,
      DateTime? recordedAt}) async => saved.add(audioUrl);
  @override
  Future<Uint8List> downloadRecordingByUrl(String u) async => Uint8List(0);
}

void main() {
  late AppDatabase db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  ProviderContainer container() {
    final c = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      connectivityChangesProvider.overrideWithValue(const Stream.empty()),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  Future<List<String>> inNamespace(String ns) async =>
      (await ProductionRepository(db, accountNamespace: ns).getAllProductions())
          .map((p) => p.id).toList()..sort();

  testWidgets('an edit survives leaving the editor within the 800 ms debounce', (t) async {
    final before = ParsedScript(title: 't', lines: [line('l1', text: 'before')],
        characters: const [], scenes: const [], rawText: '');
    late WidgetRef editor;
    Widget app(bool open) => ProviderScope(overrides: [
          databaseProvider.overrideWithValue(db),
          currentProductionProvider.overrideWith((_) => prod('p')),
          currentScriptProvider.overrideWith((_) => before),
        ], child: MaterialApp(home: open
            ? Consumer(builder: (_, ref, _) { editor = ref; return const SizedBox(); })
            : const SizedBox()));
    await t.pumpWidget(app(true));
    await t.runAsync(() => persistScriptLocally(editor, 'p', before));
    editor.read(currentScriptProvider.notifier).state = ParsedScript(title: 't',
        lines: [line('l1', text: 'AFTER')], characters: const [], scenes: const [], rawText: '');
    scheduleScriptSave(editor);           // what every editor does on an edit
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpWidget(app(false));       // user taps Back
    await t.pump(const Duration(seconds: 2));
    final saved = await t.runAsync(() => ProductionRepository(db).getScriptLines('p'));
    expect(saved!.single.text, 'AFTER');
  });

  test('signing in mid-session keeps guest productions visible', () async {
    final c = container();
    final n = c.read(productionsProvider.notifier);
    await n.add(prod('guest-play', org: 'local'));
    c.read(activeAccountNamespaceProvider.notifier).state = 'userA';
    await db.claimLegacyProductions('userA');   // what the sign-in handler does
    await c.read(productionsProvider.notifier).add(prod('second-play'));
    final home = c.read(productionsProvider).map((p) => p.id).toList()..sort();
    print('home: $home  userA rows: ${await inNamespace('userA')}');
    expect(home, ['guest-play', 'second-play']);
  });

  test('B signing in after A (same launch) gets their own namespace', () async {
    final c = container();
    c.read(activeAccountNamespaceProvider.notifier).state = 'userA';
    await c.read(productionsProvider.notifier).add(prod('A-private-play'));
    // teardownAccountState + sign-in as B
    c.read(productionsProvider.notifier).clear();
    c.read(activeAccountNamespaceProvider.notifier).state = guestAccountNamespace;
    c.read(activeAccountNamespaceProvider.notifier).state = 'userB';
    await c.read(productionsProvider.notifier).addAll([prod('B-play')]); // cloud restore
    final home = c.read(productionsProvider).map((p) => p.id).toList()..sort();
    print('B home: $home  A rows: ${await inNamespace('userA')}  B rows: ${await inNamespace('userB')}');
    expect(home, ['B-play']);
    expect(await inNamespace('userB'), ['B-play']);
  });

  test('re-recording during a background upload does not mark the new take uploaded', () async {
    final dir = Directory.systemTemp.createTempSync('rel');
    File f(String n) => File('${dir.path}/$n')..writeAsStringSync(n);
    final repo = ProductionRepository(db);
    await repo.saveProduction(prod('p'));
    final notifier = RecordingsNotifier(repo);
    await notifier.loadForProduction('p');
    Recording rec(String id, int day) => Recording(id: id, scriptLineId: 'l1', character: 'A',
        localPath: f(id).path, durationMs: 1, recordedAt: DateTime(2026, 1, day));
    await notifier.add(rec('take1', 1));
    final cloud = SlowCloud();
    final sync = RecordingSyncService.forTesting(cloud, cacheDirectory: dir.path)
      ..onLocalUploaded = (l, url) => notifier.markUploaded('p', l, url); // as wired in the app
    final run = sync.syncForProduction(productionId: 'p',
        localRecordings: notifier.state, myUserId: 'me');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await notifier.add(rec('take2', 2)); // actor re-records
    cloud.gate.complete();
    await run;
    final row = notifier.state['l1']!;
    print('local: ${row.id} remoteUrl=${row.remoteUrl}; cloud: ${cloud.saved}');
    expect(row.remoteUrl, isNull);
  });

  test('a take recorded before an app update still uploads after it', () async {
    final dir = Directory.systemTemp.createTempSync('rel');
    // Same file, new container UUID: only the absolute prefix changed.
    File('${dir.path}/recordings/l1.m4a')..createSync(recursive: true)..writeAsStringSync('take');
    final cloud = SlowCloud()..gate.complete();
    final sync = RecordingSyncService.forTesting(cloud, cacheDirectory: dir.path);
    await sync.syncForProduction(productionId: 'p', myUserId: 'me', localRecordings: {
      'l1': Recording(id: 'r', scriptLineId: 'l1', character: 'A', durationMs: 1,
          recordedAt: DateTime(2026), localPath: '/var/mobile/OLD-UUID/Documents/recordings/l1.m4a'),
    });
    expect(cloud.saved, hasLength(1));
  });

  test('splitting the last line of a scene keeps both halves in the scene', () {
    final old = [for (final i in ['a', 'b', 'c', 'd']) line(i)];
    final split = [old[0], old[1], line('b2'), old[2], old[3]];
    final r = ParsedScript.remapScenes([scene('S1', 0, 1), scene('S2', 2, 3)], old, split);
    print(r.map((s) => '${s.id} ${s.startLineIndex}-${s.endLineIndex}').toList());
    expect(r.first.endLineIndex, 2);
  });

  test('dragging a line into another scene does not stretch its old scene', () {
    final old = [for (final i in ['a', 'b', 'c', 'd']) line(i)];
    final moved = [old[0], old[2], old[3], old[1]]; // b dragged to the end
    final r = ParsedScript.remapScenes([scene('S1', 0, 1), scene('S2', 2, 3)], old, moved);
    print(r.map((s) => '${s.id} ${s.startLineIndex}-${s.endLineIndex}').toList());
    expect(r.first.endLineIndex, 0);
  });
}
