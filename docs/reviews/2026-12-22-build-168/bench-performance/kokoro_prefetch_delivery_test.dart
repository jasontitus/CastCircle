// F1 proof. Drives the REAL TtsService against a fake native Kokoro channel
// (creates a real delivery file per synthesize, unlinks it on
// releaseSynthesis, exactly like KokoroMLXService.releaseDelivery) and a fake
// just_audio platform that refuses to load a file that does not exist.
// Replays the rehearsal loop: speak A -> prefetch B on playback start ->
// _advanceLine's stop() -> speak B with the prefetched futures.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

const kokoro = MethodChannel('com.lineguide/kokoro_mlx');
const flutterTts = MethodChannel('flutter_tts');

class FakePlatform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest r) async => FakePlayer(r.id);
  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest r) async =>
      DisposePlayerResponse();
}

class FakePlayer extends AudioPlayerPlatform {
  FakePlayer(super.id);
  static final played = <String>[];
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  String? path;
  void _emit(ProcessingStateMessage s) => _events.add(PlaybackEventMessage(
        processingState: s,
        updateTime: DateTime.now(),
        updatePosition: Duration.zero,
        bufferedPosition: Duration.zero,
        duration: const Duration(milliseconds: 150),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ));
  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;
  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => const Stream.empty();
  @override
  Future<LoadResponse> load(LoadRequest r) async {
    final map = r.audioSourceMessage.toMap();
    String? uri;
    void walk(dynamic m) {
      if (m is Map) {
        if (m['uri'] is String) uri = m['uri'] as String;
        m.values.forEach(walk);
      } else if (m is List) {
        m.forEach(walk);
      }
    }
    walk(map);
    path = Uri.parse(uri!).toFilePath();
    if (!File(path!).existsSync()) {
      throw PlatformException(code: '-1100', message: 'file does not exist');
    }
    _emit(ProcessingStateMessage.ready);
    return LoadResponse(duration: const Duration(milliseconds: 150));
  }
  @override
  Future<PlayResponse> play(PlayRequest r) async {
    played.add(path!);
    Timer(const Duration(milliseconds: 150),
        () => _emit(ProcessingStateMessage.completed));
    return PlayResponse();
  }
  @override
  Future<PauseResponse> pause(PauseRequest r) async => PauseResponse();
  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest r) async => SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest r) async => SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest r) async => SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest r) async =>
      SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest r) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest r) async =>
      SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(SetShuffleOrderRequest r) async =>
      SetShuffleOrderResponse();
  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest r) async =>
          SetAutomaticallyWaitsToMinimizeStallingResponse();
  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest r) async =>
          SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();
  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest r) async =>
      SetPreferredPeakBitRateResponse();
  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest r) async =>
      SetAllowsExternalPlaybackResponse();
  @override
  Future<SeekResponse> seek(SeekRequest r) async => SeekResponse();
  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest r) async =>
      SetAndroidAudioAttributesResponse();
  @override
  Future<DisposeResponse> dispose(DisposeRequest r) async => DisposeResponse();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final m = binding.defaultBinaryMessenger;
  late Directory dir;
  final systemSpoken = <String>[];
  final synthCalls = <String>[];
  var synthMs = 40;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('deliveries');
    JustAudioPlatform.instance = FakePlatform();
    var n = 0;
    m.setMockMethodCallHandler(kokoro, (c) async {
      switch (c.method) {
        case 'getModelStatus':
          return {'downloaded': true, 'loaded': true};
        case 'loadModel':
          return true;
        case 'synthesize':
          synthCalls.add('${c.arguments['requestGroup']}');
          await Future<void>.delayed(Duration(milliseconds: synthMs));
          final f = File('${dir.path}/${n++}.wav');
          f.writeAsBytesSync(Uint8List(64));
          return f.path;
        case 'releaseSynthesis':
          final f = File(c.arguments['path'] as String);
          if (f.existsSync()) f.deleteSync();
          return true;
      }
      return null;
    });
    m.setMockMethodCallHandler(flutterTts, (c) async {
      if (c.method == 'getVoices') return <dynamic>[];
      if (c.method == 'speak') {
        systemSpoken.add('${c.arguments is Map ? c.arguments['text'] : c.arguments}');
      }
      return 1;
    });
    await TtsService.instance.init();
  });

  for (final scenario in [('prefetch finished', 40), ('prefetch in flight', 400)]) {
    test('line after stop(): ${scenario.$1}', () async {
      final tts = TtsService.instance;
      expect(tts.isKokoroLoaded, isTrue);
      systemSpoken.clear();
      synthCalls.clear();
      FakePlayer.played.clear();
      synthMs = 40;

      List<Future<String?>>? prefetched;
      tts.onPlaybackStarted = () {
        synthMs = scenario.$2;
        prefetched ??= tts.prepareKokoro('Line B.', character: 'B');
      };
      await tts.speak('Line A.', character: 'A');
      // _advanceLine
      unawaited(tts.stop(reason: 'advanceLine'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      tts.onPlaybackStarted = null;
      final sw = Stopwatch()..start();
      tts.onPlaybackStarted = () =>
          // ignore: avoid_print
          print('RESULT ${scenario.$1}: Kokoro audio for B after ${sw.elapsedMilliseconds} ms');
      await tts.speak('Line B.', character: 'B', precomputedChunks: prefetched);
      // ignore: avoid_print
      print('RESULT ${scenario.$1}: kokoro plays=${FakePlayer.played.length} '
          'system-voice lines=$systemSpoken synthesize calls=${synthCalls.length}');
      await tts.stop();
    });
  }
}
