import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';

import '../../core/constants.dart';
import '../../data/services/debug_log_service.dart';

/// The part of the microphone recorder the studio needs.
///
/// A seam, not an abstraction for its own sake: the recorder plugin has no
/// implementation on the test host, so without it none of the studio's
/// take-handling could be tested.
abstract class StudioRecorder {
  Future<bool> hasPermission();

  /// Record AAC to [path] until [stop].
  Future<void> start(String path);

  /// Finish the file. Null when the recorder has nothing to hand back.
  Future<String?> stop();

  /// The recorder stopped taking sound by itself, for example for a phone
  /// call. It does not start again. [stop] also ends up here, and one call may
  /// be reported more than once.
  ///
  /// An error means that the microphone failed. Android answers [start] first
  /// and only then says that it could not open it.
  Stream<void> get interruptions;

  Future<void> dispose();
}

class _PluginStudioRecorder implements StudioRecorder {
  final AudioRecorder _recorder = AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start(String path) => _recorder.start(
    const RecordConfig(
      encoder: AudioEncoder.aacLc,
      sampleRate: AppConstants.sampleRate,
      bitRate: 128000,
    ),
    path: path,
  );

  @override
  Future<String?> stop() => _recorder.stop();

  @override
  Stream<void> get interruptions => recorderInterruptions(
    _recorder.onStateChanged(),
    // Only on iOS: on Android the recorder reports these itself, and taking
    // the sound from our own player would count as an interruption.
    Platform.isIOS
        ? Stream.fromFuture(
            AudioSession.instance,
          ).asyncExpand((session) => session.interruptionEventStream)
        : const Stream.empty(),
  );

  @override
  Future<void> dispose() => _recorder.dispose();
}

/// What the recorder says about itself, together with what the [system] says.
/// On iOS a phone call has usually stopped the recorder before the plugin
/// looks, and then the plugin says nothing.
@visibleForTesting
Stream<void> recorderInterruptions(
  Stream<RecordState> recorder,
  Stream<AudioInterruptionEvent> system,
) {
  final subscriptions = <StreamSubscription<void>>[];
  late final StreamController<void> merged;
  merged = StreamController<void>(
    onListen: () => subscriptions.addAll([
      recorder.listen((state) {
        if (state != RecordState.record) merged.add(null);
      }, onError: merged.addError),
      system.listen(
        (event) {
          if (event.begin) merged.add(null);
        },
        // The recorder itself is fine, so this must not end a take.
        onError: (Object e) => DebugLogService.instance.logError(
          LogCategory.error,
          'Studio: interruptions unavailable',
          e,
        ),
      ),
    ]),
    onCancel: () async {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    },
  );
  return merged.stream;
}

/// Creates one recorder per studio visit.
final studioRecorderFactoryProvider = Provider<StudioRecorder Function()>(
  (ref) => _PluginStudioRecorder.new,
);

/// Creates the player that plays takes back, in the studio and in the list of
/// recordings.
final takePlayerFactoryProvider = Provider<AudioPlayer Function()>(
  (ref) => AudioPlayer.new,
);
