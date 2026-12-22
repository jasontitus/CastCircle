import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// A just_audio platform that plays every file for 150 ms and, like the real
/// players, refuses to load one that does not exist.
class FakeJustAudioPlatform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest r) async =>
      FakeAudioPlayer(r.id);
  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest r) async =>
      DisposePlayerResponse();
}

class FakeAudioPlayer extends AudioPlayerPlatform {
  FakeAudioPlayer(super.id) {
    _opened.add(this);
  }

  static final _opened = <FakeAudioPlayer>[];

  /// A phone call: the system pauses every player, also one whose recording
  /// is over.
  static void interruptAll() {
    for (final player in _opened) {
      player._data.add(PlayerDataMessage(playing: false));
    }
  }

  /// Paths in the order they were played, across all players.
  static final played = <String>[];

  /// How long opening a file takes.
  static Duration loading = Duration.zero;

  /// How long a file plays.
  static Duration length = const Duration(milliseconds: 150);
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  final _data = StreamController<PlayerDataMessage>.broadcast();
  String? path;
  void _emit(ProcessingStateMessage s) => _events.add(
    PlaybackEventMessage(
      processingState: s,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: const Duration(milliseconds: 150),
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ),
  );
  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;
  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _data.stream;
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
    if (loading > Duration.zero) await Future<void>.delayed(loading);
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
    Timer(length, () => _emit(ProcessingStateMessage.completed));
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest r) async => PauseResponse();
  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest r) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest r) async =>
      SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest r) async =>
      SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest r,
  ) async => SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest r) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest r,
  ) async => SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest r,
  ) async => SetShuffleOrderResponse();
  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
  setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest r,
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();
  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
  setCanUseNetworkResourcesForLiveStreamingWhilePaused(
    SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest r,
  ) async => SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();
  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
    SetPreferredPeakBitRateRequest r,
  ) async => SetPreferredPeakBitRateResponse();
  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
    SetAllowsExternalPlaybackRequest r,
  ) async => SetAllowsExternalPlaybackResponse();
  @override
  Future<SeekResponse> seek(SeekRequest r) async => SeekResponse();
  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest r,
  ) async => SetAndroidAudioAttributesResponse();
  @override
  Future<DisposeResponse> dispose(DisposeRequest r) async => DisposeResponse();
}
