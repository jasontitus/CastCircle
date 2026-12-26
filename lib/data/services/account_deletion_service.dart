import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthException, PostgrestException, SupabaseClient;

import 'debug_log_service.dart';
import 'supabase_service.dart';

/// A production the signed-in user organizes. Deleting their account deletes
/// it for the whole cast, so the confirmation screen names each one.
class OwnedProduction {
  const OwnedProduction({required this.id, required this.title});
  final String id;
  final String title;
}

/// Why an account was not deleted.
enum AccountDeletionFailure {
  /// No signed-in user, or Supabase never initialised.
  notSignedIn,

  /// The server refused. The deletion is one transaction, so nothing was
  /// deleted.
  rejected,

  /// The server could not be reached, or never answered. Whether the account
  /// still exists is not known — the request may have arrived.
  unconfirmed,
}

class AccountDeletionException implements Exception {
  const AccountDeletionException(this.failure, [this.detail]);

  final AccountDeletionFailure failure;
  final String? detail;

  String get userMessage => switch (failure) {
    AccountDeletionFailure.notSignedIn =>
      'You need to be signed in to delete your account.',
    AccountDeletionFailure.rejected =>
      "The server couldn't delete your account. Nothing was deleted.",
    AccountDeletionFailure.unconfirmed =>
      "CastCircle couldn't reach its server, so it can't tell whether your "
          'account was deleted. Check your connection and try again — '
          'trying again is safe.',
  };

  @override
  String toString() => 'AccountDeletionException(${failure.name}, $detail)';
}

/// The outcome of a deletion that went through.
class AccountDeletionResult {
  const AccountDeletionResult({required this.recordingsPending});

  /// Stored recordings this device could not confirm as removed. They are on
  /// the server's list (`deleted_account_objects`) and no longer belong to
  /// any account; zero means every file is confirmed gone.
  final int recordingsPending;
}

/// The server operations account deletion is built from. Separate from
/// [AccountDeletionService] so the ordering and retry rules can be tested
/// without Supabase.
abstract class AccountDeletionBackend {
  /// The signed-in user's id, or null.
  String? get userId;

  /// Productions the user organizes, straight from the server — a production
  /// created on another device is not in this device's database.
  Future<List<OwnedProduction>> ownedProductions();

  /// Delete the account in one server transaction and return the names of
  /// the stored recordings that now have to be removed. Safe to repeat: once
  /// the account is gone it returns whatever is still listed.
  Future<List<String>> deleteAccount();

  /// Remove stored recordings by name.
  Future<void> removeObjects(List<String> names);

  /// Tell the server the removal ran; returns the names still stored.
  Future<List<String>> confirmRemoved();

  /// Whether the signed-in user's account still exists on the server:
  /// false only when the server says the user is gone, null when it could
  /// not be asked.
  Future<bool?> accountExists();
}

/// Deletes the signed-in user's account and everything stored for it.
///
/// The server deletes the account, its productions and its rows in a single
/// transaction — that is the point of no return, and it either happens
/// completely or not at all. Recordings are files, which only the Storage
/// API can remove, so the server hands back their names and this class
/// removes them afterwards. A file it fails to remove is not lost track of:
/// the server keeps the name until the file is really gone.
///
/// (An earlier draft removed the files first. Review rejected it: any failure
/// after that left a live account with its cast's audio already destroyed.)
class AccountDeletionService {
  AccountDeletionService._()
    : _backendOverride = null,
      _retryDelay = const Duration(seconds: 2);

  @visibleForTesting
  AccountDeletionService.forTesting(
    AccountDeletionBackend backend, {
    Duration retryDelay = Duration.zero,
  }) : _backendOverride = backend,
       _retryDelay = retryDelay;

  /// The real Supabase-backed operations over an injected [client], so the
  /// wire contract (function names, response shapes, error mapping) is
  /// testable with a mock HTTP client.
  @visibleForTesting
  AccountDeletionService.forClient(
    SupabaseClient client, {
    String? userId,
    Duration retryDelay = Duration.zero,
  }) : _backendOverride = _SupabaseAccountDeletionBackend(
         client,
         userIdOverride: userId,
       ),
       _retryDelay = retryDelay;

  static final instance = AccountDeletionService._();

  /// How many times the delete request is sent before giving up on an
  /// unreachable server. Repeating it is safe (see [deleteAccount]).
  static const maxDeleteAttempts = 3;

  /// How many remove-then-confirm passes are made over the recordings.
  static const maxRemovalPasses = 2;

  /// Names per Storage API call.
  static const removeBatchSize = 100;

  static const _stepTimeout = Duration(seconds: 30);

  final AccountDeletionBackend? _backendOverride;
  final Duration _retryDelay;

  AccountDeletionBackend? get _backend {
    if (_backendOverride != null) return _backendOverride;
    final supabase = SupabaseService.instance;
    if (!supabase.isInitialized) return null;
    return _SupabaseAccountDeletionBackend(supabase.client);
  }

  DebugLogService get _dlog => DebugLogService.instance;

  /// The signed-in user's id, or null.
  String? get userId => _backend?.userId;

  /// What the confirmation screen must warn about. Throws
  /// [AccountDeletionException] when it can't be fetched: a warning that
  /// silently lists nothing would hide the productions about to be deleted.
  Future<List<OwnedProduction>> ownedProductions() async {
    final backend = _signedInBackend();
    try {
      return await backend.ownedProductions().timeout(_stepTimeout);
    } on PostgrestException catch (e) {
      throw AccountDeletionException(AccountDeletionFailure.rejected, e.code);
    } catch (e) {
      throw AccountDeletionException(
        AccountDeletionFailure.unconfirmed,
        '${e.runtimeType}',
      );
    }
  }

  /// Delete the account.
  ///
  /// Throws [AccountDeletionException] when the account was not deleted
  /// ([AccountDeletionFailure.rejected]) or when that could not be
  /// established ([AccountDeletionFailure.unconfirmed]). Returns once the
  /// server has confirmed the deletion; from then on nothing is thrown —
  /// recordings that could not be removed are reported in the result.
  Future<AccountDeletionResult> deleteAccount() async {
    final backend = _signedInBackend();
    final names = await _commit(backend);
    final pending = await _removeRecordings(backend, names);
    _dlog.log(
      LogCategory.network,
      'Account deleted recordings=${names.length} pending=$pending',
    );
    return AccountDeletionResult(recordingsPending: pending);
  }

  /// Whether the signed-in user's account still exists on the server. False
  /// only when the server says the user is gone; null when there is no
  /// session or the server could not be asked.
  Future<bool?> accountExists() async {
    final backend = _backend;
    if (backend == null || backend.userId == null) return null;
    try {
      return await backend.accountExists().timeout(_stepTimeout);
    } catch (e) {
      return null;
    }
  }

  /// For an account already known to be deleted (see [accountExists]):
  /// remove whatever recordings the server still lists for it. Never throws
  /// and never sends the delete request itself.
  Future<AccountDeletionResult> removeRemainingRecordings() async {
    final backend = _backend;
    if (backend == null || backend.userId == null) {
      return const AccountDeletionResult(recordingsPending: 0);
    }
    List<String> names;
    try {
      names = await backend.confirmRemoved().timeout(_stepTimeout);
    } catch (e) {
      _dlog.logError(
        LogCategory.network,
        'Could not list a deleted account\'s recordings '
        'type=${e.runtimeType}',
      );
      // How many remain is unknown; say "some" rather than "none".
      return const AccountDeletionResult(recordingsPending: 1);
    }
    final pending = await _removeRecordings(
      backend,
      names,
      fromConfirmation: true,
    );
    return AccountDeletionResult(recordingsPending: pending);
  }

  /// Send the delete request until the server answers. A request that got
  /// no answer may still have been carried out, so it is repeated rather
  /// than reported as a failure: the server answers a repeat of a completed
  /// deletion with the same success.
  ///
  /// "Nothing was deleted" ([AccountDeletionFailure.rejected]) is only ever
  /// said on a refusal that no unanswered attempt came before. After one,
  /// a refusal proves nothing — the earlier request may have deleted the
  /// account, and the refusal may be the server not recognising its token
  /// any more — so the server is asked directly.
  Future<List<String>> _commit(AccountDeletionBackend backend) async {
    String? lastDetail;
    var unanswered = false;
    for (var attempt = 1; attempt <= maxDeleteAttempts; attempt++) {
      if (attempt > 1) await Future<void>.delayed(_retryDelay);
      try {
        return await backend.deleteAccount().timeout(_stepTimeout);
      } on TimeoutException {
        lastDetail = 'timeout';
      } on PostgrestException catch (e) {
        if (!_mayHaveCommitted(e)) {
          // "status", not "code": the log's redaction blanks code= values.
          _dlog.logError(
            LogCategory.network,
            'Account deletion rejected status=${e.code} '
            'afterUnanswered=$unanswered',
          );
          if (!unanswered) {
            throw AccountDeletionException(
              AccountDeletionFailure.rejected,
              e.code,
            );
          }
          lastDetail = e.code;
          break;
        }
        lastDetail = e.code;
      } on StateError {
        // A 2xx answer this build can't read. The transaction has run.
        lastDetail = 'invalid response';
      } catch (e) {
        lastDetail = '${e.runtimeType}';
      }
      unanswered = true;
      _dlog.logError(
        LogCategory.network,
        'Account deletion got no usable answer attempt=$attempt '
        'detail=$lastDetail',
      );
    }

    // No answer to go on. Ask whether the account is still there.
    bool? exists;
    try {
      exists = await backend.accountExists().timeout(_stepTimeout);
    } catch (e) {
      exists = null;
    }
    if (exists == false) {
      _dlog.log(
        LogCategory.network,
        'Account deletion confirmed by asking: the account is gone',
      );
      try {
        return await backend.confirmRemoved().timeout(_stepTimeout);
      } catch (e) {
        // Deleted, but the list of files couldn't be fetched. One unknown
        // name stands in for "some": the caller reports recordings pending.
        return const [_unknownRecording];
      }
    }
    throw AccountDeletionException(
      AccountDeletionFailure.unconfirmed,
      lastDetail,
    );
  }

  /// Placeholder for "the server has files listed but wouldn't say which".
  static const _unknownRecording = '';

  /// Whether a server error leaves the outcome open. An HTTP 5xx can come
  /// from a gateway in front of a database that went on to commit; a
  /// cancelled, deadlocked or shut-down statement, or PostgREST losing its
  /// database connection, is worth sending again. Anything else is the
  /// database saying no, with the transaction rolled back.
  static bool _mayHaveCommitted(PostgrestException e) {
    final code = e.code ?? '';
    const retryable = {
      '57014', '57P01', '57P03', '53300', '40P01', '40001', //
      'PGRST000', 'PGRST001', 'PGRST002', 'PGRST003',
    };
    if (retryable.contains(code)) return true;
    return code.length == 3 && code.startsWith('5');
  }

  /// Remove [names] from storage and return how many the server still lists
  /// afterwards. Never throws: the account is already gone, and the server
  /// keeps the list.
  Future<int> _removeRecordings(
    AccountDeletionBackend backend,
    List<String> names, {
    bool fromConfirmation = false,
  }) async {
    var remaining = names;
    if (remaining.length == 1 && remaining.single == _unknownRecording) {
      return 1;
    }
    for (var pass = 1; pass <= maxRemovalPasses; pass++) {
      // Even with nothing listed, the server is asked once: its answer can
      // name a recording that was uploaded in the instant the account was
      // deleted and so missed the first list.
      if (remaining.isEmpty && (pass > 1 || fromConfirmation)) return 0;
      for (var i = 0; i < remaining.length; i += removeBatchSize) {
        final end = i + removeBatchSize > remaining.length
            ? remaining.length
            : i + removeBatchSize;
        try {
          await backend
              .removeObjects(remaining.sublist(i, end))
              .timeout(_stepTimeout);
        } catch (e) {
          _dlog.logError(
            LogCategory.network,
            'Removing deleted account recordings failed pass=$pass '
            'type=${e.runtimeType}',
          );
        }
      }
      try {
        remaining = await backend.confirmRemoved().timeout(_stepTimeout);
      } catch (e) {
        _dlog.logError(
          LogCategory.network,
          'Confirming deleted account recordings failed pass=$pass '
          'type=${e.runtimeType}',
        );
      }
    }
    if (remaining.isNotEmpty) {
      _dlog.logError(
        LogCategory.network,
        'Deleted account recordings still stored count=${remaining.length}',
      );
    }
    return remaining.length;
  }

  AccountDeletionBackend _signedInBackend() {
    final backend = _backend;
    if (backend == null || backend.userId == null) {
      throw const AccountDeletionException(AccountDeletionFailure.notSignedIn);
    }
    return backend;
  }
}

class _SupabaseAccountDeletionBackend implements AccountDeletionBackend {
  _SupabaseAccountDeletionBackend(this._client, {this.userIdOverride});

  final SupabaseClient _client;

  /// Tests only: a mock client has no session to read the id from.
  final String? userIdOverride;

  @override
  String? get userId => userIdOverride ?? _client.auth.currentUser?.id;

  @override
  Future<List<OwnedProduction>> ownedProductions() async {
    final uid = userId;
    if (uid == null) return const [];
    final rows = await _client
        .from('productions')
        .select('id, title')
        .eq('organizer_id', uid)
        .order('created_at');
    return [
      for (final row in rows)
        OwnedProduction(
          id: row['id'] as String,
          title: (row['title'] as String?) ?? '',
        ),
    ];
  }

  @override
  Future<List<String>> deleteAccount() async {
    final result = await _client.rpc('delete_my_account');
    if (result is! Map || result['deleted'] != true) {
      throw StateError('delete_my_account returned an invalid response.');
    }
    return _names(result['objects'], 'delete_my_account');
  }

  @override
  Future<void> removeObjects(List<String> names) async {
    if (names.isEmpty) return;
    // The result is deliberately not inspected: an object the server would
    // not remove comes back as "nothing removed", not an error. Whether the
    // recordings are really gone is complete_account_deletion's call.
    await _client.storage.from('recordings').remove(names);
  }

  @override
  Future<List<String>> confirmRemoved() async {
    final result = await _client.rpc('complete_account_deletion');
    if (result is! Map) {
      throw StateError(
        'complete_account_deletion returned an invalid response.',
      );
    }
    return _names(result['remaining'], 'complete_account_deletion');
  }

  @override
  Future<bool?> accountExists() async {
    try {
      await _client.auth.getUser();
      return true;
    } on AuthException catch (e) {
      // Only the server's explicit "no such user" counts. An expired or
      // revoked session also fails here and says nothing about the account.
      return e.code == 'user_not_found' ? false : null;
    } catch (_) {
      return null;
    }
  }

  static List<String> _names(Object? value, String source) {
    if (value is! List || value.any((name) => name is! String)) {
      throw StateError('$source returned an invalid list of recordings.');
    }
    return value.cast<String>();
  }
}
