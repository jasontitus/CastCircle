import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/features/recording_studio/studio_recorder.dart';
import 'package:just_audio/just_audio.dart';

/// Notes what is played, with the habits of just_audio: it still counts as
/// playing once a take has ended, and a player that counts as playing starts
/// by itself as soon as a file is loaded.
class FakePlayer implements AudioPlayer {
  final played = <String>[];

  /// How long opening a file takes.
  Duration loading = Duration.zero;

  @override
  bool playing = false;
  var _state = ProcessingState.idle;
  String? _path;
  final _states = StreamController<PlayerState>.broadcast();

  void _emit() => _states.add(PlayerState(playing, _state));

  /// The take has been heard to its end.
  void finish() {
    _state = ProcessingState.completed;
    _emit();
  }

  @override
  Stream<PlayerState> get playerStateStream => _states.stream;
  @override
  Future<Duration?> setFilePath(
    String filePath, {
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    if (loading > Duration.zero) await Future<void>.delayed(loading);
    _path = filePath;
    _state = ProcessingState.ready;
    if (playing) played.add(filePath);
    return const Duration(seconds: 1);
  }

  @override
  Future<void> play() async {
    if (playing) return;
    playing = true;
    played.add(_path!);
  }

  @override
  Future<void> pause() async {
    if (!playing) return;
    playing = false;
    _emit();
  }

  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> stop() async {
    playing = false;
    _state = ProcessingState.idle;
    _emit();
  }

  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeRecorder implements StudioRecorder {
  bool allowed = true;
  bool recording = false;
  bool disposed = false;
  bool failStart = false;

  /// [stop] hands back nothing, as when the phone took the microphone away.
  bool losesFile = false;
  final _interruptions = StreamController<void>.broadcast();

  /// A phone call: the recorder pauses by itself.
  void interrupt() => _interruptions.add(null);

  /// The microphone cannot be opened, which Android only tells afterwards.
  void fail() {
    recording = false;
    File(path!).deleteSync();
    _interruptions.addError(StateError('microphone is busy'));
  }

  /// [fail] before [start] has even answered.
  bool failWhileStarting = false;

  @override
  Stream<void> get interruptions => _interruptions.stream;

  /// What the file holds after [stop]. Empty means a recording that failed.
  List<int> audio = List.filled(4096, 7);
  String? path;
  final paths = <String>[];

  @override
  Future<bool> hasPermission() async => allowed;

  @override
  Future<void> start(String path) async {
    if (failStart) throw StateError('microphone is busy');
    this.path = path;
    paths.add(path);
    if (!File(path).parent.existsSync()) throw StateError('no folder $path');
    // Real recorders open the file at once and fill it as they go.
    File(path).writeAsBytesSync([1, 2, 3]);
    recording = true;
    if (failWhileStarting) {
      fail();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  @override
  Future<String?> stop() async {
    if (!recording) return null;
    recording = false;
    File(path!).writeAsBytesSync(audio);
    return losesFile ? null : path;
  }

  @override
  Future<void> dispose() async => disposed = true;
}

/// Uploads start and never finish, so queued jobs stay visible.
class SlowUploads implements RecordingUploader {
  @override
  bool get isReady => true;
  @override
  Future<String> upload(SyncJob job) => Completer<String>().future;
  @override
  Future<void> saveMetadata(SyncJob job, String remoteUrl) async {}
  @override
  Future<void> discardUpload(SyncJob job, String remoteUrl) async {}
}
