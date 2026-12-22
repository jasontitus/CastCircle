// Kokoro voices coming back after they were unloaded to free memory.
import 'dart:async';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'support/fake_just_audio.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const kokoro = MethodChannel('com.lineguide/kokoro_mlx');
  const flutterTts = MethodChannel('flutter_tts');
  final tts = TtsService.instance;

  var loads = 0;
  var works = true;
  Completer<void>? holdLoad;
  final spoken = <String>[];
  var now = DateTime(2026);

  setUpAll(() async {
    JustAudioPlatform.instance = FakeJustAudioPlatform();
    messenger.setMockMethodCallHandler(kokoro, (call) async {
      if (call.method != 'loadModel') return null;
      loads++;
      await holdLoad?.future;
      if (!works) throw PlatformException(code: 'LOAD_FAILED');
      return true;
    });
    messenger.setMockMethodCallHandler(flutterTts, (call) async {
      if (call.method == 'getVoices') return <dynamic>[];
      if (call.method == 'speak') spoken.add('${call.arguments}');
      return 1;
    });
    TtsService.now = () => now;
    await tts.init();
  });

  setUp(() async {
    works = true;
    holdLoad = null;
    now = now.add(const Duration(hours: 1));
    await tts.tryLoadKokoro();
    await tts.unloadKokoro(reloadOnDemand: true);
    loads = 0;
    spoken.clear();
  });

  test('one failed reload does not lose the voices for good', () async {
    works = false;
    await tts.init();
    expect(tts.isKokoroLoaded, isFalse);
    works = true;
    await tts.init();
    expect(tts.isKokoroLoaded, isTrue);
    expect(loads, 2);
  });

  test('init and speak share one load', () async {
    holdLoad = Completer();
    final opening = tts.init();
    final again = tts.init();
    final speaking = tts.speak('Hello there');
    await pumpEventQueue();
    expect(loads, 1);
    expect(spoken, isEmpty);
    works = false; // so the line is spoken by the system voice
    holdLoad!.complete();
    await Future.wait([opening, again, speaking]);
    expect(loads, 1);
    expect(spoken, hasLength(1));
  });

  test('lines do not keep waiting for voices that will not load', () async {
    works = false;
    for (var i = 0; i < 5; i++) {
      await tts.speak('line $i');
    }
    expect(loads, 1, reason: 'not again for every line');
    for (var i = 0; i < 5; i++) {
      now = now.add(const Duration(minutes: 5));
      await tts.speak('later $i');
    }
    expect(loads, 3, reason: 'then no more');
    expect(spoken, hasLength(10), reason: 'every line was still spoken');

    // Opening another rehearsal is a new chance.
    works = true;
    await tts.init();
    expect(tts.isKokoroLoaded, isTrue);
  });

  test('voices deleted meanwhile are not loaded again', () async {
    holdLoad = Completer();
    final opening = tts.init();
    await pumpEventQueue();
    final deleting = tts.unloadKokoro();
    holdLoad!.complete();
    await Future.wait([opening, deleting]);
    expect(tts.isKokoroLoaded, isFalse);
    loads = 0;
    await tts.init();
    await tts.speak('Hello');
    expect(loads, 0);
  });

  test('a closing screen does not take a newer one off the events', () {
    void older() {}
    void newer() {}
    tts
      ..setCompletionHandler(older)
      ..onPlaybackStarted = older
      ..setCompletionHandler(newer)
      ..onPlaybackStarted = newer
      ..removeHandlers(completion: older, playbackStarted: older);
    expect(tts.onPlaybackStarted, newer);
    expect(tts.completionHandler, newer);
    tts.removeHandlers(completion: newer, playbackStarted: newer);
    expect(tts.onPlaybackStarted, isNull);
    expect(tts.completionHandler, isNull);
  });
}
