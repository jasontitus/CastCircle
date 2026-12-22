import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';

import '../../core/constants.dart';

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
  /// call. It does not start again. [stop] also ends up here.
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
  Stream<void> get interruptions =>
      _recorder.onStateChanged().where((state) => state != RecordState.record);

  @override
  Future<void> dispose() => _recorder.dispose();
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
