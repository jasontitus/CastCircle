import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/recording_paths.dart';

/// The actor's own line, recorded while they rehearsed it. Lives in the
/// temporary directory until they choose to keep it.
class RehearsalTake {
  const RehearsalTake({
    required this.lineId,
    required this.path,
    required this.durationMs,
    required this.matched,
    required this.sequence,
    this.voiceHeard = true,
  });

  static const _prefix = 'rehearsal_';

  /// A fresh name for every capture: the same line can be recorded again
  /// while the previous attempt is still being written.
  static String temporaryFileName(String lineId) =>
      '$_prefix${lineId}_${const Uuid().v4()}.m4a';

  final String lineId;
  final String path;
  final int durationMs;

  /// The words matched the script. False also when nothing checked them.
  final bool matched;

  /// Order in which captures started. Finalizing one can take longer than
  /// recording the next.
  final int sequence;

  /// The level rose above that of the room. False is no proof of silence: a
  /// quiet speaker may stay below what the microphone level can tell.
  final bool voiceHeard;

  /// Whether this should be kept over [other], a take of the same line: a
  /// matched one over one that is not, then one with a voice in it over one
  /// that may be silent, otherwise the later one.
  bool isBetterThan(RehearsalTake other) {
    if (matched != other.matched) return matched;
    if (!matched && voiceHeard != other.voiceHeard) return voiceHeard;
    return sequence > other.sequence;
  }

  Future<void> deleteFile() => deleteTemporaryFile(path);

  static Future<void> deleteTemporaryFile(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// Delete captures an earlier run of the app left behind.
  static Future<void> sweepLeftovers(
    Directory directory, {
    Duration olderThan = const Duration(days: 1),
  }) async {
    final cutoff = DateTime.now().subtract(olderThan);
    try {
      await for (final entity in directory.list()) {
        if (entity is! File) continue;
        // The iPhone keeps the unfinished files of a capture next to it,
        // under a hidden name.
        final name = p.basename(entity.path);
        if (!name.startsWith(_prefix) && !name.startsWith('.$_prefix')) {
          continue;
        }
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          await deleteTemporaryFile(entity.path);
        }
      }
    } on FileSystemException catch (e) {
      DebugLogService.instance.logError(
        LogCategory.rehearsal,
        'Could not clear old rehearsal captures',
        e,
      );
    }
  }
}

/// A session's takes, sorted by what saving them would do.
class SaveTakesPlan {
  SaveTakesPlan(
    Iterable<RehearsalTake> takes, {
    required bool Function(String lineId) hasRecording,
  }) : this._([for (final take in takes) (take, hasRecording(take.lineId))]);

  SaveTakesPlan._(List<(RehearsalTake, bool)> takes)
    : newMatched = [
        for (final (take, recorded) in takes)
          if (!recorded && take.matched) take,
      ],
      newUnmatched = [
        for (final (take, recorded) in takes)
          if (!recorded && !take.matched) take,
      ],
      replacing = [
        for (final (take, recorded) in takes)
          if (recorded) take,
      ];

  /// No recording yet and the words matched: saved by default.
  final List<RehearsalTake> newMatched;

  /// No recording yet, but the words did not match or were not checked.
  final List<RehearsalTake> newUnmatched;

  /// The line already has a recording.
  final List<RehearsalTake> replacing;

  bool get isEmpty =>
      newMatched.isEmpty && newUnmatched.isEmpty && replacing.isEmpty;

  List<RehearsalTake> choose({
    required bool includeUnmatched,
    required bool replaceExisting,
  }) => [
    ...newMatched,
    if (includeUnmatched) ...newUnmatched,
    if (replaceExisting) ...replacing,
  ];
}

/// Turns takes into recordings. Holds no widget or `ref`, so a save that has
/// started finishes even if the actor leaves the screen.
class RehearsalTakeSaver {
  const RehearsalTakeSaver({
    required this.character,
    required this.previousRecording,
    required this.saveRow,
    required this.enqueueUpload,
    required this.isFileInUse,
  });

  final String character;
  final Recording? Function(String lineId) previousRecording;

  /// Completes once the recording is in the database.
  final Future<void> Function(Recording recording) saveRow;
  final void Function(Recording recording) enqueueUpload;

  /// Whether anything besides the row being replaced still needs this file.
  final bool Function(String path) isFileInUse;

  /// Saves [takes] and returns those that could not be saved. Their
  /// temporary files are kept, so the actor can try again.
  Future<List<RehearsalTake>> save(List<RehearsalTake> takes) async {
    final failed = <RehearsalTake>[];
    for (final take in takes) {
      try {
        await _saveOne(take);
      } catch (e, stack) {
        DebugLogService.instance.logError(
          LogCategory.rehearsal,
          'Could not save the take for line ${take.lineId}',
          e,
          stack,
        );
        failed.add(take);
      }
    }
    return failed;
  }

  Future<void> _saveOne(RehearsalTake take) async {
    final directory = await RecordingPaths.directory();
    final destination = p.join(
      directory.path,
      RecordingPaths.takeFileName(take.lineId),
    );
    final previous = previousRecording(take.lineId);
    final recording = Recording(
      id: const Uuid().v4(),
      scriptLineId: take.lineId,
      character: character,
      localPath: destination,
      durationMs: take.durationMs,
      recordedAt: DateTime.now(),
    );
    try {
      await File(take.path).copy(destination);
      await saveRow(recording);
    } catch (_) {
      await RehearsalTake.deleteTemporaryFile(destination);
      rethrow;
    }

    // Asked before the new upload is queued: that drops the old take's job
    // from the queue, even while its file is still being sent.
    final canDeletePrevious =
        previous != null &&
        p.equals(p.dirname(previous.localPath), directory.path) &&
        !isFileInUse(previous.localPath);
    enqueueUpload(recording);
    await take.deleteFile();
    if (canDeletePrevious) {
      await RehearsalTake.deleteTemporaryFile(previous.localPath);
    }
  }
}
