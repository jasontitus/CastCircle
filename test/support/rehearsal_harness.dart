import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/main.dart'
    show databaseProvider, sharedPreferencesProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_just_audio.dart';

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

/// The capture rules of AppleSttPlugin before it learned to clean up after
/// itself: `stop` leaves a recording open and `startRecording` refuses while
/// one is. The "audio" in each file is what was said while it was open.
class FakeSpeechPlugin {
  static const channel = MethodChannel('com.lineguide/apple_stt');

  /// Whether the user allowed the microphone and speech recognition.
  bool allowed = true;

  /// Speech recognition is allowed, but the microphone was refused.
  bool microphoneRefused = false;

  /// `stop` closes an open recording, as both phones do, and leaves its file
  /// behind, as Android does.
  bool stopClosesRecording = false;

  /// Turning the recording into a file fails.
  bool failsFinishing = false;

  /// How long finishing a recording takes.
  Duration finishing = Duration.zero;

  final calls = <String>[];
  final refused = <String>[];
  int? session;
  int? recordingSession;
  String? openPath;
  final _heard = StringBuffer();

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'initialize':
        if (microphoneRefused && call.arguments['microphone'] == true) {
          throw PlatformException(code: 'DENIED');
        }
        return allowed;
      case 'listen':
        session = call.arguments['sessionId'] as int;
        return true;
      case 'stop':
        session = null;
        if (stopClosesRecording && openPath != null) {
          File(openPath!).writeAsStringSync(_heard.toString().padRight(200));
          openPath = null;
        }
        return null;
      case 'openAppSettings':
        return true;
      case 'microphoneAllowed':
        return allowed;
      case 'startRecording':
        final path = call.arguments['path'] as String;
        if (!allowed) return false;
        if (openPath != null) {
          refused.add(path);
          throw PlatformException(code: 'ALREADY_RECORDING');
        }
        openPath = path;
        recordingSession = call.arguments['sessionId'] as int;
        session ??= recordingSession;
        _heard.clear();
        return true;
      case 'stopRecording':
        final path = openPath;
        if (path == null) return null;
        openPath = null;
        final heard = _heard.toString().trim();
        if (finishing > Duration.zero) await Future<void>.delayed(finishing);
        if (failsFinishing) throw PlatformException(code: 'EXPORT_FAILED');
        File(path).writeAsStringSync(heard.padRight(200));
        return {'path': path, 'durationMs': 3000};
    }
    return null;
  }

  Future<void> say(WidgetTester tester, String text) async {
    _heard.write('$text ');
    await _send('onResult', {
      'sessionId': session,
      'text': text,
      'isFinal': false,
    });
    await tester.pump();
  }

  Future<void> level(WidgetTester tester, double level) async {
    await _send('onLevel', {'sessionId': session, 'level': level});
    await tester.pump();
  }

  /// The recognizer gives up on what it is listening to.
  Future<void> fail(WidgetTester tester) async {
    final failed = {'sessionId': session, 'error': 'Recognizer unavailable'};
    await _send('onError', failed);
    await _send('onDone', failed);
    await tester.pump();
  }

  /// The audio input changed, so listening has to start anew.
  Future<void> changeInput(WidgetTester tester) async {
    await _send('onDone', {'sessionId': session});
    await tester.pump();
  }

  /// The system takes the audio away, as a phone call does.
  Future<void> interrupt() => _send('onAudioInterruption', {
    'state': 'began',
    'began': true,
    'shouldResume': false,
  });

  /// The microphone changed its format, so the open recording was dropped.
  Future<void> loseRecording(WidgetTester tester, {int? sessionId}) async {
    openPath = null;
    await _send('onRecordingLost', {
      'sessionId': sessionId ?? recordingSession,
    });
    await tester.pump();
  }

  static Future<void> _send(String method, Object? arguments) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(MethodCall(method, arguments)),
            (_) {},
          );
}

ScriptLine scriptLine(int index, String character, String text) => ScriptLine(
  id: 'line$index-0000-0000',
  act: 'I',
  scene: '1',
  lineNumber: index,
  orderIndex: index,
  character: character,
  text: text,
  lineType: LineType.dialogue,
);

ParsedScript scriptOf(List<ScriptLine> lines) {
  final names = {for (final line in lines) line.character}.toList();
  return ParsedScript(
    title: 'Test play',
    lines: lines,
    rawText: '',
    characters: [
      for (final (i, name) in names.indexed)
        ScriptCharacter(
          name: name,
          colorIndex: i,
          lineCount: lines.where((l) => l.character == name).length,
        ),
    ],
    scenes: [
      ScriptScene(
        id: 'scene',
        act: 'I',
        sceneName: 'ACT I, Scene 1',
        location: '',
        description: '',
        startLineIndex: 0,
        endLineIndex: lines.length - 1,
        characters: names,
      ),
    ],
  );
}

/// The real rehearsal screen with its real services. Only the native side is
/// faked.
class RehearsalHarness {
  RehearsalHarness._(this.root, this.db);

  final Directory root;
  final AppDatabase db;
  final speech = FakeSpeechPlugin();

  /// Lines given to the system voice, which finishes after [voiceTakes].
  final spoken = <String>[];
  Duration voiceTakes = const Duration(milliseconds: 300);

  /// The speed the system voice was told last. 0.5 is the normal one.
  double? speechRate;

  late ProviderContainer container;

  /// Call from `setUpAll`. The services are singletons that keep the futures
  /// of their first use; those must belong to the real clock, not to the fake
  /// one of whichever test comes first.
  static Future<void> warmUp() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    JustAudioPlatform.instance = FakeJustAudioPlatform();
    _mockQuietPlugins();
    _mockVoice(null);
    await AudioSession.instance;
    await TtsService.instance.init();
  }

  static Future<RehearsalHarness> create({
    Map<String, Object> preferences = const {},
  }) async {
    final root = Directory.systemTemp.createTempSync('rehearsal');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues(preferences);
    final harness = RehearsalHarness._(
      root,
      AppDatabase.forTesting(NativeDatabase.memory()),
    );
    FakeAudioPlayer.played.clear();
    _mockQuietPlugins();
    _mockVoice(harness);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          FakeSpeechPlugin.channel,
          harness.speech.handle,
        );
    final prefs = await SharedPreferences.getInstance();
    harness.container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(harness.db),
        sharedPreferencesProvider.overrideWithValue(prefs),
        connectivityChangesProvider.overrideWithValue(const Stream.empty()),
      ],
    );
    return harness;
  }

  static void _mockQuietPlugins() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface.'
      'WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]),
    );
    for (final name in [
      'com.ryanheise.audio_session',
      'com.lineguide/media_controls',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (_) async => <String, dynamic>{},
      );
    }
  }

  static void _mockVoice(RehearsalHarness? harness) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('flutter_tts');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getVoices') return <dynamic>[];
      if (call.method == 'setSpeechRate') {
        harness?.speechRate = call.arguments as double;
      }
      if (call.method == 'speak' && harness != null) {
        final said = call.arguments;
        harness.spoken.add(said is Map ? '${said['text']}' : '$said');
        Timer(harness.voiceTakes, () {
          messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('speak.onComplete'),
            ),
            (_) {},
          );
        });
      }
      return 1;
    });
  }

  /// Real letter shapes. The default test font draws every letter as wide as
  /// it is tall, which overflows layouts that fit on any device.
  static Future<void> loadFonts() async {
    final fonts =
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/'
        'material_fonts';
    Future<ByteData> read(String name) async =>
        ByteData.sublistView(await File('$fonts/$name').readAsBytes());
    final roboto = FontLoader('Roboto');
    for (final weight in ['Regular', 'Medium', 'Bold', 'Italic']) {
      roboto.addFont(read('Roboto-$weight.ttf'));
    }
    await roboto.load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(read('MaterialIcons-Regular.otf'))).load();
  }

  T read<T>(ProviderListenable<T> provider) => container.read(provider);

  int get lineIndex => read(currentLineIndexProvider);
  RehearsalState get state => read(rehearsalStateProvider);

  /// Opens the screen from a page behind it, as the hub does.
  Future<void> open(
    WidgetTester tester,
    ParsedScript script, {
    String? character,
    RehearsalMode mode = RehearsalMode.sceneReadthrough,
    bool hideMyLines = false,
    Size size = const Size(390, 844),
    double textScale = 1,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    container.read(currentScriptProvider.notifier).state = script;
    container.read(selectedSceneProvider.notifier).state = script.scenes.single;
    container.read(rehearsalCharacterProvider.notifier).state = character;
    container.read(rehearsalModeProvider.notifier).state = mode;
    container.read(hideMyLinesProvider.notifier).state = hideMyLines;
    container.read(currentProductionProvider.notifier).state = Production(
      id: 'production',
      title: 'Test play',
      organizerId: 'organizer',
      createdAt: DateTime(2026),
      status: ProductionStatus.scriptImported,
    );
    final router = GoRouter(
      initialLocation: '/hub',
      observers: [rehearsalCoveredObserver],
      routes: [
        GoRoute(
          path: '/hub',
          builder: (_, _) => const Scaffold(body: Text('HUB')),
        ),
        GoRoute(path: '/rehearsal', builder: (_, _) => const RehearsalScreen()),
        GoRoute(
          path: '/ai-models',
          builder: (_, _) => Scaffold(appBar: AppBar(title: Text('MODELS'))),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: ThemeData.dark(useMaterial3: true),
          routerConfig: router,
        ),
      ),
    );
    unawaited(router.push('/rehearsal'));
    await settle(tester);
  }

  /// Lets real I/O and [duration] of fake time pass together.
  Future<void> settle(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 1500),
  ]) async {
    const step = Duration(milliseconds: 50);
    for (var t = Duration.zero; t < duration; t += step) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(step);
    }
  }

  /// Taps the button called [label], whether that is its text, its tooltip
  /// or only what a screen reader says.
  Future<void> tap(WidgetTester tester, String label) async {
    final finders = [
      find.byTooltip(label),
      find.bySemanticsLabel(label),
      find.text(label),
    ];
    await tester.tap(
      finders.firstWhere((finder) => finder.evaluate().isNotEmpty).first,
    );
    await tester.pump();
  }

  /// A button on a headset or the lock screen.
  Future<void> headset(WidgetTester tester, String command) async {
    const media = MethodChannel('com.lineguide/media_controls');
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      media.name,
      media.codec.encodeMethodCall(MethodCall('onMediaCommand', command)),
      (_) {},
    );
    await tester.pump();
  }

  /// Closes the screen and lets every timer it left run out.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester, const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 40));
    container.dispose();
    await tester.runAsync(db.close);
    await tester.pump(const Duration(seconds: 1));
    root.deleteSync(recursive: true);
  }

  List<String> filesIn(String directory) {
    final dir = Directory('${root.path}/$directory');
    if (!dir.existsSync()) return const [];
    return [
      for (final file in dir.listSync().whereType<File>())
        if (file.path.endsWith('.m4a')) file.path,
    ];
  }

  /// What was said in the recording saved for [lineId], or null.
  String? savedWords(String lineId) {
    final recording = read(recordingsProvider)[lineId];
    if (recording == null) return null;
    return File(recording.localPath).readAsStringSync().trim();
  }
}
