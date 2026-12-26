import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart'
    show
        AppLifecycleState,
        SnackBar,
        Text,
        WidgetsBinding,
        WidgetsBindingObserver;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/toast.dart';
import '../data/database/app_database.dart' show ProductionCloudCreateRow;
import '../data/models/production_models.dart';
import '../data/models/script_line_matching.dart';
import '../data/models/script_models.dart';
import '../data/models/script_sync_models.dart';
import '../data/repositories/production_repository.dart';
import '../data/repositories/script_backup.dart';
import '../data/services/debug_log_service.dart';
import '../data/services/demo_production_service.dart';
import '../data/services/supabase_service.dart';
import '../data/services/sync_queue.dart';
import '../data/services/voice_config_service.dart';
import '../features/script_editor/script_sync_issue_dialog.dart';
import '../main.dart';
import 'production_providers.dart';

/// The cloud calls the saver needs, so tests can stand in for the server.
abstract interface class ScriptCloud {
  /// Null while signed out or before the client is ready.
  String? get userId;
  bool get canRemoveRecordedLines;

  Future<({String? revision, int lineCount})?> fetchHead(String productionId);
  Future<CloudScript> fetchScript(String productionId);
  Future<Set<String>> fetchRecordedLineIds(String productionId);

  Future<String> saveScript({
    required String productionId,
    required List<Map<String, dynamic>> lines,
    required List<Map<String, dynamic>> scenes,
    String? baseRevision,
    List<String> removeRecorded,
  });

  Future<String> saveScriptChanges({
    required String productionId,
    required String baseRevision,
    required List<Map<String, dynamic>> upserts,
    required List<String> deletedIds,
    required List<Map<String, dynamic>> scenes,
    required int lineCount,
    List<String> removeRecorded,
  });
}

class _SupabaseScriptCloud implements ScriptCloud {
  SupabaseService get _supabase => SupabaseService.instance;

  @override
  String? get userId =>
      _supabase.isInitialized ? _supabase.currentUser?.id : null;

  @override
  bool get canRemoveRecordedLines => _supabase.canRemoveRecordedLines;

  @override
  Future<({String? revision, int lineCount})?> fetchHead(String productionId) =>
      _supabase.fetchScriptHead(productionId);

  @override
  Future<CloudScript> fetchScript(String productionId) =>
      _supabase.fetchScript(productionId);

  @override
  Future<Set<String>> fetchRecordedLineIds(String productionId) async => {
    for (final row in await _supabase.fetchRecordingProgress(productionId))
      row['line_id'] as String,
  };

  @override
  Future<String> saveScript({
    required String productionId,
    required List<Map<String, dynamic>> lines,
    required List<Map<String, dynamic>> scenes,
    String? baseRevision,
    List<String> removeRecorded = const [],
  }) => _supabase.saveScript(
    productionId: productionId,
    lines: lines,
    scenes: scenes,
    baseRevision: baseRevision,
    removeRecorded: removeRecorded,
  );

  @override
  Future<String> saveScriptChanges({
    required String productionId,
    required String baseRevision,
    required List<Map<String, dynamic>> upserts,
    required List<String> deletedIds,
    required List<Map<String, dynamic>> scenes,
    required int lineCount,
    List<String> removeRecorded = const [],
  }) => _supabase.saveScriptChanges(
    productionId: productionId,
    baseRevision: baseRevision,
    upserts: upserts,
    deletedIds: deletedIds,
    scenes: scenes,
    lineCount: lineCount,
    removeRecorded: removeRecorded,
  );
}

final scriptCloudProvider = Provider<ScriptCloud>(
  (ref) => _SupabaseScriptCloud(),
);

/// Asks the organizer what to do. Null when it cannot ask right now.
typedef ScriptIssuePresenter =
    Future<ScriptSyncDecision>? Function(ScriptSyncIssue issue);

final scriptIssuePresenterProvider = Provider<ScriptIssuePresenter>(
  (ref) => showScriptSyncIssueDialog,
);

/// Whether a scene or a take is going on, so that line ids have to stay.
final isRehearsingOrRecordingProvider = Provider<bool Function()>(
  (ref) => isRehearsingOrRecording,
);

final syncQueueProvider = Provider<SyncQueue>((ref) => SyncQueue.instance);

/// Lives as long as the app: script edits must outlast the screen, the
/// production and the account they were made in.
final scriptSaverProvider = Provider<ScriptSaver>((ref) {
  final saver = ScriptSaver(ref);
  WidgetsBinding.instance.addObserver(saver);
  ref.onDispose(() {
    WidgetsBinding.instance.removeObserver(saver);
    saver.dispose();
  });
  return saver;
});

/// Why the script could not be sent or loaded, in words for the user.
class ScriptCloudException implements Exception {
  const ScriptCloudException(this.message);
  final String message;

  @override
  String toString() => message;
}

class _Edit {
  _Edit({
    required this.production,
    required this.script,
    required this.account,
    required this.repository,
  });

  final Production production;
  final ParsedScript script;

  /// Who has to push this edit; null when it stays on this device.
  final String? account;
  final ProductionRepository repository;

  /// [script] with the line ids it had before, once they are known.
  ParsedScript? withKnownIds;
}

/// Saves script edits on this device and sends them to the cast.
///
/// An edit is captured with its production when it is made. The local save and
/// the note that the cloud needs it are one transaction, so an edit survives
/// the app being closed at any point. Pushes say which cloud version they
/// started from; when the cloud has moved on, nothing is overwritten and the
/// organizer decides.
class ScriptSaver with WidgetsBindingObserver {
  ScriptSaver(this._ref) {
    // On the container: listeners of a provider nobody watches are paused.
    _subscriptions
      ..add(
        _ref.container.listen<Production?>(currentProductionProvider, (
          previous,
          next,
        ) {
          if (previous?.id == next?.id) return;
          unawaited(flush());
          if (next == null) return;
          _accountFor(next.id);
          _reopened(next.id);
        }),
      )
      ..add(
        _ref.container.listen<ParsedScript?>(currentScriptProvider, (
          previous,
          next,
        ) {
          if (previous == null && next != null) unawaited(_checkOpened());
        }),
      );
  }

  static const _pushDelay = Duration(seconds: 3);
  static const _retryDelays = [
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 10),
  ];

  final Ref _ref;
  ScriptCloud get _cloud => _ref.read(scriptCloudProvider);
  SyncQueue get _queue => _ref.read(syncQueueProvider);
  DebugLogService get _log => DebugLogService.instance;

  final List<ProviderSubscription<Object?>> _subscriptions = [];
  final Map<String, _Edit> _pending = {};
  Timer? _saveTimer;
  Timer? _pushTimer;
  Timer? _retryTimer;
  Timer? _presentTimer;
  int _failedDrains = 0;
  bool _disposed = false;

  Future<void> _localChain = Future.value();
  Future<void> _pushChain = Future.value();
  StreamSubscription<List<ConnectivityResult>>? _connectivity;

  final Map<String, ScriptSyncIssue> _issues = {};
  final Set<String> _decideLater = {};
  final Set<String> _announced = {};
  final Set<String> _failureShown = {};
  final Set<String> _checked = {};

  /// Who last worked on a production. A session can end (expired, revoked)
  /// while the script is open; the edits still belong to that account.
  final Map<String, String> _lastAccount = {};

  /// Edits that could not be stored yet, and that the user was told about.
  final Set<String> _refused = {};

  /// Lines whose recordings the organizer agreed to delete. The server names
  /// only some lines at a time, so the answers add up until a push succeeds.
  final Map<String, Set<String>> _removalsConfirmed = {};
  bool _presenting = false;

  // ── Local saves ───────────────────────────────────────

  /// Save [script] as [production]'s soon. Rapid edits are saved together.
  void schedule(Production production, ParsedScript script, Duration delay) {
    _capture(production, script);
    _saveTimer?.cancel();
    _saveTimer = Timer(delay, () => unawaited(_savePendingAndPushSoon()));
  }

  String _accountFor(String productionId) {
    final signedIn =
        _cloud.userId ??
        _ref.read(productionRepositoryProvider).accountNamespace;
    if (signedIn == guestAccountNamespace) {
      return _lastAccount[productionId] ?? guestAccountNamespace;
    }
    return _lastAccount[productionId] = signedIn;
  }

  _Edit _capture(Production production, ParsedScript script) {
    final repository = _ref.read(productionRepositoryProvider);
    final organizer = production.organizerId;
    final me = _accountFor(production.id);
    final isMine =
        organizer == me &&
        organizer != guestAccountNamespace &&
        production.id != DemoProductionService.productionId;
    return _pending[production.id] = _Edit(
      production: production,
      script: script,
      account: isMine ? organizer : null,
      repository: repository,
    );
  }

  Future<void> _savePendingAndPushSoon() async {
    if (!await _savePending()) return;
    if (_disposed) return;
    _pushTimer?.cancel();
    _pushTimer = Timer(_pushDelay, () => unawaited(drain()));
  }

  /// Save everything that is waiting, then try to send it. Errors are shown
  /// to the user, not thrown.
  Future<void> flush() async {
    if (_pending.isEmpty && _pushTimer?.isActive != true) return;
    if (await _savePending()) await drain();
  }

  /// Returns whether everything was stored. What could not be stored stays
  /// pending and is tried again with the next save.
  Future<bool> _savePending() async {
    _saveTimer?.cancel();
    var saved = true;
    for (final id in _pending.keys.toList()) {
      try {
        await _saveLocally(id);
      } catch (error, stack) {
        saved = false;
        _log.logError(
          LogCategory.error,
          'Saving the script on this device failed',
          error,
          stack,
        );
        _toast(
          "Couldn't save your script changes. They're still on screen; check "
          'that your device has free space and try again.',
        );
      }
    }
    return saved;
  }

  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _localChain.then((_) => task());
    _localChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _saveLocally(String productionId) => _serial(() async {
    final edit = _pending[productionId];
    if (edit == null) return;
    final script = await _withKnownLineIds(edit);
    final stored = await edit.repository.saveEditedScript(
      productionId,
      script.lines,
      script.scenes,
      account: edit.account,
    );
    if (!stored) {
      // Keep the edit; it is tried again with every save.
      if (_refused.add(productionId)) {
        _toast(
          "Your script changes aren't saved yet. Another account on this "
          "device has changes to this script that aren't sent yet.",
        );
      }
      return;
    }
    _refused.remove(productionId);
    // An edit made while this one was being written is still to be saved.
    if (identical(_pending[productionId], edit)) _pending.remove(productionId);
    if (_issues[productionId] is RecordedLinesIssue) {
      _issues.remove(productionId); // the edit may have resolved it
    }
    _removalsConfirmed[productionId]?.removeAll(
      script.lines.map((line) => line.id),
    );
    _backUp(productionId, script.lines);
  });

  /// Apply [change] to [production]'s latest script and store the result now,
  /// after every edit made before it. It is sent soon. Throws, and puts the
  /// script back, when it could not be stored.
  Future<void> change(
    Production production,
    ParsedScript Function(ParsedScript script) change,
  ) async {
    final id = production.id;
    final repository = _ref.read(productionRepositoryProvider);
    final onScreen =
        _ref.read(currentProductionProvider)?.id == id &&
        _ref.read(currentScriptProvider) != null;
    final before = onScreen
        ? _ref.read(currentScriptProvider)!
        : _pending[id]?.script ??
              await _currentOrStored(repository, production);
    await _saveOrUndo(production, change(before), show: onScreen);
    if (_disposed) return;
    _pushTimer?.cancel();
    _pushTimer = Timer(_pushDelay, () => unawaited(drain()));
  }

  /// Store [script] now. Throws when that is not possible; the edit is then
  /// dropped and the screen shows what it did before. [show] puts the script on
  /// screen first, so an edit made meanwhile builds on it.
  Future<_Edit> _saveOrUndo(
    Production production,
    ParsedScript script, {
    required bool show,
  }) async {
    final id = production.id;
    final shown = _ref.read(currentScriptProvider.notifier);
    final before = shown.state;
    final earlier = _pending[id];
    if (show) shown.state = script;
    final edit = _capture(production, script);
    void undo() {
      if (identical(_pending[id], edit)) {
        earlier == null ? _pending.remove(id) : _pending[id] = earlier;
      }
      if (show &&
          (identical(shown.state, script) ||
              identical(shown.state, edit.withKnownIds))) {
        shown.state = before;
      }
    }

    try {
      await _saveLocally(id);
    } catch (_) {
      undo();
      rethrow;
    }
    if (_refused.contains(id)) {
      undo();
      throw StateError('Another account has unsent script edits');
    }
    return edit;
  }

  /// The edit of [productionId] that could not be stored yet, for the account
  /// that made it.
  ParsedScript? unsavedScript(String productionId) {
    final edit = _pending[productionId];
    final account = _ref.read(productionRepositoryProvider).accountNamespace;
    return edit != null &&
            (edit.account ?? edit.repository.accountNamespace) == account
        ? edit.script
        : null;
  }

  /// Importing a script again gives every line a new id, which would detach
  /// all recordings. Keep the ids of the lines that are still there.
  Future<ParsedScript> _withKnownLineIds(_Edit edit) async {
    final id = edit.production.id;
    final script = edit.script;
    if (script.lines.isEmpty) return script;
    if (await edit.repository.hasAnyScriptLine(
      id,
      script.lines.map((line) => line.id),
    )) {
      return script;
    }
    final stored = await edit.repository.getScriptLines(id);
    if (stored.isEmpty) return script;
    final lines = preserveLineIds(stored, script.lines);
    if (identical(lines, script.lines)) return script;
    final updated = edit.withKnownIds = _copyScript(script, lines: lines);
    if (identical(_pending[id], edit) &&
        _ref.read(currentProductionProvider)?.id == id &&
        identical(_ref.read(currentScriptProvider), script)) {
      _ref.read(currentScriptProvider.notifier).state = updated;
    }
    return updated;
  }

  // ── Second copy on disk ───────────────────────────────

  final Map<String, List<ScriptLine>> _backups = {};
  bool _backingUp = false;

  /// Keep a second copy outside the database. Never blocks or fails a save.
  void _backUp(String productionId, List<ScriptLine> lines) {
    _backups[productionId] = lines;
    if (_backingUp) return;
    _backingUp = true;
    unawaited(() async {
      try {
        while (_backups.isNotEmpty) {
          final id = _backups.keys.first;
          await ScriptBackup.write(id, _backups.remove(id)!);
        }
      } catch (error) {
        _log.logError(LogCategory.error, 'Script backup failed', error);
      } finally {
        _backingUp = false;
      }
    }());
  }

  // ── Scripts from the cloud ────────────────────────────

  static final _cloudVersions = Expando<CloudScript>();

  /// Remember that [lines] are exactly what the cloud returned.
  static List<ScriptLine> tagCloudLines(CloudScript cloud) {
    _cloudVersions[cloud.lines] = cloud;
    return cloud.lines;
  }

  static CloudScript? cloudVersionOf(List<ScriptLine> lines) =>
      _cloudVersions[lines];

  /// Whether [script] is what the cloud returned as [cloudLines], with the
  /// scenes and the details of every line.
  static bool isCloudVersion(ParsedScript script, List<ScriptLine> cloudLines) {
    final cloud =
        cloudVersionOf(cloudLines)?.content ??
        ScriptContent.of(cloudLines, const []);
    return ScriptContent.of(script.lines, script.scenes).isUnchangedIn(cloud);
  }

  /// Store a script without sending it to the cloud. A script that came from
  /// the cloud never replaces edits the user has not sent yet, unless the user
  /// already has it on screen (they chose it): this throws, so that it is not
  /// put on screen either. Returns false when another account on this device
  /// has unsent edits; the script can be shown but was not stored.
  Future<bool> storeWithoutPush(String productionId, ParsedScript script) {
    final cloud = cloudVersionOf(script.lines);
    final repository = _ref.read(productionRepositoryProvider);
    if (cloud == null) {
      return _serial(() async {
        final stored = await repository.saveEditedScript(
          productionId,
          script.lines,
          script.scenes,
          account: null,
        );
        if (stored) _backUp(productionId, script.lines);
        return stored;
      });
    }
    final chosen = identical(_ref.read(currentScriptProvider), script);
    if (chosen) {
      _pending.remove(productionId);
      _refused.remove(productionId);
    }
    return _serial(() async {
      final complete = await _withScanDetails(repository, productionId, script);
      if (chosen && identical(_ref.read(currentScriptProvider), script)) {
        _ref.read(currentScriptProvider.notifier).state = complete;
      }
      return _storeCloudVersion(
        repository,
        productionId,
        complete,
        cloud,
        overwriteEdits: chosen,
      );
    });
  }

  Future<ParsedScript> _withScanDetails(
    ProductionRepository repository,
    String productionId,
    ParsedScript script,
  ) async => _copyScript(
    script,
    lines: withScanDetails(
      script.lines,
      await repository.getScriptLines(productionId),
    ),
  );

  Future<bool> _storeCloudVersion(
    ProductionRepository repository,
    String productionId,
    ParsedScript script,
    CloudScript cloud, {
    required bool overwriteEdits,
  }) async {
    final me = _cloud.userId ?? repository.accountNamespace;
    if (!overwriteEdits &&
        (_pending.containsKey(productionId) ||
            (await repository.getScriptPush(productionId))?.account == me)) {
      throw const ScriptCloudException(
        'This device has changes to the script that your cast does not have '
        'yet, so it was not replaced.',
      );
    }
    final stored = await repository.saveSyncedScript(
      productionId,
      script.lines,
      script.scenes,
      account: me,
      revision: cloud.revision,
      content: cloud.content,
    );
    if (!stored) {
      _log.log(
        LogCategory.general,
        'Another account on this device has unsent edits to this script; '
        'the cloud version is shown but not stored',
      );
      return false;
    }
    _issues.remove(productionId);
    _backUp(productionId, script.lines);
    return true;
  }

  // ── Pushing ───────────────────────────────────────────

  /// Save [script] now and send it. Local failures throw; the result says how
  /// the cloud part went.
  Future<ScriptPersistResult> save(
    Production production,
    ParsedScript script, {
    bool askAgain = false,
  }) async {
    final edit = _capture(production, script);
    await _saveLocally(production.id);
    return _sendNow(edit, askAgain: askAgain);
  }

  /// [save] for an import into the open production. When it cannot be stored,
  /// this throws and the script from before stays. [onStored] runs once it is
  /// stored, before it is sent.
  Future<ScriptPersistResult> replace(
    Production production,
    ParsedScript script, {
    Future<void> Function()? onStored,
  }) async {
    final edit = await _saveOrUndo(production, script, show: true);
    await onStored?.call();
    return _sendNow(edit, askAgain: true);
  }

  Future<ScriptPersistResult> _sendNow(
    _Edit edit, {
    required bool askAgain,
  }) async {
    final production = edit.production;
    final account = edit.account;
    if (account == null || _cloud.userId != account) {
      return const ScriptPersistResult(ScriptPersistStatus.cloudSkipped);
    }
    if (askAgain) _reopened(production.id);
    final error = await _enqueuePush(production.id);
    if (error == null) {
      return const ScriptPersistResult(ScriptPersistStatus.cloudSynced);
    }
    return ScriptPersistResult(
      ScriptPersistStatus.cloudFailed,
      cloudError: error,
    );
  }

  /// An account signed in, or its session was restored at startup.
  void signedIn() {
    unawaited(drain());
    unawaited(_checkOpened());
  }

  /// Send every saved script the cloud does not have yet.
  Future<void> drain() async {
    final account = _cloud.userId;
    if (account == null || _disposed) return;
    _pushTimer?.cancel();
    _watchForChances();
    try {
      final rows = await _ref
          .read(productionRepositoryProvider)
          .getScriptPushes(account);
      var failed = false;
      for (final row in rows) {
        final error = await _enqueuePush(row.productionId);
        if (error == null || isDecision(error)) continue;
        failed = true;
        if (_failureShown.add(row.productionId)) {
          _toast(
            'Your script changes are saved on this device. '
            "We'll keep trying to send them to your cast.",
          );
        }
      }
      if (!failed) {
        _failedDrains = 0;
        _retryTimer?.cancel();
      }
    } catch (error, stack) {
      _log.logError(
        LogCategory.error,
        'Could not read which scripts still need sending',
        error,
        stack,
      );
      _scheduleRetry();
    }
  }

  static bool isDecision(Object error) =>
      error is ScriptConflictException || error is RecordedLinesException;

  void _scheduleRetry() {
    if (_disposed) return;
    _watchForChances();
    final index = _failedDrains.clamp(0, _retryDelays.length - 1);
    _failedDrains++;
    _retryTimer?.cancel();
    _retryTimer = Timer(_retryDelays[index], () => unawaited(drain()));
  }

  /// Try again when the network returns or a production reaches the cloud.
  void _watchForChances() {
    if (_connectivity != null) return;
    _connectivity = _ref.read(connectivityChangesProvider).listen((results) {
      if (results.every((result) => result == ConnectivityResult.none)) return;
      unawaited(drain());
    });
    _subscriptions.add(
      _ref.container.listen<Map<String, ProductionCloudCreateRow>>(
        productionCloudCreationProvider,
        (previous, next) {
          final created = previous?.keys.any((id) => !next.containsKey(id));
          if (created != true) return;
          // In this order: takes and invitations refer to the production, and
          // takes to its script lines.
          unawaited(() async {
            await drain();
            await _ref.read(pendingCastInvitationProvider.notifier).retryAll();
            _queue.retryNow();
          }());
        },
      ),
    );
  }

  /// Push one production after any push already running. Returns the error, or
  /// null when the cloud has everything.
  Future<Object?> _enqueuePush(String productionId) {
    final result = _pushChain.then((_) async {
      try {
        await _push(productionId);
        _failureShown.remove(productionId);
        return null;
      } catch (error, stack) {
        if (_disposed) return error;
        await _noteFailure(productionId, error, stack);
        if (!isDecision(error)) _scheduleRetry();
        return error;
      }
    });
    _pushChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _noteFailure(
    String productionId,
    Object error,
    StackTrace stack,
  ) async {
    _log.logError(
      LogCategory.network,
      'Script push failed; the local save remains durable',
      error,
      stack,
    );
    try {
      await _ref
          .read(productionRepositoryProvider)
          .markScriptPushFailed(productionId, error);
    } catch (error) {
      _log.logError(LogCategory.error, 'Script outbox update failed', error);
    }
  }

  Future<void> _push(
    String productionId, {
    List<String> removeRecorded = const [],
    bool idsTakenBack = false,
  }) async {
    final issue = _issues[productionId];
    if (issue is ScriptConflictIssue) {
      unawaited(_present());
      throw const ScriptConflictException();
    }

    final repository = _ref.read(productionRepositoryProvider);
    if (_ref.read(productionCloudCreationProvider).containsKey(productionId) &&
        !await _ref
            .read(productionCloudCreationProvider.notifier)
            .retry(productionId)) {
      throw const ScriptCloudException(
        'This production is not online yet. We will keep trying.',
      );
    }

    // Read together, so the version, the base and the content belong together.
    final (row, state, lines, scenes) = await _serial(
      () async => (
        await repository.getScriptPush(productionId),
        await repository.getScriptSyncState(productionId),
        await repository.getScriptLines(productionId),
        await repository.getScenes(productionId),
      ),
    );
    if (row == null) return;
    if (row.account != _cloud.userId) {
      throw const ScriptCloudException('Sign in to share the script.');
    }
    final local = ScriptContent.of(lines, scenes);

    Future<void> done(String? revision) => _serial(
      () => repository.markScriptPushed(
        productionId,
        version: row.version,
        revision: revision,
        content: local,
      ),
    );

    /// Whether the cloud holds something this device knows about, so pushing
    /// on top of it loses nobody's work.
    bool known(CloudScript cloud) =>
        cloud.lines.isEmpty ||
        (state?.content?.isUnchangedIn(cloud.content) ?? false) ||
        (state?.inFlight?.isUnchangedIn(cloud.content) ?? false);

    var base = state?.revision;
    var baseContent = state?.content;
    var needsCheck = base == null;
    if (!needsCheck && state?.inFlight != null) {
      // The reply to an earlier push was lost. If the cloud is still at our
      // base it never arrived.
      final head = await _cloud.fetchHead(productionId);
      needsCheck = head?.revision != base;
    }

    for (var attempt = 0; ; attempt++) {
      if (needsCheck) {
        final cloud = await _cloud.fetchScript(productionId);
        if (cloud.lines.isNotEmpty &&
            local.sameLines(cloud.content) &&
            local.scenes == cloud.content.scenes) {
          return done(cloud.revision);
        }
        if (!known(cloud) && !local.isUnchangedIn(cloud.content)) {
          _raise(
            ScriptConflictIssue(
              productionId: productionId,
              title: await _titleOf(repository, productionId),
              localLines: lines,
              cloud: cloud,
            ),
          );
          throw const ScriptConflictException();
        }
        base = cloud.revision;
        baseContent = cloud.content;
      } else if (local.sameLines(baseContent!) &&
          local.scenes == baseContent.scenes) {
        return done(base);
      }

      await _serial(
        () => repository.saveScriptSyncState(
          productionId,
          ScriptSyncState(
            revision: state?.revision,
            content: state?.content,
            inFlight: local,
          ),
        ),
      );
      try {
        final revision = await _send(
          productionId,
          lines: lines,
          scenes: scenes,
          local: local,
          base: base,
          baseContent: baseContent,
          removeRecorded: removeRecorded,
        );
        await done(revision);
        if (local.lines.keys.any(
          (id) => baseContent?.lines.containsKey(id) != true,
        )) {
          // Takes of new lines are refused until the line is there.
          _queue.retryNow();
        }
        return;
      } on ScriptConflictException {
        if (attempt >= 2) rethrow;
        needsCheck = true;
      } on RecordedLinesException catch (error) {
        await _serial(
          () => repository.saveScriptSyncState(
            productionId,
            ScriptSyncState(revision: state?.revision, content: state?.content),
          ),
        );
        if (!idsTakenBack && await _takeBackCloudIds(productionId)) {
          return _push(
            productionId,
            removeRecorded: removeRecorded,
            idsTakenBack: true,
          );
        }
        _raise(
          RecordedLinesIssue(
            productionId: productionId,
            title: await _titleOf(repository, productionId),
            lines: error.lines.isNotEmpty
                ? error.lines
                : await _findRecordedLines(productionId, local),
            canRemove: error.lines.isNotEmpty && _cloud.canRemoveRecordedLines,
            mayBeMore: error.lines.length >= RecordedLinesException.maxNamed,
          ),
        );
        rethrow;
      }
    }
  }

  /// A line can be in the script and still count as removed. When another file
  /// was imported in between, the import after it found nothing to match and
  /// gave every line a new id. Give the lines the cloud has as well their id
  /// from there. Returns whether there were any.
  Future<bool> _takeBackCloudIds(String productionId) async {
    final cloud = await _cloud.fetchScript(productionId);
    await _savePending();
    return _serial(() async {
      final repository = _ref.read(productionRepositoryProvider);
      final row = await repository.getScriptPush(productionId);
      if (row == null || row.account != _cloud.userId) return false;
      final lines = await repository.getScriptLines(productionId);
      final here = {for (final line in lines) line.id};
      final there = {for (final line in cloud.lines) line.id};
      // A take that was already made for a new line would lose its line.
      final takes = await repository.getRecordings(productionId);
      final missing = [
        for (final line in cloud.lines)
          if (!here.contains(line.id)) line,
      ];
      final unknown = [
        for (final line in lines)
          if (!there.contains(line.id) && !takes.containsKey(line.id)) line,
      ];
      final idFor = matchLineIds(
        missing,
        unknown,
        wholeScripts:
            missing.length == cloud.lines.length &&
            unknown.length == lines.length,
      );
      if (idFor.isEmpty) return false;
      if (_ref.read(isRehearsingOrRecordingProvider)()) {
        throw const ScriptCloudException(
          'The script is sent once the rehearsal or recording is over.',
        );
      }
      List<ScriptLine> withIds(List<ScriptLine> lines) => [
        for (final line in lines)
          idFor[line.id] == null ? line : line.copyWith(id: idFor[line.id]),
      ];

      if (!await repository.saveEditedScript(
        productionId,
        withIds(lines),
        await repository.getScenes(productionId),
        account: row.account,
      )) {
        return false;
      }
      final shown = _ref.read(currentScriptProvider);
      final taken = idFor.values.toSet();
      if (shown != null &&
          _ref.read(currentProductionProvider)?.id == productionId &&
          // Undone in the meantime; the next push looks again.
          !shown.lines.any((line) => taken.contains(line.id))) {
        _ref.read(currentScriptProvider.notifier).state = _copyScript(
          shown,
          lines: withIds(shown.lines),
        );
      }
      _backUp(productionId, withIds(lines));
      return true;
    });
  }

  Future<String> _send(
    String productionId, {
    required List<ScriptLine> lines,
    required List<ScriptScene> scenes,
    required ScriptContent local,
    required String? base,
    required ScriptContent? baseContent,
    required List<String> removeRecorded,
  }) async {
    final sceneRows = scriptScenesToCloudRows(productionId, scenes);
    if (base != null && baseContent != null) {
      final upserts = [
        for (final (i, line) in lines.indexed)
          if (baseContent.lines[line.id] != local.lines[line.id])
            scriptLineToCloudRow(productionId, line, i),
      ];
      final deleted = [
        for (final id in baseContent.lines.keys)
          if (!local.lines.containsKey(id)) id,
      ];
      if (upserts.length + deleted.length <= lines.length ~/ 2) {
        try {
          return await _cloud.saveScriptChanges(
            productionId: productionId,
            baseRevision: base,
            upserts: upserts,
            deletedIds: deleted,
            scenes: sceneRows,
            lineCount: lines.length,
            removeRecorded: removeRecorded,
          );
        } on ServerTooOldException {
          // send the whole script below
        } on ScriptChangesRejectedException {
          // send the whole script below
        }
      }
    }
    return _cloud.saveScript(
      productionId: productionId,
      lines: [
        for (final (i, line) in lines.indexed)
          scriptLineToCloudRow(productionId, line, i),
      ],
      scenes: sceneRows,
      baseRevision: base,
      removeRecorded: removeRecorded,
    );
  }

  /// Older servers refuse without saying which lines are recorded.
  Future<List<RecordedLine>> _findRecordedLines(
    String productionId,
    ScriptContent local,
  ) async {
    final cloud = await _cloud.fetchScript(productionId);
    final recorded = await _cloud.fetchRecordedLineIds(productionId);
    return [
      for (final line in cloud.lines)
        if (recorded.contains(line.id) && !local.lines.containsKey(line.id))
          RecordedLine(
            lineId: line.id,
            character: line.character,
            text: line.text,
          ),
    ];
  }

  Future<String> _titleOf(ProductionRepository repository, String id) async =>
      (await repository.getProduction(id))?.title ?? '';

  // ── Opening a production ──────────────────────────────

  /// The production that is open already was opened from Home once more.
  /// Look at the cloud again, and ask again what was put off.
  Future<void> reopened(String productionId) async {
    if (_ref.read(currentProductionProvider)?.id != productionId) return;
    // An edit of a moment ago has to be known when the two are compared.
    await _savePending();
    _reopened(productionId);
    await _checkOpened();
  }

  void _reopened(String productionId) {
    _decideLater.remove(productionId);
    _checked.remove(productionId);
  }

  /// The organizer's own copy can be behind (edited in the web editor or on
  /// another device) or ahead (a push that never arrived). Find out once each
  /// time the production is opened.
  Future<void> _checkOpened() async {
    final production = _ref.read(currentProductionProvider);
    final me = _cloud.userId;
    if (production == null ||
        me == null ||
        production.organizerId != me ||
        production.id == DemoProductionService.productionId ||
        !_checked.add(production.id)) {
      return;
    }
    final id = production.id;
    try {
      if (_issues.containsKey(id)) {
        unawaited(_present());
        return;
      }
      if (_ref.read(productionCloudCreationProvider).containsKey(id)) {
        await drain();
        return;
      }
      final repository = _ref.read(productionRepositoryProvider);
      final (row, state, local) = await _serial(
        () async => (
          await repository.getScriptPush(id),
          await repository.getScriptSyncState(id),
          ScriptContent.of(
            await repository.getScriptLines(id),
            await repository.getScenes(id),
          ),
        ),
      );
      if (local.lines.isEmpty) return;
      if (row != null) {
        await drain();
        return;
      }
      final head = await _cloud.fetchHead(id);
      if (head == null) return;
      final unedited =
          state?.content != null && local.sameLines(state!.content!);
      if (state?.revision != null && unedited) {
        if (head.revision == state.revision) return;
        // Changed elsewhere, untouched here: simply take the new version.
        await adoptCloudVersion(production, onlyIfUnedited: true);
        return;
      }
      // Edited here without a note in the outbox, or saved by a version that
      // kept none. The push compares both sides and asks when they differ.
      if (_pending.containsKey(id)) return;
      await _serial(() => repository.addScriptPush(id, me));
      await _enqueuePush(id);
    } catch (error, stack) {
      _checked.remove(id);
      _log.logError(
        LogCategory.network,
        'Could not compare the script with the cloud',
        error,
        stack,
      );
    }
  }

  /// Replace the local script with the cloud's. With [onlyIfUnedited] any
  /// unsent edit wins.
  Future<bool> adoptCloudVersion(
    Production production, {
    bool onlyIfUnedited = false,
  }) async {
    final id = production.id;
    final cloud = await _cloud.fetchScript(id);
    if (cloud.lines.isEmpty) return false;
    final received = scriptFromCloud(
      production.title,
      cloud,
      savedGenders: await VoiceConfigService.instance.getGenders(id),
    );
    final repository = _ref.read(productionRepositoryProvider);
    return _serial(() async {
      final script = await _withScanDetails(repository, id, received);
      if (onlyIfUnedited &&
          (_pending.containsKey(id) ||
              await repository.getScriptPush(id) != null)) {
        return false;
      }
      _pending.remove(id);
      _refused.remove(id);
      _removalsConfirmed.remove(id);
      // On screen first: an edit made while this is being written then builds
      // on the new version instead of undoing it.
      if (_ref.read(currentProductionProvider)?.id == id) {
        _ref.read(currentScriptProvider.notifier).state = script;
      }
      return _storeCloudVersion(
        repository,
        id,
        script,
        cloud,
        overwriteEdits: true,
      );
    });
  }

  // ── Decisions ─────────────────────────────────────────

  void _raise(ScriptSyncIssue issue) {
    _issues[issue.productionId] = issue;
    unawaited(_present());
  }

  Future<void> _present() async {
    if (_presenting || _disposed) return;
    final current = _ref.read(currentProductionProvider);
    for (final issue in _issues.values) {
      if (issue.productionId != current?.id &&
          _announced.add(issue.productionId)) {
        _toast(
          'Your changes to “${issue.title}” need a decision before your cast '
          'can see them. Open it to choose.',
        );
      }
    }
    final issue = _issues[current?.id];
    if (issue == null || _decideLater.contains(issue.productionId)) return;

    final asked = _ref.read(scriptIssuePresenterProvider)(issue);
    if (asked == null) {
      // Never interrupt a rehearsal or a recording; ask when it is over.
      _presentTimer?.cancel();
      _presentTimer = Timer(
        const Duration(seconds: 5),
        () => unawaited(_present()),
      );
      return;
    }
    _presenting = true;
    try {
      final decision = await asked;
      if (_disposed || _issues[issue.productionId] != issue) return;
      await _apply(issue, decision);
    } catch (error, stack) {
      _log.logError(
        LogCategory.error,
        'Resolving the script conflict failed',
        error,
        stack,
      );
      _decideLater.add(issue.productionId);
      _toast(
        "That didn't work. Nothing was changed. Check your connection and "
        'open the production again.',
      );
    } finally {
      _presenting = false;
    }
    // Something else may have come up while the dialog was open.
    if (!_disposed) unawaited(_present());
  }

  Future<void> _apply(
    ScriptSyncIssue issue,
    ScriptSyncDecision decision,
  ) async {
    final id = issue.productionId;
    final repository = _ref.read(productionRepositoryProvider);
    switch (decision) {
      case ScriptSyncDecision.later:
        _decideLater.add(id);

      case ScriptSyncDecision.keepMine:
        final cloud = (issue as ScriptConflictIssue).cloud;
        await _savePending();
        await _serial(
          () => repository.saveScriptSyncState(
            id,
            ScriptSyncState(revision: cloud.revision, content: cloud.content),
          ),
        );
        _issues.remove(id);
        await _enqueuePush(id);

      case ScriptSyncDecision.useCastVersion:
        final production = await repository.getProduction(id);
        if (production == null) return;
        if (!await adoptCloudVersion(production)) {
          throw StateError('The cast version could not be loaded');
        }

      case ScriptSyncDecision.restoreLines:
        final cloud = await _cloud.fetchScript(id);
        final wanted = {
          for (final line in (issue as RecordedLinesIssue).lines) line.lineId,
        };
        await _savePending();
        final production = await repository.getProduction(id);
        if (production == null) return;
        final script = await _currentOrStored(repository, production);
        final lines = restoreScriptLines(script.lines, cloud.lines, wanted);
        final restored = _copyScript(
          buildParsedScript(
            production.title,
            lines,
            savedGenders: await VoiceConfigService.instance.getGenders(id),
          ),
          scenes: ParsedScript.remapScenes(script.scenes, script.lines, lines),
        );
        _issues.remove(id);
        if (_ref.read(currentProductionProvider)?.id == id) {
          _ref.read(currentScriptProvider.notifier).state = restored;
        }
        await save(production, restored);

      case ScriptSyncDecision.removeLinesAndRecordings:
        final confirmed = _removalsConfirmed.putIfAbsent(id, () => {})
          ..addAll([
            for (final line in (issue as RecordedLinesIssue).lines) line.lineId,
          ]);
        final ids = confirmed.toList();
        _issues.remove(id);
        Object? failure;
        await (_pushChain = _pushChain.then((_) async {
          try {
            await _push(id, removeRecorded: ids);
          } catch (error, stack) {
            failure = error;
            await _noteFailure(id, error, stack);
          }
        }));
        if (failure == null) {
          _removalsConfirmed.remove(id);
          await _forgetOwnTakes(repository, id, ids);
        } else if (!isDecision(failure!)) {
          throw failure!;
        }
    }
  }

  Future<void> _forgetOwnTakes(
    ProductionRepository repository,
    String productionId,
    List<String> lineIds,
  ) async {
    final own = await repository.getRecordings(productionId);
    final isCurrent = _ref.read(currentProductionProvider)?.id == productionId;
    for (final lineId in lineIds) {
      final take = own[lineId];
      if (take == null) continue;
      await _queue.cancel(productionId, lineId);
      if (isCurrent) {
        await _ref.read(recordingsProvider.notifier).remove(lineId);
      }
      await repository.deleteRecording(take.id);
      try {
        final file = File(take.localPath);
        if (await file.exists()) await file.delete();
      } catch (error) {
        _log.logError(
          LogCategory.error,
          'A removed recording is still on disk',
          error,
        );
      }
    }
  }

  Future<ParsedScript> _currentOrStored(
    ProductionRepository repository,
    Production production,
  ) async {
    final current = _ref.read(currentScriptProvider);
    if (current != null &&
        _ref.read(currentProductionProvider)?.id == production.id) {
      return current;
    }
    return _copyScript(
      buildParsedScript(
        production.title,
        await repository.getScriptLines(production.id),
      ),
      scenes: await repository.getScenes(production.id),
    );
  }

  // ── Lifetime ──────────────────────────────────────────

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(drain());
      unawaited(_present());
    } else {
      // The system may end the app without another word.
      unawaited(flush());
    }
  }

  /// The production is being removed from this device; an edit still waiting
  /// would store its script again.
  void forgetProduction(String productionId) {
    _pending.remove(productionId);
    _refused.remove(productionId);
    _removalsConfirmed.remove(productionId);
    _issues.remove(productionId);
    _lastAccount.remove(productionId);
  }

  /// Store everything the leaving account still has in memory. The edits stay
  /// queued for that account; nobody else can send them.
  Future<void> prepareForSignOut() async {
    _pushTimer?.cancel();
    _retryTimer?.cancel();
    _presentTimer?.cancel();
    _issues.clear();
    _decideLater.clear();
    _announced.clear();
    _failureShown.clear();
    _checked.clear();
    _removalsConfirmed.clear();
    _lastAccount.clear();
    await _savePending();
    // Still refused: this account cannot send them, and stored later they
    // would undo the other account's changes.
    _pending.removeWhere((id, _) => _refused.remove(id));
  }

  void _toast(String message) {
    rootScaffoldMessengerKey.currentState?.showAutoToast(
      SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
    );
  }

  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _pushTimer?.cancel();
    _retryTimer?.cancel();
    _presentTimer?.cancel();
    for (final subscription in _subscriptions) {
      subscription.close();
    }
    unawaited(_connectivity?.cancel());
  }
}

ParsedScript _copyScript(
  ParsedScript script, {
  List<ScriptLine>? lines,
  List<ScriptScene>? scenes,
}) => ParsedScript(
  title: script.title,
  lines: lines ?? script.lines,
  characters: script.characters,
  scenes: scenes ?? script.scenes,
  rawText: script.rawText,
);

/// [local] with the [wanted] lines of [cloud] put back, each after the line it
/// followed there.
List<ScriptLine> restoreScriptLines(
  List<ScriptLine> local,
  List<ScriptLine> cloud,
  Set<String> wanted,
) {
  final result = [...local];
  final present = {for (final line in local) line.id};
  for (final (i, line) in cloud.indexed) {
    if (!wanted.contains(line.id) || !present.add(line.id)) continue;
    var at = 0;
    for (var j = i - 1; j >= 0; j--) {
      final before = result.indexWhere((l) => l.id == cloud[j].id);
      if (before < 0) continue;
      at = before + 1;
      break;
    }
    result.insert(at, line);
  }
  return result;
}
