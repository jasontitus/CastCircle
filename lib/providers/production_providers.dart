import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart' show SnackBar, Text;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../data/services/debug_log_service.dart';
import 'package:uuid/uuid.dart';

import '../data/database/app_database.dart'
    show PendingCastInvitationRow, ProductionCloudCreateRow;
import '../data/models/cast_member_model.dart';
import '../data/models/production_models.dart';
import '../data/models/script_models.dart';
import '../data/models/script_sync_models.dart';
import '../data/repositories/production_repository.dart';
import '../data/repositories/script_backup.dart';
import '../data/services/deep_link_service.dart';
import '../data/services/pending_join_store.dart';
import '../data/services/demo_production_service.dart';
import '../data/services/script_import_service.dart';
import '../data/services/script_parser.dart';
import '../data/services/voice_config_service.dart';
import '../data/services/analytics_service.dart';
import '../data/services/perf_service.dart';
import '../data/services/supabase_service.dart';
import '../data/services/sync_queue.dart' show SyncJob, SyncQueue;
import '../data/services/recording_sync_service.dart';
import '../main.dart';
import '../core/toast.dart';
import 'script_saver.dart';

/// Pending join data from a deep link. Consumed by the join screen. Starts
/// with the invite saved on this device; the app saves every change.
final pendingJoinProvider = StateProvider<PendingJoin?>(
  (ref) => PendingJoinStore(ref.read(sharedPreferencesProvider)).load(),
);

/// Provider for the character the user is rehearsing as.
final rehearsalCharacterProvider = StateProvider<String?>((ref) => null);

/// Provider for the selected scene to rehearse.
final selectedSceneProvider = StateProvider<ScriptScene?>((ref) => null);

/// Rehearsal mode: full scene readthrough vs cue-response practice vs full readthrough.
enum RehearsalMode { sceneReadthrough, cuePractice, readthrough }

final rehearsalModeProvider = StateProvider<RehearsalMode>(
  (ref) => RehearsalMode.sceneReadthrough,
);

/// When true, the actor's upcoming lines are hidden (blind rehearsal).
final hideMyLinesProvider = StateProvider<bool>((ref) => false);

/// The account namespace every local query is scoped to: the signed-in user
/// id, or '__guest__' when signed out. Guest rows are claimed into the user's
/// namespace by [setAccountIdentity] on sign-in.
final activeAccountNamespaceProvider = StateProvider<String>(
  (ref) => guestAccountNamespace,
);

int _identityGeneration = 0;

/// Rebind every repository query to [userId]'s account namespace.
///
/// Publishes the namespace FIRST so any production the user creates from here
/// on is attributed to them, then claims guest-namespace rows a prior guest
/// session (or the sign-in transition) left behind — organizer rows, joined
/// rows, and rows created signed-out (organizer_id='local'). The claim is
/// unconditional: a once-per-user gate left those rows permanently invisible.
Future<void> setAccountIdentity(WidgetRef ref, String? userId) async {
  final generation = ++_identityGeneration;
  final namespace = userId == null || userId.isEmpty
      ? guestAccountNamespace
      : userId;
  final notifier = ref.read(activeAccountNamespaceProvider.notifier);
  if (namespace == guestAccountNamespace) {
    if (generation == _identityGeneration && notifier.state != namespace) {
      notifier.state = namespace;
    }
    return;
  }

  final database = ref.read(databaseProvider);
  if (generation == _identityGeneration && notifier.state != namespace) {
    notifier.state = namespace;
  }
  if (generation != _identityGeneration) return;
  await database.claimLegacyProductions(namespace);
  if (generation != _identityGeneration) return;
  // The list may have been read before the claim gave it more productions.
  await ref.read(productionsProvider.notifier).reload();
  if (generation != _identityGeneration) return;
  if (ref.read(scriptCloudProvider).userId != userId) return;

  // Everything this account still has to send. Uploads were stopped when the
  // previous account signed out.
  _reportUploads(ref);
  ref.read(syncQueueProvider).start();
  ref.read(scriptSaverProvider).signedIn();
  unawaited(ref.read(productionCloudCreationProvider.notifier).retryAll());
  unawaited(ref.read(pendingCastInvitationProvider.notifier).retryAll());
}

/// Repository provider — bridges Drift DB with domain models.
final productionRepositoryProvider = Provider<ProductionRepository>((ref) {
  final db = ref.read(databaseProvider);
  final accountNamespace = ref.watch(activeAccountNamespaceProvider);
  return ProductionRepository(db, accountNamespace: accountNamespace);
});
final connectivityChangesProvider = Provider<Stream<List<ConnectivityResult>>>(
  (ref) => Connectivity().onConnectivityChanged,
);

/// Creates a production in the cloud and returns its row there. Null while
/// signed out.
final productionCreatorProvider =
    Provider<Future<Map<String, dynamic>> Function(Production)? Function()>(
      (ref) => () {
        final cloud = SupabaseService.instance;
        if (!cloud.isSignedIn) return null;
        return (production) => cloud.createProduction(
          title: production.title,
          id: production.id,
          joinCode: production.joinCode,
        );
      },
    );

final productionCloudCreationProvider =
    StateNotifierProvider<
      ProductionCloudCreationNotifier,
      Map<String, ProductionCloudCreateRow>
    >(
      // Watched, here and below: a notifier kept across an account change would
      // go on reading and writing the previous account's rows.
      (ref) {
        final repository = ref.watch(productionRepositoryProvider);
        final container = ref.container;
        return ProductionCloudCreationNotifier(
          repository,
          ref.read(connectivityChangesProvider),
          creator: ref.read(productionCreatorProvider),
          onJoinCodeChanged: (id, joinCode) =>
              _showJoinCode(container, id, joinCode),
          onCreated: _sendVoiceSettings,
          stopWork: (id) =>
              _stopWork(container, repository, id, forEveryone: true),
        );
      },
    );

/// The list of productions the user has.
final productionsProvider =
    StateNotifierProvider<ProductionsNotifier, List<Production>>((ref) {
      final repo = ref.watch(productionRepositoryProvider);
      final cloudCreates = ref.watch(productionCloudCreationProvider.notifier);
      final container = ref.container;
      return ProductionsNotifier(
        repo,
        cloudCreates,
        stopWork: (id, {required forEveryone}) =>
            _stopWork(container, repo, id, forEveryone: forEveryone),
      );
    });

/// Show the join code that the cloud chose for a production.
Future<void> _showJoinCode(
  ProviderContainer container,
  String productionId,
  String joinCode,
) {
  final open = container.read(currentProductionProvider.notifier);
  if (open.state case final production? when production.id == productionId) {
    open.state = production.copyWith(joinCode: joinCode);
  }
  return container.read(productionsProvider.notifier).reload();
}

/// Store and show a join code that was changed, here or on another device.
Future<void> adoptJoinCode(
  ProviderContainer container,
  String productionId,
  String joinCode,
) async {
  final repository = container.read(productionRepositoryProvider);
  final stored = await repository.getProduction(productionId);
  if (stored == null || stored.joinCode == joinCode) return;
  await repository.setJoinCode(productionId, joinCode);
  await _showJoinCode(container, productionId, joinCode);
}

/// Ask the server for the join code, which may have been changed on another
/// device or on the web page. Keeps the known one when that fails.
Future<void> refreshJoinCode(
  ProviderContainer container,
  String productionId,
) async {
  try {
    final repository = container.read(productionRepositoryProvider);
    final before = (await repository.getProduction(productionId))?.joinCode;
    final code = await SupabaseService.instance.fetchJoinCode(productionId);
    // Changed here in the meantime: the answer may be older than that.
    final now = (await repository.getProduction(productionId))?.joinCode;
    if (code == null || code.isEmpty || now != before) return;
    await adoptJoinCode(container, productionId, code);
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.network,
      'Join code refresh failed',
      error,
      stack,
    );
  }
}

/// Send the voice style and dialect chosen before the production was online.
/// When it fails, Voices offers to try again.
Future<void> _sendVoiceSettings(String productionId) async {
  try {
    final voices = VoiceConfigService.instance;
    final pending = await voices.getPendingVoiceCloudSync(productionId);
    if (pending == null) return;
    final supabase = SupabaseService.instance;
    final locale = pending.locale;
    await Future.wait([
      if (locale != null)
        supabase.saveLocale(productionId: productionId, locale: locale),
      supabase.saveVoicePreset(
        productionId: productionId,
        presetId: pending.presetId,
      ),
    ]);
    await voices.clearPendingVoiceCloudSyncIfMatches(
      productionId,
      presetId: pending.presetId,
      locale: locale,
    );
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.network,
      'Voice settings of a new production remain pending',
      error,
      stack,
    );
  }
}

/// End what still runs for a production before it is removed: its uploads would
/// find no file, and an edit would store its script again.
Future<void> _stopWork(
  ProviderContainer container,
  ProductionRepository repository,
  String productionId, {
  required bool forEveryone,
}) {
  container.read(scriptSaverProvider).forgetProduction(productionId);
  container.read(_uploadProblemsProvider).forget(productionId);
  return container
      .read(syncQueueProvider)
      .forgetProduction(
        productionId,
        onlyUser: forEveryone ? null : repository.accountNamespace,
      );
}

class ProductionsNotifier extends StateNotifier<List<Production>> {
  final ProductionRepository _repo;
  final ProductionCloudCreationNotifier _cloudCreates;

  /// Ends a production's uploads and edits.
  final Future<void> Function(String id, {required bool forEveryone})?
  _stopWork;

  ProductionsNotifier(
    this._repo,
    this._cloudCreates, {
    Future<void> Function(String id, {required bool forEveryone})? stopWork,
  }) : _stopWork = stopWork,
       super([]) {
    _cloudCreates.onProductionDeleted = (id) {
      if (!mounted) return;
      state = state.where((production) => production.id != id).toList();
    };
    unawaited(
      reload().catchError((Object error) {
        DebugLogService.instance.logError(
          LogCategory.error,
          'Loading the production list failed',
          error,
        );
      }),
    );
  }

  int _reads = 0;

  /// Read the list again. An older read that finishes late is ignored.
  Future<void> reload() async {
    final read = ++_reads;
    final productions = await _repo.getAllProductions();
    if (mounted && read == _reads) state = productions;
  }

  /// Save [productions] to Drift and reload once. Used by the cloud restore.
  Future<void> addAll(List<Production> productions) async {
    for (final production in productions) {
      await _repo.saveProduction(production);
    }
    await reload();
  }

  Future<void> add(Production production) async {
    final dlog = DebugLogService.instance;
    dlog.log(
      LogCategory.general,
      'ProductionsNotifier.add: saving local production; '
      'current_count=${state.length}',
    );
    await _repo.saveProduction(production);
    // Reload from DB to guarantee no duplicates (DB uses insertOrReplace).
    await reload();
    dlog.log(
      LogCategory.general,
      'ProductionsNotifier.add: after reload, state has ${state.length} items',
    );
  }

  /// Atomically save the optimistic local row and its durable cloud outbox
  /// entry before returning control to the UI.
  Future<void> addPendingCloudCreation(Production production) async {
    await _repo.saveProductionPendingCloudCreate(production);
    await reload();
    await _cloudCreates.reload();
    unawaited(_cloudCreates.retry(production.id));
  }

  Future<void> update(Production production) async {
    await _repo.saveProduction(production);
    if (!mounted) return;
    state = [
      for (final p in state)
        if (p.id == production.id) production else p,
    ];
  }

  /// Must complete before the caller deletes the cloud row. It blocks new
  /// create retries and joins any create already in flight.
  Future<void> prepareForDeletion(String id) => _cloudCreates.beginDeletion(id);

  Future<void> cancelPreparedDeletion(String id) =>
      _cloudCreates.cancelDeletion(id);

  /// Call immediately after the cloud delete commits, before fallible local
  /// cleanup, so an app restart cannot replay the create outbox.
  Future<void> cloudDeletionCommitted(String id) =>
      _cloudCreates.cloudDeletionCommitted(id);

  /// Remove a production from this device. [forEveryone] is false when the user
  /// only left it: other accounts on this device then keep their work in it.
  Future<void> remove(String id, {bool forEveryone = true}) async {
    await _cloudCreates.beginDeletion(id);
    await _stopWork?.call(id, forEveryone: forEveryone);
    await _repo.deleteProduction(id, forEveryone: forEveryone);
    _cloudCreates.completeDeletion(id);
    if (!mounted) return;
    state = state.where((p) => p.id != id).toList();
  }

  /// Wipe the in-memory list without touching persisted rows (sign-out).
  void clear() {
    state = const [];
  }
}

class ProductionCloudCreationNotifier
    extends StateNotifier<Map<String, ProductionCloudCreateRow>> {
  ProductionCloudCreationNotifier(
    this._repo,
    this._connectivityChanges, {
    required Future<Map<String, dynamic>> Function(Production)? Function()
    creator,
    Future<void> Function(String id, String joinCode)? onJoinCodeChanged,
    Future<void> Function(String id)? onCreated,
    Future<void> Function(String id)? stopWork,
  }) : _creator = creator,
       _onJoinCodeChanged = onJoinCodeChanged,
       _onCreated = onCreated,
       _stopWork = stopWork,
       super({}) {
    unawaited(_initialize());
  }

  final Future<Map<String, dynamic>> Function(Production)? Function() _creator;
  final Future<void> Function(String id, String joinCode)? _onJoinCodeChanged;
  final Future<void> Function(String id)? _onCreated;
  final Future<void> Function(String id)? _stopWork;

  final ProductionRepository _repo;
  final Stream<List<ConnectivityResult>> _connectivityChanges;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  bool _retrying = false;
  final Map<String, Future<bool>> _inFlight = {};
  final Set<String> _deleting = {};
  void Function(String productionId)? onProductionDeleted;

  Future<void> _initialize() async {
    await reload();
    await retryAll();
    if (!mounted) return; // disposed meanwhile; nobody would cancel it
    _connectivitySubscription = _connectivityChanges.listen((results) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(retryAll());
      }
    });
  }

  Future<void> reload() async {
    final rows = await _repo.getProductionCloudCreates();
    if (!mounted) return;
    state = {for (final row in rows) row.productionId: row};
  }

  Future<void> retryAll() async {
    if (!mounted || _retrying || !SupabaseService.instance.isSignedIn) return;
    _retrying = true;
    try {
      for (final productionId in state.keys.toList()) {
        if (!mounted) return;
        final row = state[productionId];
        if (row?.status == 'deleting') {
          if (!_deleting.contains(productionId)) {
            await _resumeDeletion(productionId);
          }
        } else {
          await retry(productionId);
        }
      }
    } finally {
      _retrying = false;
    }
  }

  Future<void> _resumeDeletion(String productionId) async {
    try {
      await SupabaseService.instance.deleteProductionEverywhere(productionId);
      await _stopWork?.call(productionId);
      await _repo.deleteProduction(productionId);
      if (!mounted) return;
      state = Map.from(state)..remove(productionId);
      onProductionDeleted?.call(productionId);
    } catch (error) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Pending production deletion will retry',
        error,
      );
    }
  }

  /// Returns true only after the server confirms the original id. It may have
  /// chosen another join code, when this one was taken.
  Future<bool> retry(String productionId) {
    if (_deleting.contains(productionId)) return Future.value(false);
    final active = _inFlight[productionId];
    if (active != null) return active;
    final retry = _retry(productionId);
    _inFlight[productionId] = retry;
    return retry.whenComplete(() {
      if (identical(_inFlight[productionId], retry)) {
        _inFlight.remove(productionId);
      }
    });
  }

  Future<void> beginDeletion(String productionId) async {
    _deleting.add(productionId);
    try {
      final active = _inFlight[productionId];
      if (active != null) await active;
      await _repo.markProductionCloudDeletionPending(productionId);
      await reload();
    } catch (_) {
      _deleting.remove(productionId);
      rethrow;
    }
  }

  Future<void> cloudDeletionCommitted(String productionId) async {
    await _repo.cancelProductionCloudCreate(productionId);
    if (mounted && state.containsKey(productionId)) {
      state = Map.from(state)..remove(productionId);
    }
  }

  void completeDeletion(String productionId) {
    _deleting.remove(productionId);
    if (mounted && state.containsKey(productionId)) {
      state = Map.from(state)..remove(productionId);
    }
  }

  Future<void> cancelDeletion(String productionId) async {
    if (!_deleting.remove(productionId)) return;
    await _repo.resumeProductionCloudCreate(productionId);
    await reload();
    if (mounted && state.containsKey(productionId)) {
      unawaited(retry(productionId));
    }
  }

  Future<bool> _retry(String productionId) async {
    if (!mounted || _deleting.contains(productionId)) return false;
    if (!state.containsKey(productionId)) return true;
    if (state[productionId]?.status == 'deleting') return false;
    final create = _creator();
    if (create == null) return false;
    final production = await _repo.getProduction(productionId);
    if (production == null) return false;
    try {
      final confirmed = await create(production);
      final joinCode = confirmed['join_code'];
      if (confirmed['id'] != production.id ||
          joinCode is! String ||
          joinCode.isEmpty) {
        throw StateError('Cloud create confirmed a different production');
      }
      if (joinCode != production.joinCode) {
        await _repo.setJoinCode(productionId, joinCode);
        if (mounted) await _onJoinCodeChanged?.call(productionId, joinCode);
      }
      await _repo.markProductionCloudCreateSynced(productionId);
      if (_onCreated case final onCreated?) unawaited(onCreated(productionId));
      if (!mounted) return true;
      state = Map.from(state)..remove(productionId);
      return true;
    } catch (error) {
      await _repo.markProductionCloudCreateFailed(productionId, error);
      await reload();
      DebugLogService.instance.logError(
        LogCategory.network,
        'Cloud production create remains pending',
        error,
      );
      return false;
    }
  }

  @override
  void dispose() {
    final subscription = _connectivitySubscription;
    if (subscription != null) unawaited(subscription.cancel());
    super.dispose();
  }
}

/// Currently selected production.
final currentProductionProvider = StateProvider<Production?>((ref) => null);

/// Parsed script for the current production.
final currentScriptProvider = StateProvider<ParsedScript?>((ref) => null);

/// Make [production] current with [script], or with no script. The only safe
/// way to switch: setting the production alone leaves the previous
/// production's script on screen, and an edit would then save it here.
void setCurrentProduction(
  WidgetRef ref,
  Production? production, {
  ParsedScript? script,
}) {
  ref.read(currentScriptProvider.notifier).state = script;
  ref.read(currentProductionProvider.notifier).state = production;
}

/// Turn a production made while signed out into a shared one owned by the
/// signed-in user. The cloud copy and its script follow from durable queues.
/// Returns the updated production.
Future<Production> shareLocalProduction(
  WidgetRef ref,
  Production production,
) async {
  final userId = ref.read(scriptCloudProvider).userId;
  final repository = ref.read(productionRepositoryProvider);
  final productions = ref.read(productionsProvider.notifier);
  final creations = ref.read(productionCloudCreationProvider.notifier);
  final invitations = ref.read(pendingCastInvitationProvider.notifier);
  final current = ref.read(currentProductionProvider.notifier);
  final saver = ref.read(scriptSaverProvider);
  final queue = ref.read(syncQueueProvider);

  if (production.id == DemoProductionService.productionId) {
    throw const ScriptCloudException(
      'The demo stays on this device. Create your own production to share it.',
    );
  }
  if (userId == null || repository.accountNamespace != userId) {
    throw const ScriptCloudException('Sign in to share this production.');
  }
  if (production.organizerId == userId) return production; // already shared
  if (production.organizerId != 'local') {
    throw const ScriptCloudException(
      'Only the organizer can share this production.',
    );
  }

  // What is stored is what gets shared.
  await saver.flush();
  final shared = production.copyWith(
    organizerId: userId,
    joinCode: production.joinCode ?? SupabaseService.generateJoinCode(),
  );
  // So far the choice of voices was a setting of this device. Always noted, so
  // that no older choice is sent instead.
  final voices = VoiceConfigService.instance;
  final preset = await voices.getPreset(
    production.id,
    locale: production.locale,
  );
  await voices.markVoiceCloudSyncPending(
    production.id,
    presetId: preset.id,
    locale: production.locale,
  );
  final open = await repository.getCastMembers(production.id);
  await repository.shareLocalProduction(shared, [
    for (final member in open)
      if (!member.hasJoined &&
          member.role != CastRole.organizer &&
          member.characterName.isNotEmpty)
        member,
  ]);
  if (current.state?.id == shared.id) current.state = shared;
  await productions.reload();
  await creations.reload();
  await invitations.reload();
  await _queueUnsentTakes(repository, queue, shared.id, userId);
  // The create goes first; the script, invitations and takes follow it.
  unawaited(saver.drain());
  unawaited(creations.retry(shared.id));
  return shared;
}

/// Takes made while the production was only on this device were never queued.
Future<void> _queueUnsentTakes(
  ProductionRepository repository,
  SyncQueue queue,
  String productionId,
  String account,
) async {
  try {
    for (final take in (await repository.getRecordings(productionId)).values) {
      if (take.remoteUrl != null) continue;
      await queue.enqueueMissing(
        account: account,
        productionId: productionId,
        take: take,
      );
    }
  } catch (error, stack) {
    // The production is shared all the same; the next sync finds them.
    DebugLogService.instance.logError(
      LogCategory.error,
      'Queueing the recordings of a shared production failed',
      error,
      stack,
    );
  }
}

/// Script import service.
final scriptImportServiceProvider = Provider<ScriptImportService>((ref) {
  return ScriptImportService();
});

/// All recordings for the current production, keyed by script line ID.
final recordingsProvider =
    StateNotifierProvider<RecordingsNotifier, Map<String, Recording>>((ref) {
      final repo = ref.watch(productionRepositoryProvider);
      final notifier = RecordingsNotifier(
        repo,
        currentProductionId: () => ref.read(currentProductionProvider)?.id,
        onRemoved: (productionId, lineId) => ref
            .read(_uploadProblemsProvider)
            .forget(productionId, lineId: lineId),
      );
      notifier._loadCurrent();
      return notifier;
    });

class RecordingsNotifier extends StateNotifier<Map<String, Recording>> {
  final ProductionRepository _repo;
  String? _productionId;

  final String? Function()? _currentProductionId;
  final void Function(String productionId, String lineId)? _onRemoved;

  RecordingsNotifier(
    this._repo, {
    String? Function()? currentProductionId,
    void Function(String productionId, String lineId)? onRemoved,
  }) : _currentProductionId = currentProductionId,
       _onRemoved = onRemoved,
       super({});

  /// Changes made while the rows were being read; they win over the read.
  int _changes = 0;

  /// The provider is rebuilt when the account changes, with a production open.
  void _loadCurrent() {
    final id = _currentProductionId?.call();
    if (id == null) return;
    unawaited(
      loadForProduction(id).catchError((Object error) {
        DebugLogService.instance.logError(
          LogCategory.error,
          'Loading recordings failed',
          error,
        );
      }),
    );
  }

  /// Load recordings for a given production from the database.
  Future<void> loadForProduction(String productionId) async {
    _productionId = productionId;
    while (true) {
      final changes = _changes;
      final recordings = await _repo.getRecordings(productionId);
      if (!mounted || _productionId != productionId) return;
      if (changes != _changes) continue;
      state = recordings;
      return;
    }
  }

  /// Save [recording] and show it. Throws when it could not be stored: a take
  /// that only exists in memory would be gone at the next start.
  Future<void> add(Recording recording) async {
    final productionId = _productionId ?? _currentProductionId?.call();
    if (productionId == null) {
      throw StateError('No production to save the recording in');
    }
    _changes++;
    await _repo.saveRecording(productionId, recording);
    _changes++;
    if (!mounted) return;
    if (_productionId != null && _productionId != productionId) return;
    state = {...state, recording.scriptLineId: recording};
  }

  /// Delete a take on this device. Returns its cloud URL, if it had one.
  Future<String?> remove(String scriptLineId) async {
    final recording = state[scriptLineId];
    // State first, synchronously: the recordings browser calls this from
    // Dismissible.onDismissed, and the row must leave the tree this frame
    // or Flutter throws "A dismissed Dismissible widget is still part of
    // the tree". The DB row follows; if that fails the row simply
    // reappears on the next load instead of dangling file-less.
    _changes++;
    state = Map.from(state)..remove(scriptLineId);
    if (recording == null) return null;
    if (_productionId case final id?) _onRemoved?.call(id, scriptLineId);
    final remoteUrl = await _repo.deleteRecording(recording.id);
    _changes++;
    return remoteUrl;
  }

  /// Drop a downloaded take from the in-memory map.
  void forget(String scriptLineId) {
    if (!state.containsKey(scriptLineId)) return;
    state = Map.from(state)..remove(scriptLineId);
  }

  /// Load recordings from a pre-built map (e.g. from recording sync cache).
  void loadFromMap(Map<String, Recording> recordings) {
    state = {...state, ...recordings};
  }

  /// Persist the remote URL after a successful cloud upload. Queue uploads
  /// carry the immutable recording id; [expectedRecordedAt] supports queues
  /// persisted by older app versions before that id was serialized.
  Future<void> markUploaded(
    String productionId,
    String scriptLineId,
    String remoteUrl, {
    String? expectedRecordingId,
    DateTime? expectedRecordedAt,
  }) async {
    final changed = await _repo.markRecordingUploaded(
      productionId,
      scriptLineId,
      remoteUrl,
      expectedRecordingId: expectedRecordingId,
      expectedRecordedAt: expectedRecordedAt,
    );
    if (!changed || !mounted) return;
    _changes++;
    final existing = state[scriptLineId];
    final identityMatches = expectedRecordingId != null
        ? existing?.id == expectedRecordingId
        : expectedRecordedAt == null ||
              existing?.recordedAt == expectedRecordedAt;
    if (existing != null && _productionId == productionId && identityMatches) {
      state = {
        ...state,
        scriptLineId: existing.copyWith(
          remoteUrl: remoteUrl,
          superseded: false,
        ),
      };
    }
  }

  /// The cast has a later take than this one, from another device.
  Future<void> markSuperseded(String scriptLineId, String recordingId) async {
    await _repo.markRecordingSuperseded(recordingId);
    if (!mounted) return;
    _changes++;
    final existing = state[scriptLineId];
    if (existing?.id != recordingId) return;
    state = {...state, scriptLineId: existing!.copyWith(superseded: true)};
  }

  void clear() {
    _productionId = null;
    state = {};
  }
}

/// Understudy recordings for the current production, keyed by script line ID.
/// These are recordings made by understudies and can be used as fallback
/// when the primary actor hasn't recorded a line.
final understudyRecordingsProvider =
    StateNotifierProvider<RecordingsNotifier, Map<String, Recording>>((ref) {
      // Only holds downloaded takes, never database rows, so it does not have
      // to follow the account.
      final repo = ref.read(productionRepositoryProvider);
      return RecordingsNotifier(repo);
    });

/// Character being recorded in the recording studio.
final recordingCharacterProvider = StateProvider<String?>((ref) => null);

final pendingCastInvitationProvider =
    StateNotifierProvider<
      PendingCastInvitationNotifier,
      List<PendingCastInvitationRow>
    >(
      (ref) => PendingCastInvitationNotifier(
        ref.watch(productionRepositoryProvider),
        ref.read(connectivityChangesProvider),
      ),
    );

/// Cast members for the current production, backed by Drift + Supabase sync.
final castMembersProvider =
    StateNotifierProvider<CastMembersNotifier, List<CastMemberModel>>((ref) {
      final repo = ref.watch(productionRepositoryProvider);
      final pending = ref.watch(pendingCastInvitationProvider.notifier);
      final notifier = CastMembersNotifier(repo, pending);
      final productionId = ref.read(currentProductionProvider)?.id;
      if (productionId != null) {
        unawaited(
          notifier.loadForProduction(productionId).catchError((Object error) {
            DebugLogService.instance.logError(
              LogCategory.error,
              'Loading the cast failed',
              error,
            );
          }),
        );
      }
      return notifier;
    });

class CastMembersNotifier extends StateNotifier<List<CastMemberModel>> {
  final ProductionRepository _repo;
  final PendingCastInvitationNotifier _pendingInvitations;
  String? _productionId;

  CastMembersNotifier(this._repo, this._pendingInvitations) : super([]);

  /// Load cast members from Drift for the given production.
  Future<void> loadForProduction(String productionId) async {
    _productionId = productionId;
    while (true) {
      final changes = _changes;
      final members = await _repo.getCastMembers(productionId);
      if (!mounted || _productionId != productionId) return;
      if (changes != _changes) continue;
      state = members;
      return;
    }
  }

  /// Changes made while the rows were being read; they win over the read.
  int _changes = 0;

  /// Add or update a cast member in Drift and state.
  Future<void> save(CastMemberModel member) async {
    await _repo.saveCastMember(member);
    _changes++;
    if (!mounted) return;
    final idx = state.indexWhere((m) => m.id == member.id);
    if (idx >= 0) {
      state = [
        for (int i = 0; i < state.length; i++)
          if (i == idx) member else state[i],
      ];
    } else {
      state = [...state, member];
    }
  }

  /// Invite one person. Durable like [savePendingInvitations]: it is sent
  /// again until the cloud has it.
  Future<void> saveInvitation(CastMemberModel member) =>
      savePendingInvitations([member]);

  /// Save a bulk setup as one transaction and emit one state change. Each
  /// member remains backed by an inspectable invitation outbox row until the
  /// cloud returns its canonical id.
  Future<void> savePendingInvitations(List<CastMemberModel> members) async {
    if (members.isEmpty) return;
    final productionIds = members.map((member) => member.productionId).toSet();
    if (productionIds.length != 1) {
      throw ArgumentError('Bulk invitations must belong to one production');
    }
    final productionId = productionIds.single;
    if (_productionId != null && _productionId != productionId) {
      throw StateError('Cast notifier is loaded for another production');
    }
    _productionId = productionId;
    await _repo.savePendingCastInvitations(members);
    _changes++;
    if (!mounted) return;
    final byId = {for (final member in state) member.id: member};
    for (final member in members) {
      byId[member.id] = member;
    }
    state = byId.values.toList();
    await _pendingInvitations.reload();
    unawaited(_pendingInvitations.retryAll());
  }

  Future<List<PendingCastInvitationRow>> pendingInvitations() =>
      _productionId == null
      ? Future.value(const [])
      : _repo.getPendingCastInvitations(productionId: _productionId);

  Future<void> markInvitationFailed(String localMemberId, Object error) =>
      _repo.markCastInvitationFailed(localMemberId, error);

  Future<void> reconcileInvitation(
    String localMemberId,
    CastMemberModel cloudMember,
  ) => reconcileInvitations([
    (localMemberId: localMemberId, cloudMember: cloudMember),
  ]);

  Future<void> reconcileInvitations(
    List<({String localMemberId, CastMemberModel cloudMember})> reconciliations,
  ) async {
    if (reconciliations.isEmpty) return;
    await _repo.reconcileCastInvitations(reconciliations);
    _changes++;
    if (!mounted) return;
    final replacedIds = {
      for (final item in reconciliations) item.localMemberId,
    };
    state = [
      for (final member in state)
        if (!replacedIds.contains(member.id)) member,
      for (final item in reconciliations) item.cloudMember,
    ];
  }

  /// Remove a cast member.
  Future<void> remove(String id) async {
    await _repo.deleteCastMember(id);
    _changes++;
    if (!mounted) return;
    state = state.where((m) => m.id != id).toList();
  }

  /// Get the primary actor for a character.
  CastMemberModel? primaryFor(String characterName) {
    try {
      return state.firstWhere(
        (m) => m.characterName == characterName && m.role == CastRole.primary,
      );
    } catch (_) {
      return null;
    }
  }

  /// Get the understudy for a character.
  CastMemberModel? understudyFor(String characterName) {
    try {
      return state.firstWhere(
        (m) =>
            m.characterName == characterName && m.role == CastRole.understudy,
      );
    } catch (_) {
      return null;
    }
  }

  void clear() {
    _productionId = null;
    state = [];
  }
}

typedef PendingInvitationSender =
    Future<({String localMemberId, CastMemberModel cloudMember})?> Function(
      PendingCastInvitationRow invitation,
    );

class PendingCastInvitationNotifier
    extends StateNotifier<List<PendingCastInvitationRow>> {
  PendingCastInvitationNotifier(
    this._repo,
    this._connectivityChanges, {
    PendingInvitationSender? sendInvitation,
    bool Function()? isSignedIn,
  }) : _sendInvitation = sendInvitation,
       _isSignedIn = isSignedIn,
       super([]) {
    unawaited(_initialize());
  }

  final ProductionRepository _repo;
  final Stream<List<ConnectivityResult>> _connectivityChanges;
  final PendingInvitationSender? _sendInvitation;
  final bool Function()? _isSignedIn;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Future<void>? _retryFuture;
  bool _retryRequested = false;
  Future<void> _initialize() async {
    await reload();
    await retryAll();
    if (!mounted) return; // disposed meanwhile; nobody would cancel it
    _connectivitySubscription = _connectivityChanges.listen((results) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(retryAll());
      }
    });
  }

  Future<void> reload() async {
    final rows = await _repo.getPendingCastInvitations();
    if (mounted) state = rows;
  }

  Future<void> retryAll() {
    final active = _retryFuture;
    if (active != null) {
      _retryRequested = true;
      return active;
    }
    if (!mounted || state.isEmpty || !_signedIn) return Future.value();

    _retryRequested = true;
    final drain = _drainRetryRequests();
    late final Future<void> owner;
    owner = drain.whenComplete(() async {
      // A caller can arrive after [drain] completes but before this completion
      // listener runs. Drain that tail request before releasing ownership.
      while (_retryRequested) {
        await _drainRetryRequests();
      }
      if (identical(_retryFuture, owner)) _retryFuture = null;
    });
    _retryFuture = owner;
    return owner;
  }

  bool get _signedIn =>
      _isSignedIn?.call() ?? SupabaseService.instance.isSignedIn;

  Future<void> _drainRetryRequests() async {
    while (_retryRequested) {
      _retryRequested = false;
      if (!mounted || state.isEmpty || !_signedIn) return;
      await _retryAllPending();
    }
  }

  Future<void> _retryAllPending() async {
    final successes = <({String localMemberId, CastMemberModel cloudMember})>[];
    final rows = state;
    for (var offset = 0; offset < rows.length; offset += 4) {
      final candidateEnd = offset + 4;
      final end = candidateEnd < rows.length ? candidateEnd : rows.length;
      final batch = rows.sublist(offset, end);
      final results = await Future.wait([
        for (final invitation in batch)
          _sendInvitation?.call(invitation) ?? _send(invitation),
      ]);
      for (final result in results) {
        if (result != null) successes.add(result);
      }
    }
    if (successes.isNotEmpty) {
      await _repo.reconcileCastInvitations(successes);
    }
    await reload();
  }

  bool isPending(String localMemberId) =>
      state.any((row) => row.localMemberId == localMemberId);

  Future<bool> retry(String localMemberId) async {
    final active = _retryFuture;
    if (active != null) {
      await active;
      return mounted && !state.any((row) => row.localMemberId == localMemberId);
    }
    final matches = state
        .where((row) => row.localMemberId == localMemberId)
        .toList();
    if (matches.isEmpty || !_signedIn) return false;
    final result =
        await (_sendInvitation?.call(matches.single) ?? _send(matches.single));
    if (result == null) {
      await reload();
      return false;
    }
    await _repo.reconcileCastInvitations([result]);
    await reload();
    return true;
  }

  Future<Map<String, dynamic>> _createInvitation(
    PendingCastInvitationRow invitation,
    CastRole role,
  ) async {
    final supabase = SupabaseService.instance;
    try {
      return await supabase.createCastInvitation(
        productionId: invitation.productionId,
        characterName: invitation.characterName,
        displayName: invitation.displayName,
        contactInfo: invitation.contactInfo,
        role: role.toSupabaseString(),
        id: invitation.localMemberId,
      );
    } catch (error) {
      if (!error.toString().contains('already in use')) rethrow;
      // An earlier attempt arrived, and the invitation has been accepted
      // since. Older servers then refuse the retry; the roster has the row.
      final roster = await supabase.fetchCastMembers(invitation.productionId);
      for (final row in roster) {
        if (row['id'] == invitation.localMemberId) {
          return {...row, 'production_id': invitation.productionId};
        }
      }
      rethrow;
    }
  }

  Future<({String localMemberId, CastMemberModel cloudMember})?> _send(
    PendingCastInvitationRow invitation,
  ) async {
    try {
      final role = CastRole.values.byName(invitation.role);
      final row = await _createInvitation(invitation, role);
      if (row['id'] != invitation.localMemberId ||
          row['production_id'] != invitation.productionId) {
        throw StateError('Cloud invitation confirmed a different identity');
      }
      return (
        localMemberId: invitation.localMemberId,
        cloudMember: CastMemberModel(
          id: row['id'] as String,
          productionId: row['production_id'] as String,
          userId: row['user_id'] as String?,
          characterName:
              row['character_name'] as String? ?? invitation.characterName,
          displayName: row['display_name'] as String? ?? invitation.displayName,
          contactInfo: row['contact_info'] as String?,
          role: CastRole.fromString(row['role'] as String? ?? invitation.role),
          invitedAt:
              DateTime.tryParse(row['invited_at'] as String? ?? '') ??
              invitation.createdAt,
          joinedAt: DateTime.tryParse(row['joined_at'] as String? ?? ''),
        ),
      );
    } catch (_, stack) {
      await _repo.markCastInvitationFailed(
        invitation.localMemberId,
        'retry_pending',
      );
      DebugLogService.instance.logError(
        LogCategory.network,
        'Cast invitation retry remains pending',
        null,
        stack,
      );
      return null;
    }
  }

  @override
  void dispose() {
    final subscription = _connectivitySubscription;
    if (subscription != null) unawaited(subscription.cancel());
    super.dispose();
  }
}

enum ScriptPersistStatus {
  nothingToSave,
  cloudSkipped,
  cloudSynced,
  cloudFailed,
}

class ScriptPersistResult {
  final ScriptPersistStatus status;
  final Object? cloudError;

  const ScriptPersistResult(this.status, {this.cloudError});

  bool get localSaved => status != ScriptPersistStatus.nothingToSave;
}

/// Persist the current script locally, then return a truthful cloud outcome.
/// Local persistence failures throw. Cloud failures are returned to the caller
/// so each UI operation can render exactly one result message.
///
/// An [imported] script takes the place of the current one, unless it cannot
/// be stored: then everything stays as it was.
Future<ScriptPersistResult> persistScript(
  WidgetRef ref, {
  ParsedScript? imported,
  Future<void> Function()? onStored,
}) async {
  final trace = PerfService.instance.startTrace('persist_script');
  try {
    final script = imported ?? ref.read(currentScriptProvider);
    final production = ref.read(currentProductionProvider);
    if (script == null || production == null) {
      return const ScriptPersistResult(ScriptPersistStatus.nothingToSave);
    }

    final saver = ref.read(scriptSaverProvider);
    final result = await (imported == null
        ? saver.save(production, script, askAgain: true)
        : saver.replace(production, script, onStored: onStored));
    switch (result.status) {
      case ScriptPersistStatus.cloudSynced:
        AnalyticsService.instance.logCloudSynced(direction: 'push');
      case ScriptPersistStatus.cloudSkipped:
        DebugLogService.instance.log(
          LogCategory.network,
          'Script cloud push skipped — not the organizer',
        );
      case ScriptPersistStatus.nothingToSave:
      case ScriptPersistStatus.cloudFailed:
        break;
    }
    return result;
  } finally {
    trace?.stop();
  }
}

// ── Script edit autosave ───────────────────────────────
//
// Editor screens (script/character/scene editors, gender toggles) only write
// currentScriptProvider, which is in-memory. Any screen that mutates the script
// calls scheduleScriptSave(); [ScriptSaver] stores the edit and sends it.

/// Persist the current script soon (debounced). Safe to call on every edit.
/// The script and its production are captured now, so leaving the screen or
/// opening another production cannot lose the edit or save it elsewhere.
void scheduleScriptSave(
  WidgetRef ref, {
  Duration delay = const Duration(milliseconds: 800),
}) {
  final script = ref.read(currentScriptProvider);
  final production = ref.read(currentProductionProvider);
  if (script == null || production == null) return;
  ref.read(scriptSaverProvider).schedule(production, script, delay);
}

/// Persist immediately (e.g. leaving an editor screen), skipping the debounce.
/// Completes when the edits are stored and one attempt to send them was made.
/// Never throws; problems are shown to the user.
Future<void> flushScriptSave(WidgetRef ref) {
  scheduleScriptSave(ref);
  return ref.read(scriptSaverProvider).flush();
}

/// Save [script] on this device WITHOUT pushing to the cloud. Use for scripts
/// that just came FROM the cloud (join, refresh) — pushing those back is at
/// best redundant and at worst racing the organizer.
///
/// Throws, and stores nothing, when that would overwrite edits that have not
/// been sent yet and [script] is not the one on screen. Returns false when
/// only another account's unsent edits kept it from being stored.
Future<bool> persistScriptLocally(
  WidgetRef ref,
  String productionId,
  ParsedScript script,
) => ref.read(scriptSaverProvider).storeWithoutPush(productionId, script);

/// Wire up recording sync for a production: persist remote URLs on upload,
/// subscribe to realtime so castmates' new recordings download as they arrive,
/// and run a full background sync (upload local, download others').
///
/// Safe to call whenever a production becomes current. It is invoked from the
/// production hub's init so it covers BOTH entry paths — opening a production
/// from the home screen AND joining one (the join screen uses `context.go`,
/// which disposes it, so it can't own the long-lived sync work itself).
bool shouldSyncRecordingsForProduction(String productionId) =>
    productionId != DemoProductionService.productionId;

int activateRecordingProduction(String? productionId) => productionId == null
    ? RecordingSyncService.instance.deactivateProduction()
    : RecordingSyncService.instance.activateProduction(productionId);

void _reportUploads(WidgetRef ref) {
  final queue = ref.read(syncQueueProvider);
  final problems = ref.read(_uploadProblemsProvider);
  queue
    // Persist remote URLs locally when queued uploads complete so recordings
    // aren't re-uploaded and sync status stays accurate.
    ..onUploaded = (job, url) {
      problems.uploaded(job);
      return ref
          .read(recordingsProvider.notifier)
          .markUploaded(
            job.productionId,
            job.lineId,
            url,
            expectedRecordingId: job.recordingId,
            expectedRecordedAt: job.recordedAt,
          );
    }
    // A recording that keeps failing must be loud, not just a debug-log line.
    ..onGaveUp = ((job, _) => problems.gaveUp(job, queue.unsentCount))
    ..onSuperseded = (job) async {
      if (job.recordingId case final take?) {
        await ref
            .read(recordingsProvider.notifier)
            .markSuperseded(job.lineId, take);
      }
      problems.superseded.add(job);
    }
    ..onFileMissing = problems.missing.add
    ..onRunEnded = problems.report;
}

final _uploadProblemsProvider = Provider((ref) {
  ref.watch(activeAccountNamespaceProvider); // each account starts anew
  return _UploadProblems();
});

/// Tells the actor about uploads that went wrong: one message with their
/// number, and none like it again until an upload has succeeded.
class _UploadProblems {
  final List<SyncJob> superseded = [];
  final List<SyncJob> missing = [];
  final Set<String> _told = {};

  void uploaded(SyncJob job) {
    _told.clear();
    forget(job.productionId, lineId: job.lineId);
  }

  /// What went wrong there no longer matters.
  void forget(String productionId, {String? lineId}) {
    for (final jobs in [superseded, missing]) {
      jobs.removeWhere(
        (job) =>
            job.productionId == productionId &&
            (lineId == null || job.lineId == lineId),
      );
    }
  }

  void gaveUp(SyncJob job, int unsent) => _tell(
    'gave up',
    unsent > 1
        ? '$unsent recordings could not be sent to your cast yet. They are '
              "saved on this device and we'll keep trying."
        : 'A ${job.characterName} recording could not be sent to your cast '
              "yet. It is saved on this device and we'll keep trying.",
  );

  void report() {
    if (superseded.isNotEmpty) {
      final told = _tell(
        'superseded',
        superseded.length > 1
            ? 'Your cast has newer recordings of yours for '
                  '${superseded.length} lines, made on another device, so the '
                  'ones on this device were not shared. To use one of these, '
                  'record the line again.'
            : 'Your cast has a newer ${superseded.single.characterName} '
                  'recording of yours, made on another device, so the one on '
                  'this device was not shared. To use this one, record the '
                  'line again.',
      );
      if (told) superseded.clear();
    }
    if (missing.isNotEmpty) {
      final told = _tell(
        'missing',
        missing.length > 1
            ? '${missing.length} recordings are missing from this device and '
                  'could not be sent to your cast. Please record those lines '
                  'again.'
            : 'A ${missing.single.characterName} recording is missing from '
                  'this device and could not be sent to your cast. Please '
                  'record that line again.',
      );
      if (told) missing.clear();
    }
  }

  bool _tell(String kind, String message) {
    final messenger = rootScaffoldMessengerKey.currentState;
    if (messenger == null || !_told.add(kind)) return false;
    messenger.showAutoToast(
      SnackBar(content: Text(message), duration: const Duration(seconds: 8)),
    );
    return true;
  }
}

/// Counts the wishes to sync the recordings of the open production once more.
/// The app root, which owns the sync, listens.
final recordingSyncRequestsProvider = StateProvider<int>((ref) => 0);

/// Completes when the sync has ended, with whether it reached everything.
Future<bool> launchRecordingSync(
  WidgetRef ref,
  String productionId,
  int runToken, {
  bool quiet = false,
}) async {
  bool isCurrent() => RecordingSyncService.instance.isProductionRunCurrent(
    productionId,
    runToken,
  );
  // The built-in demo is local-only and deliberately uses a readable,
  // non-UUID id. Sending it to Supabase produces a PostgreSQL UUID error and
  // a false connection warning during first-run model setup.
  if (!shouldSyncRecordingsForProduction(productionId)) {
    RecordingSyncService.instance.unsubscribe();
    return true;
  }
  final userId = SupabaseService.instance.currentUser?.id;
  final queue = ref.read(syncQueueProvider);

  _reportUploads(ref);

  RecordingSyncService.instance
    ..onRecordingReady = (lineId, path) {
      // Add just the recording that arrived — rebuilding the full cache map
      // stats every cached file per download, which during a big first sync
      // is O(n²) file stats plus n map copies.
      final rec = RecordingSyncService.instance.getCachedRecording(
        lineId,
        productionId: productionId,
      );
      if (rec != null) {
        ref.read(understudyRecordingsProvider.notifier).loadFromMap({
          lineId: rec,
        });
      }
    }
    ..onLocalUploaded = (lineId, url, recordingId) async {
      await ref
          .read(recordingsProvider.notifier)
          .markUploaded(
            productionId,
            lineId,
            url,
            expectedRecordingId: recordingId,
          );
    }
    ..upload = (take) async {
      if (userId == null) return;
      await queue.enqueueMissing(
        account: userId,
        productionId: productionId,
        take: take,
      );
    }
    ..onRecordingRemoved = (lineId) {
      if (isCurrent()) {
        ref.read(understudyRecordingsProvider.notifier).forget(lineId);
      }
    }
    ..characterForLine = _speakerLookup(ref)
    ..pendingCloudDeletes = queue.pendingCloudDeletes
    ..subscribe(productionId: productionId, myUserId: userId);

  // Full sync in the background — don't block. The caller (app.dart's
  // currentProductionProvider listener) awaits the Drift load before invoking
  // this, so recordingsProvider already holds this production's recordings —
  // no arbitrary sleep needed (a slow load used to make sync see an empty map
  // and re-download/skip-upload recordings it already had).
  var complete = true;
  try {
    // Surface recordings already downloaded to disk (previous runs) BEFORE
    // the network sync — so castmates' takes play even when offline.
    await RecordingSyncService.instance.hydrateCache();
    if (!isCurrent()) return false;
    final hydrated = RecordingSyncService.instance.getCachedRecordings(
      productionId,
    );
    if (hydrated.isNotEmpty) {
      ref.read(understudyRecordingsProvider.notifier).loadFromMap(hydrated);
    }

    final localRecordings = ref.read(recordingsProvider);

    final downloaded = await RecordingSyncService.instance.syncForProduction(
      productionId: productionId,
      localRecordings: localRecordings,
      myUserId: userId,
      quiet: quiet,
      onIncomplete: () => complete = false,
    );
    if (!isCurrent()) return false;

    if (downloaded > 0) {
      final cached = RecordingSyncService.instance.getCachedRecordings(
        productionId,
      );
      ref.read(understudyRecordingsProvider.notifier).loadFromMap(cached);
    }
    return complete;
  } catch (e) {
    // Fire-and-forget: an uncaught throw here would surface as an unhandled
    // zone error (crash in debug, bare Crashlytics noise in release) with no
    // sign that recording sync failed.
    DebugLogService.instance.logError(
      LogCategory.network,
      'Background recording sync failed',
      e,
    );
    return false;
  }
}

String? Function(String lineId) _speakerLookup(WidgetRef ref) {
  ParsedScript? indexed;
  var speakers = const <String, String>{};
  return (lineId) {
    final script = ref.read(currentScriptProvider);
    if (!identical(script, indexed)) {
      indexed = script;
      speakers = {
        for (final line in script?.lines ?? const <ScriptLine>[])
          line.id: line.character,
      };
    }
    return speakers[lineId];
  };
}

/// Restore productions this user belongs to from the cloud into Drift.
///
/// A reinstall / new device used to show an EMPTY home screen forever — the
/// memberships and productions exist in Supabase but nothing ever fetched
/// them (actors had to re-enter join codes; organizers had no recovery path
/// at all). Merges cloud productions the local DB doesn't have. Of the others
/// it only takes over a changed join code. Safe to call on every home-screen
/// load.
Future<void> restoreCloudProductions(WidgetRef ref) async {
  final supa = SupabaseService.instance;
  if (!supa.isInitialized || !supa.isSignedIn) return;
  try {
    // Whose productions these are. The fetch takes a while; if the user
    // signs out (or is replaced) before it returns, saving the rows would
    // put this account's productions into whoever is active by then.
    final userId = supa.currentUser?.id;
    final namespace = ref.read(activeAccountNamespaceProvider);
    final container = ProviderScope.containerOf(ref.context, listen: false);
    final knownCodes = {
      for (final p in ref.read(productionsProvider)) p.id: p.joinCode,
    };
    final rows = await supa.fetchMyProductions();
    if (rows.isEmpty) return;
    if (supa.currentUser?.id != userId ||
        container.read(activeAccountNamespaceProvider) != namespace) {
      DebugLogService.instance.log(
        LogCategory.network,
        'Cloud production restore dropped: the account changed meanwhile',
      );
      return;
    }

    final localIds = ref.read(productionsProvider).map((p) => p.id).toSet();
    final missing = rows
        .where((row) => !localIds.contains(row['id'] as String?))
        .map(
          (row) => Production(
            id: row['id'] as String,
            title: row['title'] as String? ?? 'Untitled',
            organizerId: row['organizer_id'] as String? ?? '',
            createdAt:
                DateTime.tryParse(row['created_at'] as String? ?? '') ??
                DateTime.now(),
            status: ProductionStatus.draft,
            joinCode: row['join_code'] as String?,
            locale: row['locale'] as String? ?? 'en-US',
          ),
        )
        .toList();
    for (final local in container.read(productionsProvider)) {
      final code = rows
          .where((row) => row['id'] == local.id)
          .map((row) => row['join_code'])
          .firstOrNull;
      // A code changed here in the meantime is newer than this answer.
      if (code is String &&
          code.isNotEmpty &&
          code != local.joinCode &&
          knownCodes[local.id] == local.joinCode) {
        await adoptJoinCode(container, local.id, code);
      }
    }
    if (missing.isEmpty) return;

    await container.read(productionsProvider.notifier).addAll(missing);
    DebugLogService.instance.log(
      LogCategory.network,
      'Cloud production restore complete; restored_count=${missing.length}',
    );
  } catch (e) {
    DebugLogService.instance.logError(
      LogCategory.network,
      'Cloud production restore failed',
      e,
    );
  }
}

/// Fetch the shared script, complete and from one revision. Null when nothing
/// has been shared yet. Throws when it cannot be loaded, so "no script" and
/// "no connection" are never mixed up.
Future<CloudScript?> fetchCloudScript(String productionId) async {
  final supa = SupabaseService.instance;
  if (!supa.isInitialized || !supa.isSignedIn) {
    throw const ScriptCloudException('Sign in to load the script.');
  }
  final cloud = await supa.fetchScript(productionId);
  if (cloud.lines.isEmpty) return null;
  ScriptSaver.tagCloudLines(cloud);
  return cloud;
}

/// [fetchCloudScript] for callers that treat every problem as "nothing".
/// Prefer [fetchCloudScript]: null here also means the read failed.
Future<List<ScriptLine>?> fetchCloudScriptLines(String productionId) async {
  try {
    return (await fetchCloudScript(productionId))?.lines;
  } on ScriptCloudException {
    return null;
  } catch (e) {
    DebugLogService.instance.logError(
      LogCategory.network,
      'Cloud script fetch failed for $productionId',
      e,
    );
    return null;
  }
}

/// Save the current script and send it to the cast. Throws, with a message
/// for the user, when the cast does not have it afterwards.
Future<void> pushScriptToCloud(WidgetRef ref) async {
  final script = ref.read(currentScriptProvider);
  final production = ref.read(currentProductionProvider);
  if (script == null || production == null) return;
  final userId = ref.read(scriptCloudProvider).userId;
  final result = await ref
      .read(scriptSaverProvider)
      .save(production, script, askAgain: true);
  switch (result.status) {
    case ScriptPersistStatus.cloudSynced:
      return;
    case ScriptPersistStatus.cloudFailed:
      final error = result.cloudError!;
      if (error is ScriptCloudException || ScriptSaver.isDecision(error)) {
        throw error;
      }
      throw const ScriptCloudException(
        "Your changes are saved on this device. We'll send them to your cast "
        'as soon as we can.',
      );
    case ScriptPersistStatus.nothingToSave:
    case ScriptPersistStatus.cloudSkipped:
      throw ScriptCloudException(
        userId == null
            ? 'Sign in to share the script with your cast.'
            : production.organizerId == 'local'
            ? 'Share this production first.'
            : 'Only the organizer can share the script.',
      );
  }
}

/// [buildParsedScript] for lines from [fetchCloudScriptLines], with the scene
/// names and descriptions that came with them. Scripts shared by early
/// versions have no scenes in the cloud; those are derived from line tags.
Future<ParsedScript> buildParsedScriptWithCloudScenes(
  String title,
  List<ScriptLine> lines,
  String productionId,
) async => scriptFromCloud(
  title,
  ScriptSaver.cloudVersionOf(lines) ??
      CloudScript(revision: null, lines: lines, scenes: const []),
  // Explicit gender choices win over inference.
  savedGenders: await VoiceConfigService.instance.getGenders(productionId),
);

ParsedScript scriptFromCloud(
  String title,
  CloudScript cloud, {
  Map<String, CharacterGender> savedGenders = const {},
}) {
  final base = buildParsedScript(
    title,
    ScriptSaver.tagCloudLines(cloud),
    savedGenders: savedGenders,
  );
  if (cloud.scenes.isEmpty) return base;
  return ParsedScript(
    title: base.title,
    lines: base.lines,
    characters: base.characters,
    scenes: cloud.scenes,
    rawText: base.rawText,
  );
}

/// Build a ParsedScript from a list of ScriptLine objects.
/// Reconstructs scenes from the scene tags already on each line.
/// Rebuild a [ParsedScript] from persisted lines.
///
/// [savedGenders] are the user's explicit choices from the character manager.
/// They MUST be passed by any caller that has a production id: gender is
/// re-derived on every load rather than stored on the line rows, so omitting
/// them silently reverts a hand-corrected character to the inferred value the
/// next time the production is opened.
ParsedScript buildParsedScript(
  String title,
  List<ScriptLine> lines, {
  Map<String, CharacterGender> savedGenders = const {},
}) {
  final charCounts = <String, int>{};
  for (final line in lines) {
    if (line.lineType == LineType.dialogue && line.character.isNotEmpty) {
      if (line.multiCharacters.isNotEmpty) {
        for (final char in line.multiCharacters) {
          charCounts[char] = (charCounts[char] ?? 0) + 1;
        }
      } else {
        charCounts[line.character] = (charCounts[line.character] ?? 0) + 1;
      }
    }
  }
  final characters = charCounts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final scriptCharacters = characters
      .asMap()
      .entries
      .map(
        (e) => ScriptCharacter(
          name: e.value.key,
          colorIndex: e.key,
          lineCount: e.value.value,
          gender:
              savedGenders[e.value.key] ??
              ScriptParser.inferGender(e.value.key),
        ),
      )
      .toList();

  // Rebuild scenes from line scene/act tags
  final scenes = _buildScenesFromLines(lines);

  return ParsedScript(
    title: title,
    lines: lines,
    characters: scriptCharacters,
    scenes: scenes,
    rawText: '',
  );
}

/// Reconstruct ScriptScene objects by grouping consecutive lines
/// that share the same act+scene tag.
List<ScriptScene> _buildScenesFromLines(List<ScriptLine> lines) {
  if (lines.isEmpty) return [];

  final scenes = <ScriptScene>[];
  var sceneStart = 0;
  var currentKey = '${lines.first.act}|${lines.first.scene}';
  var sceneCounter = 0;

  void closeScene(int endIndex) {
    final sceneLines = lines.sublist(sceneStart, endIndex + 1);
    final dialogueLines = sceneLines
        .where((l) => l.lineType == LineType.dialogue)
        .toList();
    if (dialogueLines.isEmpty) {
      sceneStart = endIndex + 1;
      return;
    }

    sceneCounter++;
    final chars = <String>{};
    for (final l in dialogueLines) {
      if (l.multiCharacters.isNotEmpty) {
        chars.addAll(l.multiCharacters);
      } else if (l.character.isNotEmpty) {
        chars.add(l.character);
      }
    }

    final act = sceneLines.first.act;
    final scene = sceneLines.first.scene;
    final sceneName = scene.isNotEmpty
        ? '$act, $scene'
        : '$act, Scene $sceneCounter';

    scenes.add(
      ScriptScene(
        id: const Uuid().v4(),
        act: act,
        sceneName: sceneName,
        location: scene,
        description: '',
        startLineIndex: sceneStart,
        endLineIndex: endIndex,
        characters: chars.toList()..sort(),
      ),
    );

    sceneStart = endIndex + 1;
  }

  for (var i = 1; i < lines.length; i++) {
    final key = '${lines[i].act}|${lines[i].scene}';
    if (key != currentKey) {
      closeScene(i - 1);
      currentKey = key;
    }
  }
  closeScene(lines.length - 1);

  return scenes;
}

/// Load a saved script from the database for the given production.
/// Falls back to the backup copy if the Drift DB returns empty.
/// (Cloud fallback is handled by the join flow, not here.)
/// An edit that could not be stored yet is newer than either.
Future<ParsedScript?> loadPersistedScript(
  WidgetRef ref,
  String productionId,
) async {
  final unsaved = ref.read(scriptSaverProvider).unsavedScript(productionId);
  if (unsaved != null) return unsaved;
  final repo = ref.read(productionRepositoryProvider);
  var lines = await repo.getScriptLines(productionId);
  final scenes = await repo.getScenes(productionId);

  // If Drift DB returned no lines, try the backup copy
  if (lines.isEmpty) {
    try {
      lines = await ScriptBackup.read(productionId);
      if (lines.isNotEmpty) {
        DebugLogService.instance.log(
          LogCategory.error,
          'WARNING: Drift DB empty for $productionId — '
          'recovered ${lines.length} lines from the backup copy',
        );

        // Re-persist recovered lines back to Drift so future loads are normal
        await repo.saveScriptLines(productionId, lines);
        DebugLogService.instance.log(
          LogCategory.general,
          'Re-persisted ${lines.length} recovered lines back to Drift DB',
        );
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Script backup recovery failed for $productionId',
        e,
      );
    }
  }

  if (lines.isEmpty) return null;

  // Rebuild characters from dialogue lines.
  // Multi-character lines credit each individual character.
  final charCounts = <String, int>{};
  for (final line in lines) {
    if (line.lineType == LineType.dialogue && line.character.isNotEmpty) {
      if (line.multiCharacters.isNotEmpty) {
        for (final char in line.multiCharacters) {
          charCounts[char] = (charCounts[char] ?? 0) + 1;
        }
      } else {
        charCounts[line.character] = (charCounts[line.character] ?? 0) + 1;
      }
    }
  }
  final characters = charCounts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));

  // Load saved genders
  final savedGenders = await VoiceConfigService.instance.getGenders(
    productionId,
  );

  final scriptCharacters = characters
      .asMap()
      .entries
      .map(
        (e) => ScriptCharacter(
          name: e.value.key,
          colorIndex: e.key,
          lineCount: e.value.value,
          gender:
              savedGenders[e.value.key] ??
              ScriptParser.inferGender(e.value.key),
        ),
      )
      .toList();

  // If no scenes were persisted, rebuild from line tags
  final effectiveScenes = scenes.isNotEmpty
      ? scenes
      : _buildScenesFromLines(lines);

  return ParsedScript(
    title: '', // Title comes from production
    lines: lines,
    characters: scriptCharacters,
    scenes: effectiveScenes,
    rawText: '',
  );
}

/// Wipe every in-memory account-scoped provider and pause background sync
/// before sign-out. Persisted artifacts (Drift rows, queue jobs, upload
/// checkpoints) are account-namespaced and intentionally survive.
///
/// Takes the [ProviderContainer] rather than a WidgetRef so it can finish
/// after the screen that started it is gone (account deletion runs it once
/// the server has answered, by which time the route may have changed).
Future<void> teardownAccountState(ProviderContainer ref) async {
  final productions = ref.read(productionsProvider.notifier);
  final currentProduction = ref.read(currentProductionProvider.notifier);
  final currentScript = ref.read(currentScriptProvider.notifier);
  final recordings = ref.read(recordingsProvider.notifier);
  final understudy = ref.read(understudyRecordingsProvider.notifier);
  final cast = ref.read(castMembersProvider.notifier);
  final recordingCharacter = ref.read(recordingCharacterProvider.notifier);
  final rehearsalCharacter = ref.read(rehearsalCharacterProvider.notifier);
  final selectedScene = ref.read(selectedSceneProvider.notifier);
  final rehearsalMode = ref.read(rehearsalModeProvider.notifier);
  final hideMyLines = ref.read(hideMyLinesProvider.notifier);
  final pendingJoin = ref.read(pendingJoinProvider.notifier);
  final accountNamespace = ref.read(activeAccountNamespaceProvider.notifier);
  final recordingSync = RecordingSyncService.instance;
  final syncQueue = ref.read(syncQueueProvider);

  // Edits hold their own script, production and account, so clearing the
  // screen below cannot touch them.
  final saving = ref.read(scriptSaverProvider).prepareForSignOut();

  productions.clear();
  currentProduction.state = null;
  currentScript.state = null;
  recordings.clear();
  understudy.clear();
  cast.clear();
  recordingCharacter.state = null;
  rehearsalCharacter.state = null;
  selectedScene.state = null;
  rehearsalMode.state = RehearsalMode.sceneReadthrough;
  hideMyLines.state = false;
  pendingJoin.state = null;

  final recordingTeardown = recordingSync.teardownAccount();
  final queueTeardown = syncQueue.teardownAccount();
  accountNamespace.state = guestAccountNamespace;
  await Future.wait([saving, recordingTeardown, queueTeardown]);
}
