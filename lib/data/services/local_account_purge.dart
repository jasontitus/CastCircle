import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../repositories/production_repository.dart';
import 'debug_log_service.dart';
import 'recording_sync_service.dart';
import 'sync_queue.dart';

/// SharedPreferences keys kept per production (suffix: the production id).
const productionPreferenceKeyPrefixes = [
  'script_backup_',
  'rehearsal_character_',
  'character_genders_',
  'character_locales_',
  'voice_overrides_',
  'voice_overrides_quarantine_',
  'voice_preset_',
  'voice_cloud_sync_pending_',
];

/// Remove what a production keeps on this device OUTSIDE the database: its
/// per-production settings (including `script_backup_<id>`, a full copy of
/// the script), the imported PDF, and the cloned-voice cache.
///
/// The database rows and recording files are
/// [ProductionRepository.deleteProduction]'s job; this is everything that
/// call leaves behind. [documents] is the app's Documents directory; with
/// null (tests, or a platform without one) only the settings are removed.
///
/// Returns false when something could not be removed. Never throws.
Future<bool> removeProductionLocalExtras(
  String productionId, {
  required SharedPreferences preferences,
  Directory? documents,
}) async {
  var complete = true;
  for (final prefix in productionPreferenceKeyPrefixes) {
    try {
      await preferences.remove('$prefix$productionId');
    } catch (error, stack) {
      complete = false;
      DebugLogService.instance.logError(
        LogCategory.error,
        'Could not remove a production setting ($prefix)',
        error,
        stack,
      );
    }
  }

  // The id goes into a path; a database row is not a trusted source of one.
  if (documents == null || !RecordingSyncService.isSafePathId(productionId)) {
    return complete;
  }
  final leftovers = <FileSystemEntity>[
    File(p.join(documents.path, 'scripts', '$productionId.pdf')),
    File(p.join(documents.path, 'script_backups', '$productionId.json')),
    Directory(p.join(documents.path, 'voice_cache', productionId)),
  ];
  for (final entity in leftovers) {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } catch (error, stack) {
      complete = false;
      DebugLogService.instance.logError(
        LogCategory.error,
        'Could not remove a production file after deletion',
        error,
        stack,
      );
    }
  }
  return complete;
}

/// Remove this device's copies of a deleted account's data: every production
/// in [repository]'s account namespace — rows, recording files, queued
/// uploads, settings, imported PDFs, voice caches — and that account's
/// rehearsal history.
///
/// Called after the server has deleted the account, so it never throws —
/// there is nothing left to roll back to. Returns false when anything could
/// not be removed (including a recording file still on disk afterwards), so
/// the caller can say so instead of claiming a clean device.
///
/// A repository bound to the guest namespace is left alone: those
/// productions were never part of any account.
Future<bool> purgeLocalAccountData({
  required ProductionRepository repository,
  required SharedPreferences preferences,
  Directory? documents,
  SyncQueue? syncQueue,
}) async {
  final namespace = repository.accountNamespace;
  if (namespace == guestAccountNamespace) return true;

  var complete = true;
  void failed(String what, Object error, StackTrace stack) {
    complete = false;
    DebugLogService.instance.logError(LogCategory.error, what, error, stack);
  }

  try {
    for (final production in await repository.getAllProductions()) {
      final id = production.id;
      // A production this account ran is gone for everyone. One it only joined
      // lives on, perhaps for another account on this very device.
      final forEveryone =
          production.organizerId == namespace ||
          production.organizerId == 'local';

      // Before the rows go: a queued upload must not be picked up again.
      try {
        await syncQueue?.forgetProduction(
          id,
          onlyUser: forEveryone ? null : namespace,
        );
      } catch (error, stack) {
        failed(
          'Could not discard queued uploads after account deletion',
          error,
          stack,
        );
      }

      var gone = true;
      var recordingPaths = const <String>[];
      try {
        recordingPaths = [
          for (final recording in (await repository.getRecordings(id)).values)
            recording.localPath,
        ];
        gone = await repository.deleteProduction(id, forEveryone: forEveryone);
      } catch (error, stack) {
        failed(
          'Could not remove a local production after account deletion',
          error,
          stack,
        );
      }
      // deleteProduction logs and swallows a failed file delete; look for
      // ourselves rather than report a clean device with audio still on it.
      for (final path in recordingPaths) {
        try {
          if (path.isNotEmpty && await File(path).exists()) complete = false;
        } catch (error, stack) {
          failed('Could not check a deleted recording file', error, stack);
        }
      }
      if (gone &&
          !await removeProductionLocalExtras(
            id,
            preferences: preferences,
            documents: documents,
          )) {
        complete = false;
      }
    }
    if ((await repository.forgetAccount()).isNotEmpty) complete = false;

    // Copies of scripts made for the share sheet, named after their titles.
    if (documents != null) {
      final exports = Directory(p.join(documents.path, 'exports'));
      if (await exports.exists()) await exports.delete(recursive: true);
    }
    await preferences.remove('rehearsal_history:$namespace');
  } catch (error, stack) {
    failed('Could not clear local data after account deletion', error, stack);
  }
  return complete;
}
