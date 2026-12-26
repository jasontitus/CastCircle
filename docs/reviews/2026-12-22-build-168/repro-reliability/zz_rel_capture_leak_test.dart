// The iOS/macOS capture pipeline is only finished by `stopRecording`
// (AppleSttPlugin.swift: `stop` -> stopCurrentSession never touches it, and
// `startRecording` refuses while one is open). The rehearsal screen's
// jump-back / pause / restart / close paths call `stop` only.
//
// Singletons cache futures from the previous test's fake clock, so run the two
// tests in separate processes (--plain-name 'closing' / 'jump back').
//
// Runs the REAL RehearsalScreen + SttService + SttChannel. Only the native
// plugin is replaced, by _FakeAppleStt, which ports the open/refuse/finish
// rules of AppleSttPlugin.swift:778-878 and :1198-1219. The "audio" written
// to each file is the text the actor spoke while that file was open.
import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/main.dart' show databaseProvider, sharedPreferencesProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _FakeAppleStt {
  static const channel = MethodChannel('com.lineguide/apple_stt');
  final log = <String>[];
  int? session;
  String? openPath; // recordingPath / pipeline.file
  final heard = StringBuffer();

  Future<Object?> handle(MethodCall call) async {
    switch (call.method) {
      case 'initialize':
        return true;
      case 'listen':
        session = call.arguments['sessionId'] as int;
        return true;
      case 'stop': // stopCurrentSession(): the pipeline is left open
        session = null;
        return null;
      case 'startRecording':
        if (session == null) return false;
        final name = (call.arguments['path'] as String).split('/').last;
        if (openPath != null) {
          log.add('start $name REFUSED (still open: ${openPath!.split('/').last})');
          throw PlatformException(code: 'ALREADY_RECORDING');
        }
        openPath = call.arguments['path'] as String;
        heard.clear();
        log.add('start $name ok');
        return true;
      case 'stopRecording':
        final path = openPath;
        if (path == null) return null;
        openPath = null;
        File(path).writeAsStringSync(heard.toString().padRight(200));
        log.add('stop -> ${path.split('/').last} contains "${heard.toString().trim()}"');
        return {'path': path, 'durationMs': 3000};
    }
    return null;
  }

  Future<void> say(WidgetTester t, String text) async {
    heard.write('$text ');
    await send('onResult', {'sessionId': session, 'text': text, 'isFinal': false});
    await t.pump();
  }

  static Future<void> send(String m, Object? a) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(channel.name,
              channel.codec.encodeMethodCall(MethodCall(m, a)), (_) {});
}

ScriptLine _l(int i, String text) => ScriptLine(
      id: 'line$i-0000-0000', act: '', scene: '', lineNumber: i, orderIndex: i,
      character: 'ELIZABETH', text: text, lineType: LineType.dialogue);

void main() {
  late Directory root;
  late _FakeAppleStt native;
  late AppDatabase db;
  late SharedPreferences prefs;
  final lines = [
    _l(0, 'first line of mine tonight'),
    _l(1, 'second speech entirely different words'),
  ];
  final script = ParsedScript(title: 'T', lines: lines, rawText: '',
      characters: const [ScriptCharacter(name: 'ELIZABETH', colorIndex: 0, lineCount: 2)],
      scenes: const [ScriptScene(id: 's', act: 'I', sceneName: 'I.1', location: '',
          description: '', startLineIndex: 0, endLineIndex: 1, characters: ['ELIZABETH'])]);

  setUp(() async {
    root = Directory.systemTemp.createTempSync('rel');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    native = _FakeAppleStt();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(_FakeAppleStt.channel, native.handle);
    m.setMockMethodCallHandler(const MethodChannel('flutter_tts'),
        (c) async => c.method == 'getVoices' ? <dynamic>[] : 1);
    m.setMockMessageHandler(
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]));
    for (final c in ['com.ryanheise.audio_session', 'com.ryanheise.just_audio.methods', 'com.lineguide/media_controls']) {
      m.setMockMethodCallHandler(MethodChannel(c), (_) async => <String, dynamic>{});
    }
  });
  tearDown(() async { await db.close(); });

  Widget app(Key key) => ProviderScope(key: key, overrides: [
        databaseProvider.overrideWithValue(db),
        sharedPreferencesProvider.overrideWithValue(prefs),
        currentScriptProvider.overrideWith((_) => script),
        selectedSceneProvider.overrideWith((_) => script.scenes.single),
        rehearsalCharacterProvider.overrideWith((_) => 'ELIZABETH'),
        currentProductionProvider.overrideWith((_) => Production(
            id: 'p', title: 'T', organizerId: 'o', createdAt: DateTime(2026),
            status: ProductionStatus.scriptImported)),
      ], child: const MaterialApp(home: RehearsalScreen()));

  // just_audio's dispose throws against a mocked channel; not what's under test.
  Future<void> close(WidgetTester t) async {
    await runZonedGuarded(() => t.pumpWidget(const SizedBox()), (_, _) {});
  }

  Future<void> settle(WidgetTester t, [int n = 30]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('closing a rehearsal on your own line disables capture for every later one', (t) async {
    t.view.physicalSize = const Size(3000, 3600); t.view.devicePixelRatio = 3; addTearDown(t.view.reset);
    await t.pumpWidget(app(const ValueKey(1)));
    await settle(t);
    await close(t); // close the screen mid-line
    await settle(t, 5);
    await t.pumpWidget(app(const ValueKey(2)));
    await settle(t);
    final toast = find.textContaining("Couldn't record your line").evaluate().isNotEmpty;
    debugPrint('A: ${native.log.join('\n   ')}\n   toast shown: $toast');
    await close(t);
    await settle(t, 200);
    expect(native.log.where((l) => l.contains('REFUSED')), isEmpty);
  });

  testWidgets('jump back mid-line files the wrong line\'s audio', (t) async {
    t.view.physicalSize = const Size(3000, 3600); t.view.devicePixelRatio = 3; addTearDown(t.view.reset);
    await t.pumpWidget(app(const ValueKey(3)));
    await settle(t);
    await native.say(t, lines[0].text);
    await settle(t, 40);
    await native.say(t, 'second speech');       // fluffs line 2 ...
    // Pressed directly: a start-up toast covers the button in this layout.
    t.widget<GestureDetector>(find.ancestor(of: find.byIcon(Icons.replay),
        matching: find.byType(GestureDetector)).first).onTap!(); // ... and goes back
    await settle(t, 20);
    await native.say(t, lines[0].text);
    await settle(t, 40);
    await native.say(t, lines[1].text);
    await settle(t, 60);
    final save = find.text('Save Recordings');
    if (save.evaluate().isNotEmpty) await t.tap(save.first);
    await settle(t, 20);
    String read(int i) { final f = File('${root.path}/recordings/${lines[i].id}.m4a');
      return f.existsSync() ? '"${f.readAsStringSync().trim()}"' : 'NOT SAVED'; }
    debugPrint('B: ${native.log.join('\n   ')}\n   saved line 1 = ${read(0)}\n   saved line 2 = ${read(1)}');
    final saved = [read(0), read(1)];
    await close(t);
    await settle(t, 200);
    expect(saved, ['"${lines[0].text}"', '"${lines[1].text}"']);
  });
}
