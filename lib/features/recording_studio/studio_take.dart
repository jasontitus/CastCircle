import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/models/script_models.dart';
import '../../data/services/audio_level_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/recording_paths.dart';
import '../../data/services/stt_adaptation_service.dart';
import '../../data/services/sync_queue.dart';
import '../../providers/production_providers.dart';
import 'studio_recorder.dart';

/// Why a take could not be saved, worded for the actor.
class StudioTakeException implements Exception {
  const StudioTakeException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Runs ancillary speech-model adaptation without changing the durable outcome
/// of a completed take.
Future<void> persistSttSampleBestEffort(
  Future<void> Function() addSample,
) async {
  try {
    await addSample();
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.error,
      'Studio: STT adaptation sample could not be saved',
      error,
      stack,
    );
  }
}

/// One recording in progress.
///
/// Everything the take needs is fixed when recording STARTS. The script can
/// refresh, the actor can move on and the screen can close before it stops,
/// and none of that may change which line the audio belongs to. It holds the
/// notifier and queue, not `ref`, because it also finishes after the studio
/// widget is gone.
class StudioTake {
  StudioTake({
    required this.line,
    required this.character,
    required this.productionId,
    required this.shared,
    required this.partialPath,
    required this.previous,
    required this.recordings,
    required this.queue,
    required this.adaptation,
  });

  /// An AAC file with no sound in it is a few hundred bytes of headers.
  static const minimumBytes = 1024;

  final ScriptLine line;
  final String character;
  final String? productionId;
  final bool shared;
  final String partialPath;

  /// The take this one would replace, if the line already had one.
  final Recording? previous;

  final RecordingsNotifier recordings;
  final SyncQueue queue;
  final SttAdaptationService adaptation;

  /// Set once [finish] has saved the take.
  Recording? saved;

  /// Stop the recorder and make the take durable: check the file, give it its
  /// own name, then point the line at it. The earlier take is left untouched,
  /// whatever goes wrong. Throws [StudioTakeException].
  Future<Recording> finish(StudioRecorder recorder, int durationMs) async {
    String? stopped;
    try {
      stopped = await recorder.stop();
    } catch (e) {
      _logError('recorder.stop failed', e);
    }

    final partial = File(partialPath);
    final bytes = await _lengthOf(partial);
    if (stopped == null || bytes < minimumBytes) {
      _logError(
        'recorder returned ${stopped == null ? 'no file' : '$bytes bytes'} '
        'for line=${line.id}',
      );
      await _deleteQuietly(partial);
      throw const StudioTakeException(
        'Nothing was recorded, so nothing was saved. Please try again.',
      );
    }

    File file;
    try {
      file = await partial.rename(
        p.join(p.dirname(partialPath), RecordingPaths.takeFileName(line.id)),
      );
    } catch (e) {
      _logError('take file could not be named for line=${line.id}', e);
      await _deleteQuietly(partial);
      throw const StudioTakeException(
        "Couldn't save that take. Please record the line again.",
      );
    }

    final recording = Recording(
      id: const Uuid().v4(),
      scriptLineId: line.id,
      character: character,
      localPath: file.path,
      durationMs: durationMs,
      recordedAt: DateTime.now(),
    );
    try {
      await recordings.add(recording);
    } catch (e) {
      _logError('take row could not be saved for line=${line.id}', e);
      await _deleteQuietly(file);
      throw const StudioTakeException(
        "Couldn't save that take. Please record the line again.",
      );
    }
    return saved = recording;
  }

  /// Settle on the new take: share it, and drop the one it replaced.
  Future<void> keepNew() async {
    final take = saved;
    if (take == null) return;
    _share(take);
    final old = previous;
    if (old != null && old.localPath != take.localPath) {
      // Only now is this safe. The new upload has replaced any queued one for
      // this line, so an upload still reading the old file either finishes
      // with the handle it has open or fails, and the queue ignores both.
      AudioLevelService.instance.invalidate(old.localPath);
      await _deleteQuietly(File(old.localPath));
    }
    final production = productionId;
    if (production == null) return;
    // Ancillary: the take is already durable and queued, so a failure here
    // must not turn into a false "save failed".
    await persistSttSampleBestEffort(
      () => adaptation.addSample(
        productionId: production,
        actorId: character,
        audioPath: take.localPath,
        transcript: line.text,
        durationMs: take.durationMs,
      ),
    );
  }

  /// Go back to the take this one replaced. [current] is the line's row now.
  Future<void> keepOld(Recording? current) async {
    final take = saved;
    final old = previous;
    if (take == null || old == null) return;

    // The new take is normally held back until the actor chooses, but a
    // background sync may have picked it up meanwhile. The server keeps the
    // latest take, so the old one then has to go up again as the latest.
    final newTakeLeftDevice =
        (current?.id == take.id && current?.remoteUrl != null) ||
        [
          ...queue.pending,
          ...queue.failed,
        ].any((job) => job.localPath == take.localPath);
    final restored = newTakeLeftDevice
        ? Recording(
            id: const Uuid().v4(),
            scriptLineId: old.scriptLineId,
            character: old.character,
            localPath: old.localPath,
            durationMs: old.durationMs,
            recordedAt: DateTime.now(),
          )
        : old;
    try {
      await recordings.add(restored);
    } catch (e) {
      _logError('old take could not be restored for line=${line.id}', e);
      throw const StudioTakeException(
        "Couldn't go back to the old take. The new one is still saved.",
      );
    }
    if (restored.remoteUrl == null) _share(restored);
    AudioLevelService.instance.invalidate(take.localPath);
    await _deleteQuietly(File(take.localPath));
  }

  void _share(Recording take) {
    final production = productionId;
    if (production == null || !shared) return;
    queue.enqueue(
      productionId: production,
      characterName: take.character,
      lineId: take.scriptLineId,
      recordingId: take.id,
      localPath: take.localPath,
      durationMs: take.durationMs,
      recordedAt: take.recordedAt,
    );
  }

  static Future<int> _lengthOf(File file) async {
    try {
      return await file.length();
    } catch (_) {
      return 0;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (e) {
      _logError('leftover audio file could not be removed', e);
    }
  }

  static void _logError(String message, [Object? error]) => DebugLogService
      .instance
      .logError(LogCategory.error, 'Studio: $message', error);

  /// Remove recordings that never finished, for example after a crash. Recent
  /// ones are left alone: another screen may still be writing them.
  static Future<void> removeStalePartials(Directory directory) async {
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    try {
      await for (final entry in directory.list()) {
        if (entry is! File ||
            !p.basename(entry.path).startsWith(RecordingPaths.partialPrefix)) {
          continue;
        }
        if ((await entry.lastModified()).isBefore(cutoff)) {
          await _deleteQuietly(entry);
        }
      }
    } catch (e) {
      _logError('unfinished recordings could not be cleaned up', e);
    }
  }
}
