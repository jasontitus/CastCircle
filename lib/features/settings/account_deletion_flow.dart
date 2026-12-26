import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app.dart';
import '../../data/repositories/production_repository.dart';
import '../../data/services/account_deletion_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/local_account_purge.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/sync_queue.dart';
import '../../main.dart';
import '../../providers/production_providers.dart';
import '../auth/auth_screen.dart';

/// SharedPreferences key holding the id of an account whose deletion was
/// started on this device and whose outcome has not been settled. Written
/// before the delete request, cleared when the server says no or once the
/// device has been cleaned up. If it is still there at the next launch,
/// [resumeInterruptedAccountDeletion] finds out what happened.
const accountDeletionMarkerKey = 'account_deletion_in_progress';

/// Clears this device after the server deleted [userId]'s account: ends the
/// local session, wipes in-memory account state, removes the account's
/// local productions, files and diagnostic log, and closes the auth gate.
///
/// Works from the [ProviderContainer] alone, because by the time the server
/// has answered, the screen that asked may be gone. Never throws. Returns
/// false when some local data could not be removed.
///
/// [syncQueue] and [documentsDirectory] default to the app's own; tests
/// pass isolated ones.
Future<bool> finalizeDeletedAccount(
  ProviderContainer container, {
  required String userId,
  SyncQueue? syncQueue,
  Future<Directory?> Function()? documentsDirectory,
}) async {
  final dlog = DebugLogService.instance;
  final preferences = container.read(sharedPreferencesProvider);
  final authState = container.read(authStateProvider.notifier);
  final authGate = container.read(authGatePassedProvider.notifier);
  final sessionEnded = container.read(sessionEndedProvider.notifier);
  // Bound to the deleted account by id, not to whatever namespace is active:
  // the sign-out below (and teardown) switch that to the guest namespace,
  // and the purge must not follow it there.
  final repository = ProductionRepository(
    container.read(databaseProvider),
    accountNamespace: userId,
  );
  var clean = true;

  // End the local session first, so nothing that teardown rebuilds retries
  // cloud work with a token for a user that no longer exists. The client
  // drops the stored session before it calls the server, and ignores the
  // server's "no such user".
  //
  // Marked as signing out on purpose: otherwise the app root reads the
  // signed-out event as the server ending the session, and tells the person
  // that everything on this device is still here.
  final supabase = SupabaseService.instance;
  if (supabase.isInitialized && supabase.currentUser?.id == userId) {
    final signingOut = container.read(signingOutProvider.notifier);
    signingOut.state = true;
    try {
      await supabase.signOut().timeout(const Duration(seconds: 10));
    } catch (e) {
      dlog.logError(
        LogCategory.error,
        'Sign-out after account deletion did not complete '
        'type=${e.runtimeType}',
      );
    } finally {
      signingOut.state = false;
    }
  }

  try {
    await teardownAccountState(container);
  } catch (error, stack) {
    clean = false;
    dlog.logError(
      LogCategory.error,
      'Account teardown after deletion did not fully complete',
      error,
      stack,
    );
  }

  Directory? documents;
  try {
    documents = await (documentsDirectory ?? _documentsDirectory)();
  } catch (_) {
    documents = null;
  }
  final purged = await purgeLocalAccountData(
    repository: repository,
    preferences: preferences,
    documents: documents,
    syncQueue: syncQueue ?? SyncQueue.instance,
  );
  if (!purged) clean = false;

  // The diagnostic log holds this account's production and user ids.
  try {
    await dlog.clear();
  } catch (_) {
    clean = false;
  }
  dlog.log(
    LogCategory.general,
    'Account deleted; local data cleared complete=$clean',
  );

  try {
    await preferences.remove('auth_skipped');
    await preferences.remove(accountDeletionMarkerKey);
  } catch (_) {
    clean = false;
  }

  authState.state = false;
  authGate.state = false;
  // The server may have ended the deleted account's session first. That is
  // not a sign-out to explain, and nothing "is still here".
  sessionEnded.state = false;
  return clean;
}

Future<Directory?> _documentsDirectory() => getApplicationDocumentsDirectory();

/// Before signing out: if a deletion of this account was never seen to finish
/// ("couldn't confirm"), ask the server now, while there is still a session to
/// ask with. True when the account turned out to be gone, in which case this
/// device has been cleared and is signed out already.
Future<bool> settleAccountDeletionBeforeSignOut(
  ProviderContainer container, {
  AccountDeletionService? service,
}) async {
  final pending = container
      .read(sharedPreferencesProvider)
      .getString(accountDeletionMarkerKey);
  final deletion = service ?? AccountDeletionService.instance;
  if (pending == null || pending != deletion.userId) return false;
  if (await deletion.accountExists() != false) return false;
  await deletion.removeRemainingRecordings();
  await finalizeDeletedAccount(container, userId: pending);
  return true;
}

/// What [resumeInterruptedAccountDeletion] found.
enum InterruptedDeletion {
  /// No deletion was pending.
  none,

  /// The account still exists; the earlier attempt never went through.
  notDeleted,

  /// The server couldn't be asked (offline, or no session for that
  /// account). Left pending.
  unknown,

  /// The account is gone and this device has now been cleaned up.
  finalized,
}

/// Settles a deletion whose outcome this device never learned — the app was
/// closed mid-way, or the server stopped answering. Call once at launch,
/// after Supabase has initialised and restored any session.
///
/// It never sends the delete request: that takes the user's confirmation.
/// It only finds out whether the earlier one landed, and if so finishes the
/// local cleanup that would otherwise never run. The device is cleared only
/// on the server's explicit word that the account is gone.
Future<InterruptedDeletion> resumeInterruptedAccountDeletion(
  ProviderContainer container, {
  AccountDeletionService? service,
  Future<bool> Function(ProviderContainer container, {required String userId})?
  finalize,
}) async {
  final preferences = container.read(sharedPreferencesProvider);
  final pendingUserId = preferences.getString(accountDeletionMarkerKey);
  if (pendingUserId == null || pendingUserId.isEmpty) {
    return InterruptedDeletion.none;
  }
  final deletion = service ?? AccountDeletionService.instance;
  final cleanUp = finalize ?? finalizeDeletedAccount;
  final dlog = DebugLogService.instance;

  final sessionUserId = deletion.userId;
  if (sessionUserId == null) {
    // No session to ask with. That is what a deleted account looks like
    // once its token has expired — and also what an expired, revoked or
    // not-yet-restored session of a perfectly live account looks like.
    // Local data is the only copy of anything not yet uploaded, so nothing
    // is removed on a guess: the marker waits for a session that can ask.
    return InterruptedDeletion.unknown;
  }
  if (sessionUserId != pendingUserId) {
    // Someone else is signed in. Their session can't answer for the other
    // account, and this is not their deletion to be told about.
    await preferences.remove(accountDeletionMarkerKey);
    dlog.log(
      LogCategory.general,
      'Pending account deletion abandoned: a different account is signed in',
    );
    return InterruptedDeletion.notDeleted;
  }

  final exists = await deletion.accountExists();
  if (exists == null) return InterruptedDeletion.unknown;
  if (exists) {
    await preferences.remove(accountDeletionMarkerKey);
    dlog.log(
      LogCategory.general,
      'Pending account deletion: the account still exists; nothing to do',
    );
    return InterruptedDeletion.notDeleted;
  }

  await deletion.removeRemainingRecordings();
  await cleanUp(container, userId: pendingUserId);
  return InterruptedDeletion.finalized;
}
