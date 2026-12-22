// Pause, Next or leaving while a line is still being prepared: the voice must
// not start afterwards, over the microphone or a scene that has stopped.
import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'support/fake_just_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const systemVoice = MethodChannel('flutter_tts');
  const kokoro = MethodChannel('com.lineguide/kokoro_mlx');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tts = TtsService.instance;
  const step = Duration(milliseconds: 60);

  late Directory folder;
  late List<String> calls;
  setUpAll(() async {
    JustAudioPlatform.instance = FakeJustAudioPlatform();
    folder = Directory.systemTemp.createTempSync('tts');
    messenger.setMockMethodCallHandler(systemVoice, (call) async {
      if (call.method == 'getVoices') return <dynamic>[];
      if (call.method == 'setPitch') await Future<void>.delayed(step);
      calls.add(call.method);
      return 1;
    });
    calls = [];
    await tts.init();
  });
  setUp(() => calls = []);
  tearDownAll(() {
    messenger.setMockMethodCallHandler(systemVoice, null);
    messenger.setMockMethodCallHandler(kokoro, null);
    folder.deleteSync(recursive: true);
  });

  test('the system voice stays quiet after a stop', () async {
    final line = tts.speak('Who is there?');
    await Future<void>.delayed(step ~/ 2);
    await tts.stop();
    await line;
    expect(calls, isNot(contains('speak')));

    await tts.speak('Who is there?');
    expect(calls, contains('speak'));
    await tts.stop();
  });

  test('so does Kokoro, while the audio is loading', () async {
    final audio = File('${folder.path}/line.wav')..writeAsBytesSync([1, 2, 3]);
    messenger.setMockMethodCallHandler(kokoro, (call) async {
      switch (call.method) {
        case 'getModelStatus':
          return <String, dynamic>{'downloaded': true, 'loaded': true};
        case 'loadModel':
          return true;
        case 'synthesize':
          return audio.path;
      }
      return true;
    });
    expect(await tts.tryLoadKokoro(), isTrue);
    FakeAudioPlayer.loading = step;
    addTearDown(() => FakeAudioPlayer.loading = Duration.zero);
    var started = 0;
    tts.onPlaybackStarted = () => started++;
    addTearDown(() => tts.onPlaybackStarted = null);
    FakeAudioPlayer.played.clear();

    for (final after in [step ~/ 6, step ~/ 2, step]) {
      final line = tts.speak('Who is there?');
      await Future<void>.delayed(after);
      await tts.stop();
      await line.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(step * 2);
      expect(FakeAudioPlayer.played, isEmpty, reason: 'stopped after $after');
      expect(started, 0, reason: 'stopped after $after');
    }
    expect(calls, isNot(contains('speak')), reason: 'nor the system voice');

    await tts.speak('Who is there?');
    expect(FakeAudioPlayer.played, [audio.path]);
    expect(started, 1);
  });
}
