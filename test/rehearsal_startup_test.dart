// Opening a rehearsal: voices that take seconds to load, a refused microphone
// and one rehearsal screen replacing another.
import 'dart:async';

import 'package:castcircle/data/services/stt_channel.dart';
import 'package:castcircle/data/services/stt_service.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  late RehearsalHarness app;
  setUp(() async => app = await RehearsalHarness.create());
  tearDown(() => RehearsalScreen.debugRecordOnlyCapture = null);

  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const kokoro = MethodChannel('com.lineguide/kokoro_mlx');

  final script = scriptOf([
    scriptLine(0, 'ANN', 'Good morning to you'),
    scriptLine(1, 'BOB', 'And to you'),
    scriptLine(2, 'ANN', 'Goodbye now'),
    scriptLine(3, 'BOB', 'Farewell my friend'),
  ]);

  final mineFirst = scriptOf([scriptLine(0, 'ANN', 'Good morning to you')]);

  /// Voices that were unloaded to free memory and take [loading] to come
  /// back, only to fail: the short first line is on the system voice.
  Future<void> unloadVoices(Duration loading) async {
    var slow = false;
    messenger.setMockMethodCallHandler(kokoro, (call) async {
      if (call.method != 'loadModel') return null;
      if (!slow) return true;
      await Future<void>.delayed(loading);
      return false;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(kokoro, null);
      await TtsService.instance.unloadKokoro();
    });
    await TtsService.instance.tryLoadKokoro();
    await TtsService.instance.unloadKokoro(reloadOnDemand: true);
    slow = true;
  }

  testWidgets('Play tapped while voices load starts the scene once they have', (
    tester,
  ) async {
    await unloadVoices(const Duration(seconds: 6));
    await app.open(tester, script, character: 'BOB');
    expect(app.state, RehearsalState.ready);
    await app.tap(tester, 'Play');
    await app.settle(tester, const Duration(seconds: 2));
    expect(app.spoken, isEmpty);
    expect(app.state, RehearsalState.ready);

    await app.settle(tester, const Duration(seconds: 6));
    expect(app.spoken, ['Good morning to you'], reason: 'once');
    expect(app.lineIndex, 1);
    expect(app.state, RehearsalState.listeningForMe);
    await app.close(tester);
  });

  testWidgets('Pause and Next while voices load are kept', (tester) async {
    app = await RehearsalHarness.create(
      preferences: {
        'rehearsal_pos:production:ACT I, Scene 1:BOB:sceneReadthrough': '1',
      },
    );
    await unloadVoices(const Duration(seconds: 6));
    await app.open(tester, script, character: 'BOB');
    await app.tap(tester, 'Pause');
    await app.tap(tester, 'Next');
    await app.tap(tester, 'Pause');
    await app.tap(tester, 'Next');
    await app.settle(tester, const Duration(seconds: 7));
    expect(app.spoken, ['Goodbye now'], reason: 'not resumed at line 2');
    expect(app.lineIndex, 3);
    await app.close(tester);
  });

  testWidgets('a setting-up step that fails does not block the scene', (
    tester,
  ) async {
    const channel = MethodChannel('flutter_tts');
    var broken = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getVoices') return <dynamic>[];
      if (call.method == 'setLanguage' && broken) {
        broken = false;
        throw PlatformException(code: 'no engine');
      }
      if (call.method == 'speak') {
        Timer(
          const Duration(milliseconds: 300),
          () => messenger.handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('speak.onComplete'),
            ),
            (_) {},
          ),
        );
      }
      return 1;
    });
    await app.open(tester, script, character: 'BOB');
    await app.settle(tester);
    expect(broken, isFalse);
    expect(app.lineIndex, 1, reason: 'heard the first line end');
    expect(app.state, RehearsalState.listeningForMe);
    await app.close(tester);
  });

  for (final overlap in ['replaced', 'left and opened again']) {
    testWidgets('a rehearsal that is $overlap keeps going', (tester) async {
      app.voiceTakes = const Duration(milliseconds: 900);
      await app.open(tester, script, character: 'BOB');
      final router = GoRouter.of(tester.element(find.byType(RehearsalScreen)));
      if (overlap == 'replaced') {
        unawaited(router.pushReplacement('/rehearsal'));
      } else {
        // The old screen is still sliding away when the new one opens.
        router.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        unawaited(router.push('/rehearsal'));
      }
      app.spoken.clear();
      await app.settle(tester, const Duration(seconds: 3));
      expect(find.byType(RehearsalScreen, skipOffstage: false), findsOneWidget);
      expect(app.lineIndex, 1, reason: 'resumed where it was');
      expect(app.state, RehearsalState.listeningForMe);
      await app.speech.say(tester, 'And to you');
      await app.settle(tester, const Duration(seconds: 4));
      expect(app.spoken, ['Goodbye now']);
      expect(app.lineIndex, 3, reason: 'heard that line end');
      expect(app.speech.openPath, isNotNull);

      // Headset buttons and interruptions still reach the open screen.
      await app.headset(tester, 'playPause');
      expect(app.state, RehearsalState.paused);
      await app.headset(tester, 'playPause');
      await app.settle(tester);
      await app.speech.interrupt();
      await app.settle(tester);
      expect(app.state, RehearsalState.paused);
      await app.close(tester);
    });
  }

  testWidgets('a first line waits for the answer about the microphone', (
    tester,
  ) async {
    // As left by the start of the app, which asks for speech only.
    await tester.runAsync(SttService.instance.init);
    expect(SttService.instance.isAvailable, isTrue);
    app.speech.microphoneRefused = true;
    app.speech.calls.clear();
    await app.open(tester, mineFirst, character: 'ANN');
    await app.settle(tester);
    expect(app.speech.calls, isNot(contains('listen')));
    expect(find.textContaining("Can't hear you."), findsOneWidget);
    await app.close(tester);
  });

  testWidgets('a rehearsal sliding away does not deafen the next one', (
    tester,
  ) async {
    RehearsalScreen.debugRecordOnlyCapture = true;
    addTearDown(() => SttChannel.instance.onPcm = null);
    await app.open(tester, mineFirst, character: 'ANN');
    expect(app.state, RehearsalState.listeningForMe);
    final router = GoRouter.of(tester.element(find.byType(RehearsalScreen)));
    router.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    app.speech.openPath = null;
    unawaited(router.push('/rehearsal'));
    for (var i = 0; i < 100 && app.speech.openPath == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(find.byType(RehearsalScreen, skipOffstage: false), findsNWidgets(2));
    // What the recognizer that follows the words hangs on.
    void words(Uint8List pcm) {}
    SttChannel.instance.onPcm = words;
    await app.settle(tester, const Duration(seconds: 1));
    expect(find.byType(RehearsalScreen, skipOffstage: false), findsOneWidget);
    expect(SttChannel.instance.onPcm, words);
    await app.close(tester);
  });

  group('a refused microphone on Android', () {
    late int starts;

    /// [ask] does what the system does when an app asks for a permission.
    void refuse(
      WidgetTester tester, {
      required bool ask,
      Object? Function()? allowed,
    }) {
      starts = 0;
      messenger.setMockMethodCallHandler(FakeSpeechPlugin.channel, (
        call,
      ) async {
        if (call.method == 'microphoneAllowed' && allowed != null) {
          return allowed();
        }
        if (call.method != 'startRecording' || app.speech.allowed) {
          if (call.method == 'startRecording') starts++;
          return app.speech.handle(call);
        }
        starts++;
        if (ask) {
          Timer(const Duration(milliseconds: 50), () {
            for (final state in [
              AppLifecycleState.inactive,
              AppLifecycleState.hidden,
              AppLifecycleState.paused,
              AppLifecycleState.hidden,
              AppLifecycleState.inactive,
              AppLifecycleState.resumed,
            ]) {
              tester.binding.handleAppLifecycleStateChanged(state);
            }
          });
        }
        throw PlatformException(code: 'NO_PERMISSION');
      });
    }

    Future<void> comeBack(WidgetTester tester) async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await app.settle(tester);
    }

    setUp(() => RehearsalScreen.debugRecordOnlyCapture = true);

    for (final (what, answer) in [
      ('says no', () => false),
      ('cannot tell', () => null),
    ]) {
      testWidgets('is tried once when the phone $what', (tester) async {
        app.speech.allowed = false;
        refuse(tester, ask: true, allowed: answer);
        await app.open(tester, script, character: 'ANN');
        await app.settle(tester, const Duration(seconds: 6));
        expect(starts, 1);
        expect(find.textContaining("Can't hear you."), findsOneWidget);
        await comeBack(tester);
        expect(starts, 1);
        await app.close(tester);
      });
    }

    testWidgets('carries on once it is allowed in Settings', (tester) async {
      app.speech.allowed = false;
      refuse(tester, ask: false);
      await app.open(tester, script, character: 'ANN');
      expect(starts, 1);
      await app.tap(tester, 'Fix in Settings');
      await comeBack(tester); // without allowing it
      expect(starts, 1);
      expect(find.textContaining("Can't hear you."), findsOneWidget);

      app.speech.allowed = true;
      await comeBack(tester);
      expect(starts, 2);
      expect(app.state, RehearsalState.listeningForMe);
      expect(app.speech.openPath, isNotNull);
      await app.close(tester);
    });
  });
}
