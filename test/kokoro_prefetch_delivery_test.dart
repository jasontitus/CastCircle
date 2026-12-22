// Drives the real TtsService against a fake native Kokoro channel (one real
// file per synthesis, deleted on releaseSynthesis as KokoroMLXService does)
// and an audio player that rejects missing files. Replays the rehearsal loop:
// speak A, prefetch B when A starts, stop() on the line change, speak B.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'support/fake_just_audio.dart';

const _kokoro = MethodChannel('com.lineguide/kokoro_mlx');
const _flutterTts = MethodChannel('flutter_tts');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  final tts = TtsService.instance;
  late Directory dir;
  final systemSpoken = <String>[];
  final synthesized = <String>[];
  final nativeCalls = <String>[];
  var synthesisTime = const Duration(milliseconds: 40);

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('deliveries');
    JustAudioPlatform.instance = FakeJustAudioPlatform();
    var n = 0;
    messenger.setMockMethodCallHandler(_kokoro, (call) async {
      nativeCalls.add(call.method);
      switch (call.method) {
        case 'getModelStatus':
          return {'downloaded': true, 'loaded': true};
        case 'loadModel':
          return true;
        case 'synthesize':
          synthesized.add(call.arguments['text'] as String);
          await Future<void>.delayed(synthesisTime);
          final file = File('${dir.path}/${n++}.wav');
          file.writeAsBytesSync(Uint8List(64));
          return file.path;
        case 'releaseSynthesis':
          final file = File(call.arguments['path'] as String);
          if (file.existsSync()) file.deleteSync();
          return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_flutterTts, (call) async {
      if (call.method == 'getVoices') return <dynamic>[];
      if (call.method == 'speak') systemSpoken.add('${call.arguments}');
      return 1;
    });
    await tts.init();
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  setUp(() {
    systemSpoken.clear();
    synthesized.clear();
    nativeCalls.clear();
    FakeAudioPlayer.played.clear();
    synthesisTime = const Duration(milliseconds: 40);
  });

  for (final (name, time) in [
    ('finished', const Duration(milliseconds: 40)),
    ('still running', const Duration(milliseconds: 400)),
  ]) {
    test('a prefetch that is $name survives the line change', () async {
      expect(tts.isKokoroLoaded, isTrue);
      List<Future<String?>>? prefetched;
      tts.onPlaybackStarted = () {
        synthesisTime = time;
        prefetched ??= tts.prepareKokoro('Line B.', character: 'B');
      };
      await tts.speak('Line A.', character: 'A');
      unawaited(tts.stop(reason: 'advanceLine'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      tts.onPlaybackStarted = null;
      await tts.speak('Line B.', character: 'B', precomputedChunks: prefetched);

      expect(systemSpoken, isEmpty);
      expect(FakeAudioPlayer.played, hasLength(2));
      expect(synthesized, ['Line A.', 'Line B.']);
      await tts.stop();
      expect(dir.listSync(), isEmpty, reason: 'played audio is released');
    });
  }

  test('a prefetch evicted without playing is released', () async {
    final prefetched = tts.prepareKokoro('Never heard.', character: 'A')!;
    await tts.stop(reason: 'jumpBack');
    await tts.releasePreparedKokoro(prefetched);
    expect(dir.listSync(), isEmpty);
  });

  group('unloading the voice model', () {
    test('clears the loaded state, so a later load reaches native', () async {
      await tts.unloadKokoro();
      expect(nativeCalls, contains('unloadModel'));
      expect(tts.isKokoroLoaded, isFalse);
      expect(tts.kokoroLoadedListenable.value, isFalse);
      expect(tts.activeEngine, TtsEngine.system);

      nativeCalls.clear();
      expect(await tts.tryLoadKokoro(), isTrue);
      expect(nativeCalls, contains('loadModel'));
      expect(tts.isKokoroLoaded, isTrue);
      expect(tts.kokoroLoadedListenable.value, isTrue);
    });

    test('after a deliberate unload, speaking does not load it', () async {
      await tts.unloadKokoro();
      nativeCalls.clear();
      await tts.speak('Hello.', character: 'A');
      expect(nativeCalls, isNot(contains('loadModel')));
      expect(systemSpoken, hasLength(1));
      await tts.tryLoadKokoro();
    });

    test('after unloading for memory, the next line brings it back', () async {
      await tts.unloadKokoro(reloadOnDemand: true);
      expect(tts.isKokoroLoaded, isFalse);
      await tts.speak('Hello.', character: 'A');
      expect(systemSpoken, isEmpty);
      expect(FakeAudioPlayer.played, hasLength(1));
      expect(tts.isKokoroLoaded, isTrue);
    });
  });
}
