import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../database/app_database.dart';
import '../models/script_models.dart' as models;
import 'debug_log_service.dart';
import 'demo_production_service.dart';
import 'recording_paths.dart';
import 'supabase_service.dart';

/// A pending upload job in the sync queue.
class SyncJob {
  final String id;
  final String productionId;
  final String characterName;
  final String lineId;

  /// Immutable Drift recording-row identity. Null only for queues persisted by
  /// app versions that predate this field.
  final String? recordingId;

  /// The account that recorded the take; only it may upload it. Null in queues
  /// persisted by older versions and for takes made while signed out.
  String? userId;
  String localPath;
  final int durationMs;
  final DateTime createdAt;
  DateTime recordedAt;
  int retryCount;

  /// Set as soon as the bytes upload succeeds. Persisting this before later
  /// metadata work prevents retries from uploading the same bytes again.
  String? remoteUrl;
  bool cloudMetadataSaved;

  /// Uploads of earlier takes. Kept with the replacement job until its own
  /// take is saved; only then does the cloud no longer use any of them.
  final List<String> orphanedRemoteUrls;

  /// Nothing to upload any more: the take was deleted, or has arrived. The job
  /// only remains until its uploaded objects are cleaned up.
  bool cancelled;

  /// Found by a sync, not just recorded. Takes just recorded go first.
  final bool foundBySync;

  /// The production was removed while this job was running.
  bool productionGone = false;

  SyncJob({
    required this.id,
    required this.productionId,
    required this.characterName,
    required this.lineId,
    this.recordingId,
    this.userId,
    required this.localPath,
    required this.durationMs,
    required this.createdAt,
    DateTime? recordedAt,
    this.retryCount = 0,
    this.remoteUrl,
    this.cloudMetadataSaved = false,
    List<String>? orphanedRemoteUrls,
    this.cancelled = false,
    this.foundBySync = false,
    String? queueKey,
  }) : recordedAt = recordedAt ?? createdAt,
       orphanedRemoteUrls = orphanedRemoteUrls ?? [] {
    this.queueKey =
        queueKey ?? '$productionId/$lineId${userId == null ? '' : '/$userId'}';
  }

  /// Identifies the durable row. Two people sharing a device can each have a
  /// take of the same line, so new jobs include the account.
  late final String queueKey;

  bool isTakeOf(String productionId, String lineId, String? userId) =>
      this.productionId == productionId &&
      this.lineId == lineId &&
      (this.userId == null || userId == null || this.userId == userId);

  Map<String, dynamic> toJson() => {
    'id': id,
    'productionId': productionId,
    'characterName': characterName,
    'lineId': lineId,
    'recordingId': recordingId,
    'userId': userId,
    'localPath': localPath,
    'durationMs': durationMs,
    'createdAt': createdAt.toIso8601String(),
    'recordedAt': recordedAt.toIso8601String(),
    'retryCount': retryCount,
    'remoteUrl': remoteUrl,
    'cloudMetadataSaved': cloudMetadataSaved,
    'orphanedRemoteUrls': orphanedRemoteUrls,
    'cancelled': cancelled,
    'foundBySync': foundBySync,
    'queueKey': queueKey,
  };

  static SyncJob? fromJson(Map<String, dynamic> json) {
    final id = json['id'] as String?;
    final productionId = json['productionId'] as String?;
    final lineId = json['lineId'] as String?;
    final localPath = json['localPath'] as String?;
    if (id == null ||
        productionId == null ||
        lineId == null ||
        localPath == null) {
      return null;
    }
    return SyncJob(
      id: id,
      productionId: productionId,
      characterName: json['characterName'] as String? ?? '',
      lineId: lineId,
      recordingId: json['recordingId'] as String?,
      userId: json['userId'] as String?,
      localPath: localPath,
      durationMs: json['durationMs'] as int? ?? 0,
      createdAt:
          DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
      recordedAt: DateTime.tryParse(json['recordedAt'] as String? ?? ''),
      retryCount: json['retryCount'] as int? ?? 0,
      remoteUrl: json['remoteUrl'] as String?,
      cloudMetadataSaved: json['cloudMetadataSaved'] as bool? ?? false,
      orphanedRemoteUrls:
          (json['orphanedRemoteUrls'] as List?)?.whereType<String>().toList() ??
          [],
      cancelled: json['cancelled'] as bool? ?? false,
      foundBySync: json['foundBySync'] as bool? ?? false,
      queueKey: json['queueKey'] as String? ?? '$productionId/$lineId',
    );
  }

  SyncJob snapshot() => SyncJob.fromJson(toJson())!;
}

abstract class RecordingUploader {
  bool get isReady;
  Future<String> upload(SyncJob job);
  Future<void> saveMetadata(SyncJob job, String remoteUrl);

  /// Remove an upload that is nobody's take. Throws [RecordingInUseException]
  /// when it is one after all.
  Future<void> discardUpload(SyncJob job, String remoteUrl);
}

class _SupabaseUploader implements RecordingUploader {
  @override
  bool get isReady {
    final supa = SupabaseService.instance;
    return supa.isInitialized && supa.isSignedIn;
  }

  @override
  Future<String> upload(SyncJob job) =>
      SupabaseService.instance.uploadRecording(
        productionId: job.productionId,
        characterName: job.characterName,
        lineId: job.lineId,
        audioFile: File(job.localPath),
      );

  @override
  Future<void> saveMetadata(SyncJob job, String remoteUrl) {
    final supa = SupabaseService.instance;
    return supa.saveRecordingMetadata(
      productionId: job.productionId,
      lineId: job.lineId,
      userId: supa.currentUser!.id,
      audioUrl: remoteUrl,
      durationMs: job.durationMs,
      recordedAt: job.recordedAt,
      // Once for the whole queue instead of once per take.
      flushCleanup: false,
    );
  }

  @override
  Future<void> discardUpload(SyncJob job, String remoteUrl) {
    final supa = SupabaseService.instance;
    return supa.discardRecordingUpload(
      productionId: job.productionId,
      lineId: job.lineId,
      userId: supa.currentUser!.id,
      audioUrl: remoteUrl,
    );
  }
}

enum PersistedSyncJobState { pending, failed }

class PersistedSyncJob {
  final SyncJob job;
  final PersistedSyncJobState state;

  const PersistedSyncJob(this.job, this.state);
}

/// O(1)-per-transition durability boundary used by [SyncQueue].
abstract class SyncQueuePersistence {
  Future<List<PersistedSyncJob>> load();
  Future<void> upsert(SyncJob job, PersistedSyncJobState state);
  Future<void> delete(String queueKey);
  Future<void> clear();
}

class _DatabaseSyncQueuePersistence implements SyncQueuePersistence {
  _DatabaseSyncQueuePersistence(this._db);

  final AppDatabase _db;
  bool _legacyChecked = false;

  @override
  Future<List<PersistedSyncJob>> load() async {
    await _migrateLegacyFile();
    final rows = await _db.loadSyncQueueRows();
    return [
      for (final row in rows)
        if (SyncJob.fromJson(
              Map<String, dynamic>.from(jsonDecode(row.payload) as Map),
            )
            case final job?)
          PersistedSyncJob(
            job,
            row.state == PersistedSyncJobState.failed.name
                ? PersistedSyncJobState.failed
                : PersistedSyncJobState.pending,
          ),
    ];
  }

  @override
  Future<void> upsert(SyncJob job, PersistedSyncJobState state) =>
      _db.upsertSyncQueueRow(
        SyncQueueRow(
          key: job.queueKey,
          payload: jsonEncode(job.toJson()),
          state: state.name,
          remoteUrl: job.remoteUrl,
        ),
      );

  @override
  Future<void> delete(String queueKey) => _db.deleteSyncQueueRow(queueKey);

  @override
  Future<void> clear() => _db.clearSyncQueueRows();

  Future<void> _migrateLegacyFile() async {
    if (_legacyChecked) return;
    final dir = await getApplicationSupportDirectory();
    final file = File(p.join(dir.path, 'sync_queue.json'));
    if (!await file.exists()) {
      _legacyChecked = true;
      return;
    }

    late final Map decoded;
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) throw const FormatException('queue root is not a map');
      decoded = value;
    } catch (error) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'SyncQueue: legacy queue file corrupt',
        error,
      );
      try {
        await file.rename('${file.path}.corrupt');
      } catch (renameError) {
        DebugLogService.instance.logError(
          LogCategory.error,
          'SyncQueue: could not preserve corrupt legacy queue',
          renameError,
        );
      }
      _legacyChecked = true;
      return;
    }

    // Database errors deliberately escape without renaming the source. A later
    // retry can import it; classifying an I/O failure as corrupt would lose the
    // only durable copy of offline recordings.
    for (final entry in <(dynamic, PersistedSyncJobState)>[
      (decoded['pending'], PersistedSyncJobState.pending),
      (decoded['failed'], PersistedSyncJobState.failed),
    ]) {
      for (final raw in entry.$1 is List ? entry.$1 as List : const []) {
        if (raw is! Map) continue;
        final job = SyncJob.fromJson(Map<String, dynamic>.from(raw));
        if (job != null) {
          await _db.insertSyncQueueRowIfAbsent(
            SyncQueueRow(
              key: job.queueKey,
              payload: jsonEncode(job.toJson()),
              state: entry.$2.name,
              remoteUrl: job.remoteUrl,
            ),
          );
        }
      }
    }
    await file.rename('${file.path}.migrated');
    _legacyChecked = true;
  }
}

/// Test-only legacy store. Production uses keyed Drift rows above.
class _JsonSyncQueuePersistence implements SyncQueuePersistence {
  _JsonSyncQueuePersistence(this.path);

  final String path;
  final Map<String, PersistedSyncJob> _rows = {};
  bool _loaded = false;

  @override
  Future<List<PersistedSyncJob>> load() async {
    if (_loaded) return _rows.values.toList();
    _loaded = true;
    final file = File(path);
    if (!await file.exists()) return const [];
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) throw const FormatException('queue root is not a map');
    for (final entry in <(dynamic, PersistedSyncJobState)>[
      (decoded['pending'], PersistedSyncJobState.pending),
      (decoded['failed'], PersistedSyncJobState.failed),
    ]) {
      for (final raw in entry.$1 is List ? entry.$1 as List : const []) {
        if (raw is! Map) continue;
        final job = SyncJob.fromJson(Map<String, dynamic>.from(raw));
        if (job != null) _rows[job.queueKey] = PersistedSyncJob(job, entry.$2);
      }
    }
    return _rows.values.toList();
  }

  @override
  Future<void> upsert(SyncJob job, PersistedSyncJobState state) async {
    await load();
    _rows[job.queueKey] = PersistedSyncJob(job.snapshot(), state);
    await _write();
  }

  @override
  Future<void> delete(String queueKey) async {
    await load();
    _rows.remove(queueKey);
    await _write();
  }

  @override
  Future<void> clear() async {
    _loaded = true;
    _rows.clear();
    await _write();
  }

  Future<void> _write() async {
    final snapshot = jsonEncode({
      'pending': [
        for (final row in _rows.values)
          if (row.state == PersistedSyncJobState.pending) row.job.toJson(),
      ],
      'failed': [
        for (final row in _rows.values)
          if (row.state == PersistedSyncJobState.failed) row.job.toJson(),
      ],
    });
    final tmp = File('$path.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(snapshot, flush: true);
    await tmp.rename(path);
  }
}

class _NoopSyncQueuePersistence implements SyncQueuePersistence {
  @override
  Future<void> clear() async {}
  @override
  Future<void> delete(String queueKey) async {}
  @override
  Future<List<PersistedSyncJob>> load() async => const [];
  @override
  Future<void> upsert(SyncJob job, PersistedSyncJobState state) async {}
}

class _PersistenceMutation {
  final int generation;
  final SyncJob? job;
  final PersistedSyncJobState? state;
  final bool clear;

  const _PersistenceMutation.upsert(this.generation, this.job, this.state)
    : clear = false;
  const _PersistenceMutation.delete(this.generation)
    : job = null,
      state = null,
      clear = false;
  const _PersistenceMutation.clear(this.generation)
    : job = null,
      state = null,
      clear = true;
}

/// Offline-first sync queue for uploading recordings to Supabase, and for
/// deleting the cloud copies of deleted takes.
class SyncQueue {
  SyncQueue._()
    : _uploader = _SupabaseUploader(),
      _persistence = _DatabaseSyncQueuePersistence(AppDatabase()),
      _persistenceRetryDelay = const Duration(seconds: 2),
      _timeLimit = const Duration(minutes: 5),
      _database = AppDatabase(),
      _currentUserId = _supabaseUserId,
      _connectivityChanges = Connectivity().onConnectivityChanged,
      _deleteFromCloud = _deleteSupabaseRecording,
      _takeInCloudAt = _supabaseTakeAt,
      _flushCleanup = SupabaseService.instance.flushRecordingCleanupDeferred;

  static String? _supabaseUserId() {
    final supabase = SupabaseService.instance;
    return supabase.isInitialized ? supabase.currentUser?.id : null;
  }

  static Future<void> _deleteSupabaseRecording(RecordingDeleteRow row) =>
      SupabaseService.instance.deleteRecording(
        productionId: row.productionId,
        lineId: row.lineId,
        userId: row.userId,
        audioUrl: row.audioUrl,
      );

  static Future<DateTime?> _supabaseTakeAt(SyncJob job) async {
    final supabase = SupabaseService.instance;
    final me = supabase.currentUser?.id;
    for (final row in await supabase.fetchRecordings(job.productionId)) {
      if (row['line_id'] != job.lineId || row['user_id'] != me) continue;
      return DateTime.tryParse(row['recorded_at'] as String? ?? '');
    }
    return null;
  }

  @visibleForTesting
  SyncQueue.forTesting(
    this._uploader, {
    String? persistPath,
    SyncQueuePersistence? persistence,
    Duration persistenceRetryDelay = const Duration(milliseconds: 10),
    Duration? timeLimit,
    AppDatabase? database,
    String? Function()? currentUserId,
    Future<void> Function(RecordingDeleteRow row)? deleteFromCloud,
    Future<DateTime?> Function(SyncJob job)? takeInCloudAt,
    Future<void> Function(String productionId)? flushCleanup,
    Stream<List<ConnectivityResult>> connectivityChanges = const Stream.empty(),
  }) : _database = database,
       _connectivityChanges = connectivityChanges,
       _currentUserId = currentUserId ?? (() => null),
       _deleteFromCloud = deleteFromCloud ?? ((_) async {}),
       _takeInCloudAt = takeInCloudAt ?? ((_) async => null),
       _flushCleanup = flushCleanup ?? ((_) async {}),
       _persistence =
           persistence ??
           (persistPath == null
               ? _NoopSyncQueuePersistence()
               : _JsonSyncQueuePersistence(persistPath)),
       _persistenceRetryDelay = persistenceRetryDelay,
       _timeLimit = timeLimit;

  static final instance = SyncQueue._();

  @visibleForTesting
  static SyncQueuePersistence databasePersistence(AppDatabase db) =>
      _DatabaseSyncQueuePersistence(db).._legacyChecked = true;

  final RecordingUploader _uploader;
  final SyncQueuePersistence _persistence;
  final Duration _persistenceRetryDelay;

  /// For one request. Without a limit, a connection that died unnoticed would
  /// hold up everything behind it.
  final Duration? _timeLimit;

  /// Holds the cloud-delete outbox, and knows which productions are not in the
  /// cloud yet.
  final AppDatabase? _database;
  final String? Function() _currentUserId;
  final Future<void> Function(RecordingDeleteRow row) _deleteFromCloud;

  /// When the take of this line that the cloud has was recorded.
  final Future<DateTime?> Function(SyncJob job) _takeInCloudAt;
  final Future<void> Function(String productionId) _flushCleanup;
  final Stream<List<ConnectivityResult>> _connectivityChanges;
  final _dlog = DebugLogService.instance;

  final List<SyncJob> _pending = [];
  final List<SyncJob> _failed = [];
  final LinkedHashMap<String, _PersistenceMutation> _mutations =
      LinkedHashMap();
  Timer? _retryTimer;
  Timer? _persistenceRetryTimer;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  bool _processing = false;
  Future<void>? _processingFuture;
  bool _loaded = false;
  Future<void>? _loadFuture;
  Future<void>? _persistFuture;
  int _dirtyGeneration = 0;
  int _durableGeneration = 0;
  Object? _lastPersistenceError;
  int _persistenceFailureCount = 0;

  List<SyncJob> get pending => List.unmodifiable(_pending);
  List<SyncJob> get failed => List.unmodifiable(_failed);
  int get pendingCount => _pending.length + _failed.length;

  /// Takes that would be sent if it worked.
  int get unsentCount => [
    ..._pending,
    ..._failed,
  ].where((job) => !job.cancelled && !_held.contains(job)).length;
  Object? get lastPersistenceError => _lastPersistenceError;
  bool get persistenceHealthy =>
      _lastPersistenceError == null && _mutations.isEmpty;
  int get dirtyGeneration => _dirtyGeneration;
  int get durableGeneration => _durableGeneration;

  Future<void> Function(SyncJob job, String remoteUrl)? onUploaded;

  /// The cloud has a later take of the line by the same person, so it did not
  /// take this one.
  FutureOr<void> Function(SyncJob job)? onSuperseded;

  /// A take has failed several times. It stays queued and is still retried.
  void Function(SyncJob job, Object error)? onGaveUp;

  /// The file of a queued take no longer exists, so it cannot be uploaded.
  void Function(SyncJob job)? onFileMissing;

  /// Everything that could be sent now was tried.
  void Function()? onRunEnded;

  /// Tries before the user is told; after that the queue slows down.
  static const _quickAttempts = 5;
  static const _slowRetry = Duration(minutes: 10);

  /// Takes made after a session ended (expired, revoked) are still those of the
  /// account that was signed in, until it signs out.
  String? _lastUserId;
  String? get _account => _lastUserId = _currentUserId() ?? _lastUserId;

  /// Jobs waiting for their account or their production, not for a retry.
  Set<SyncJob> _held = {};
  bool _deletesRemain = false;
  bool _deletesAdded = false;

  void start() {
    _lastUserId = _currentUserId();
    final previous = _connectivitySub;
    if (previous != null) unawaited(previous.cancel());
    _connectivitySub = _connectivityChanges.listen((results) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(_resumeAfterPersistence());
      }
    });
    unawaited(_resumeAfterPersistence());
  }

  Future<void> _resumeAfterPersistence() async {
    await _drainPersistence();
    if (_loaded) await retryNow();
  }

  void stop() {
    final subscription = _connectivitySub;
    if (subscription != null) unawaited(subscription.cancel());
    _connectivitySub = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _persistenceRetryTimer?.cancel();
    _persistenceRetryTimer = null;
  }

  /// Sign-out teardown: stop processing, drop callbacks, and reset per-run
  /// state. Queued jobs are account-namespaced and stay durable — signing
  /// out must pause unsynced work, never silently purge it.
  Future<void> teardownAccount() async {
    stop();
    _lastUserId = null;
    onUploaded = null;
    onSuperseded = null;
    onGaveUp = null;
    onFileMissing = null;
    onRunEnded = null;
  }

  void enqueue({
    String? account,
    required String productionId,
    required String characterName,
    required String lineId,
    String? recordingId,
    required String localPath,
    required int durationMs,
    DateTime? recordedAt,
    bool foundBySync = false,
  }) {
    // The demo exists on this device only.
    if (productionId == DemoProductionService.productionId) return;
    final userId = account ?? _account;
    bool sameLine(SyncJob job) => job.isTakeOf(productionId, lineId, userId);
    final priorJobs = [..._pending.where(sameLine), ..._failed.where(sameLine)];
    final replaced = priorJobs.isNotEmpty;
    final orphanedRemoteUrls = <String>{
      for (final prior in priorJobs) ...prior.orphanedRemoteUrls,
      for (final prior in priorJobs)
        if (prior.remoteUrl != null && !prior.cloudMetadataSaved)
          prior.remoteUrl!,
    };
    _pending.removeWhere(sameLine);
    _failed.removeWhere(sameLine);

    final now = DateTime.now();
    final job = SyncJob(
      id: '${productionId}_${lineId}_${now.millisecondsSinceEpoch}',
      productionId: productionId,
      characterName: characterName,
      lineId: lineId,
      recordingId: recordingId,
      userId: userId,
      localPath: localPath,
      durationMs: durationMs,
      createdAt: now,
      recordedAt: recordedAt,
      orphanedRemoteUrls: orphanedRemoteUrls.toList(),
      foundBySync: foundBySync,
    );
    _pending.add(job);
    for (final prior in priorJobs) {
      if (prior.queueKey != job.queueKey) _queueDelete(prior.queueKey);
    }
    _queueUpsert(job, PersistedSyncJobState.pending);

    _dlog.log(
      LogCategory.network,
      'SyncQueue: queued upload line=$lineId durationMs=$durationMs'
      '${replaced ? ' (replaced prior take)' : ''}',
    );
    if (!_processing) unawaited(_processQueue());
  }

  /// [enqueue] a take that a sync did not find in the cloud, unless it was
  /// uploaded, queued, replaced or deleted since the sync looked.
  Future<void> enqueueMissing({
    required String account,
    required String productionId,
    required models.Recording take,
  }) async {
    await _restorePersisted();
    if (_database case final database?) {
      final stored = await database.getRecording(take.id);
      if (stored == null || stored.remoteUrl != null) return;
    }
    final queued = [..._pending, ..._failed].any(
      (job) =>
          !job.cancelled &&
          job.isTakeOf(productionId, take.scriptLineId, account) &&
          !job.recordedAt.isBefore(take.recordedAt),
    );
    if (queued) return;
    enqueue(
      account: account,
      productionId: productionId,
      characterName: take.character,
      lineId: take.scriptLineId,
      recordingId: take.id,
      localPath: take.localPath,
      durationMs: take.durationMs,
      recordedAt: take.recordedAt,
      foundBySync: true,
    );
  }

  @visibleForTesting
  Future<void> processQueue() => _processQueue();

  Future<void> _processQueue() {
    final existing = _processingFuture;
    if (existing != null) return existing;
    _processing = true;
    late final Future<void> processing;
    processing = _runProcessQueue().whenComplete(() {
      _processing = false;
      if (identical(_processingFuture, processing)) {
        _processingFuture = null;
      }
      onRunEnded?.call();
    });
    _processingFuture = processing;
    return processing;
  }

  Future<void> _runProcessQueue() async {
    try {
      await _restorePersisted();
      _reportMissingFiles();
      await _drainPersistence();
      if (_mutations.isNotEmpty) return;
      if (_uploader.isReady) await _drainCloudDeletes();
      if (_pending.isEmpty && !_deletesAdded) {
        _scheduleUploadRetry();
        return;
      }

      if (!_uploader.isReady) {
        _retryTimer?.cancel();
        _retryTimer = Timer(
          const Duration(seconds: 30),
          () => unawaited(_processQueue()),
        );
        return;
      }

      final needCleanup = <String>{};
      while (true) {
        if (_deletesAdded) await _drainCloudDeletes();
        _held = await _jobsOnHold();
        final job = _nextJob();
        if (job == null) break;
        job.userId ??= _currentUserId();
        Object? failure;
        var superseded = false;
        try {
          if (job.cancelled) {
            failure = await _discardOrphans(job);
            if (!_pending.contains(job)) continue;
            if (failure != null) throw failure;
            _pending.remove(job);
            _queueDelete(job.queueKey);
            await _drainPersistence();
            continue;
          }
          if (await _dropIfGivenUp(job)) continue;

          if (job.remoteUrl == null) {
            job.localPath = await RecordingPaths.locate(job.localPath);
            if (!_pending.contains(job)) continue;
          }
          if (job.remoteUrl == null && !File(job.localPath).existsSync()) {
            _pending.remove(job);
            _queueDelete(job.queueKey);
            await _drainPersistence();
            _filesMissing.add(job);
            _reportMissingFiles();
            continue;
          }

          if (job.remoteUrl == null) {
            final url = await _uploadInTime(job);
            if (job.productionGone) {
              await _uploader.discardUpload(job, url); // once is enough
              continue;
            }
            if (!_pending.contains(job)) {
              _noteUnused(job, url);
              await _drainPersistence();
              if (_mutations.isNotEmpty) return;
              continue;
            }
            job.remoteUrl = url;
            job.cloudMetadataSaved = false;
            _queueUpsert(job, PersistedSyncJobState.pending);
            await _drainPersistence();
            if (_mutations.isNotEmpty) return;
            if (await _dropIfGivenUp(job)) continue;
          }

          if (!job.cloudMetadataSaved) {
            needCleanup.add(job.productionId);
            try {
              await _inTime(_uploader.saveMetadata(job, job.remoteUrl!));
            } on RecordingSupersededException {
              superseded = true;
            } on RecordingFileGoneException {
              if (!_pending.contains(job)) continue;
              job.remoteUrl = null; // the next try uploads it again
              rethrow;
            }
            if (!_pending.contains(job)) continue;
            if (superseded) {
              // The cloud deletes the file. Remembered before anything else is
              // asked, or a lost connection would leave the job with its URL.
              job.remoteUrl = null;
              _queueUpsert(job, PersistedSyncJobState.pending);
              await _drainPersistence();
              if (_mutations.isNotEmpty) return;
              if (await _makeLatest(job)) continue;
              if (!_pending.contains(job)) continue;
            }
            job.cloudMetadataSaved = true;
            _queueUpsert(job, PersistedSyncJobState.pending);
            await _drainPersistence();
            if (_mutations.isNotEmpty) return;
          }

          if (superseded) {
            await onSuperseded?.call(job);
          } else {
            await onUploaded?.call(job, job.remoteUrl!);
          }

          failure = await _discardOrphans(job);
          if (failure != null) job.cancelled = true; // only cleaning up now
        } catch (error) {
          failure = error;
        }

        if (!_pending.remove(job)) continue;
        if (failure == null) {
          _queueDelete(job.queueKey);
          await _drainPersistence();
          _dlog.log(
            LogCategory.network,
            // No URL: its path carries the character name.
            'SyncQueue: settled line=${job.lineId}',
          );
          continue;
        }

        job.retryCount++;
        _failed.add(job);
        _queueUpsert(job, PersistedSyncJobState.failed);
        await _drainPersistence();
        _dlog.logError(
          LogCategory.network,
          'SyncQueue: ${job.cancelled
              ? 'cleanup'
              : job.remoteUrl == null
              ? 'upload'
              : 'post-upload persistence'} '
          'failed line=${job.lineId} (attempt ${job.retryCount}/5)',
          failure,
        );
        if (job.retryCount == _quickAttempts && !job.cancelled) {
          onGaveUp?.call(job, failure);
        }
      }
      for (final productionId in needCleanup) {
        await _inTime(_flushCleanup(productionId), onTimeout: () {});
      }
    } catch (error) {
      _lastPersistenceError = error;
      _schedulePersistenceRetry();
      return;
    }

    // Persistence owns the retry cadence while any generation is dirty.
    // Never hot-loop upload processing around its bounded backoff.
    if (_mutations.isNotEmpty) return;

    if (_nextJob() != null || _deletesAdded) {
      scheduleMicrotask(() => unawaited(_processQueue()));
    } else {
      _scheduleUploadRetry();
    }
  }

  Future<T> _inTime<T>(
    Future<T> request, {
    FutureOr<T> Function()? onTimeout,
  }) => switch (_timeLimit) {
    null => request,
    final limit => request.timeout(limit, onTimeout: onTimeout),
  };

  Future<String> _uploadInTime(SyncJob job) {
    if (_timeLimit == null) return _uploader.upload(job);
    // Enough for 8 KB a second, or a long take would never arrive.
    final bytes = File(job.localPath).lengthSync();
    final limit = _timeLimit + Duration(milliseconds: bytes ~/ 8);
    final upload = _uploader.upload(job);
    return upload.timeout(
      limit,
      onTimeout: () {
        // It may still arrive, and the next try uploads another file.
        unawaited(
          upload.then((url) => _arrivedLate(job, url)).catchError((_) {}),
        );
        throw TimeoutException('The upload took too long', limit);
      },
    );
  }

  Future<void> _arrivedLate(SyncJob job, String url) async {
    if (job.productionGone) return _uploader.discardUpload(job, url);
    _noteUnused(job, url);
    if (!_processing) unawaited(_processQueue());
  }

  /// Remember to discard [url], a file of [job] that is not its take. Whatever
  /// is queued for the line does it; otherwise the job stays to clean up.
  void _noteUnused(SyncJob job, String url) {
    bool sameLine(SyncJob other) =>
        other.isTakeOf(job.productionId, job.lineId, job.userId);
    final pending = _pending.where(sameLine).firstOrNull;
    final failed = _failed.where(sameLine).firstOrNull;
    if (pending == null && failed == null) {
      job
        ..cancelled = true
        ..orphanedRemoteUrls.add(url);
      _pending.add(job);
      _queueUpsert(job, PersistedSyncJobState.pending);
      return;
    }
    final keeper = pending ?? failed!;
    if (!keeper.orphanedRemoteUrls.contains(url)) {
      keeper.orphanedRemoteUrls.add(url);
    }
    _queueUpsert(
      keeper,
      pending == null
          ? PersistedSyncJobState.failed
          : PersistedSyncJobState.pending,
    );
  }

  /// Drop [job] when its take was deleted or replaced on this device and the
  /// queue did not hear of it, for example because the app was closed.
  Future<bool> _dropIfGivenUp(SyncJob job) async {
    final database = _database;
    final take = job.recordingId;
    if (database == null || take == null) return false;
    if (await database.getRecording(take) != null) return false;
    // Whoever leaves a production does not delete their takes.
    final left = !await database.hasProduction(job.productionId);
    if (!_pending.contains(job)) return true;
    if (left) {
      job.productionGone = true;
      _pending.remove(job);
      _queueDelete(job.queueKey);
    } else {
      await _cancelJob(job);
    }
    return true;
  }

  /// The cloud refused the take of [job] because it has a later one. When that
  /// one is from the future, the clock of this device is behind, and a take
  /// sent right after it was made is the latest all the same. After a longer
  /// wait a later one may have been made elsewhere, and nothing here can tell.
  Future<bool> _makeLatest(SyncJob job) async {
    final now = DateTime.now();
    final waited = now.difference(job.recordedAt);
    if (waited.isNegative || waited > const Duration(minutes: 2)) return false;
    final other = await _inTime(_takeInCloudAt(job));
    if (other == null || !other.isAfter(now.add(waited))) return false;
    if (!_pending.contains(job)) return true;
    job.recordedAt = other.toLocal().add(const Duration(seconds: 1));
    if (job.recordingId case final take?) {
      await _database?.setRecordedAt(take, job.recordedAt);
    }
    _queueUpsert(job, PersistedSyncJobState.pending);
    return true;
  }

  /// Discard the uploads [job] no longer needs. Returns the error that left
  /// some of them for later.
  Future<Object?> _discardOrphans(SyncJob job) async {
    Object? failure;
    for (final url in job.orphanedRemoteUrls.toList()) {
      try {
        await _inTime(_uploader.discardUpload(job, url));
      } on RecordingInUseException {
        // It goes when its take is deleted or replaced, not from here.
      } catch (error) {
        failure = error;
        continue;
      }
      if (!_pending.contains(job)) return null;
      job.orphanedRemoteUrls.remove(url);
      _queueUpsert(job, PersistedSyncJobState.pending);
    }
    return failure;
  }

  /// Takes found without a file. Reported once somebody is listening; at
  /// startup the queue is read before that.
  final List<SyncJob> _filesMissing = [];

  void _reportMissingFiles() {
    final report = onFileMissing;
    if (report == null) return;
    for (final job in _filesMissing) {
      _dlog.logError(
        LogCategory.error,
        'SyncQueue: the file of a queued take is gone line=${job.lineId}',
      );
      report(job);
    }
    _filesMissing.clear();
  }

  SyncJob? _nextJob() {
    final ready = _pending.where((job) => !_held.contains(job));
    return ready.where((job) => !job.foundBySync).firstOrNull ??
        ready.firstOrNull;
  }

  /// Takes recorded by another account on this device, or for a production
  /// that is not in the cloud (yet), would only be refused.
  Future<Set<SyncJob>> _jobsOnHold() async {
    final me = _currentUserId();
    final localOnly = await _database?.loadProductionsNotInCloud() ?? const {};
    // Jobs queued by older versions, or while signed out, do not say whose they
    // are. The take does, or else the production.
    for (final job in _pending.toList()) {
      final take = job.userId == null ? job.recordingId : null;
      if (take == null) continue;
      job.userId = (await _database?.getRecording(take))?.owner;
    }
    final others = me == null || _pending.every((job) => job.userId != null)
        ? const <String>{}
        : await _database?.loadProductionsOfOtherAccounts(me) ?? const {};
    return {
      for (final job in _pending)
        if (localOnly.contains(job.productionId) ||
            (job.userId == null
                ? others.contains(job.productionId)
                : me != null && job.userId != me))
          job,
    };
  }

  void _scheduleUploadRetry() {
    final quick = _failed.where((job) => job.retryCount < _quickAttempts);
    if (_failed.isEmpty && !_deletesRemain) return;
    final retryable = quick.isNotEmpty ? quick.toList() : _failed.toList();
    final delay = quick.isNotEmpty
        ? Duration(seconds: 2 << quick.first.retryCount.clamp(0, 4))
        : _slowRetry;
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      for (final job in retryable) {
        if (_failed.remove(job)) _pending.add(job);
      }
      unawaited(_processQueue());
    });
  }

  /// Drop any queued or running upload of this line, because its take was
  /// deleted. Safe to call when nothing is queued.
  ///
  /// Anything this take already left in the cloud is removed too, now or as
  /// soon as there is a connection.
  Future<void> cancel(String productionId, String lineId) async {
    await _restorePersisted();
    final me = _account;
    bool isTake(SyncJob job) => job.isTakeOf(productionId, lineId, me);
    final jobs = [..._pending.where(isTake), ..._failed.where(isTake)];
    for (final job in jobs) {
      await _cancelJob(job);
    }
    if (jobs.isEmpty) return;
    _dlog.log(LogCategory.network, 'SyncQueue: cancelled line=$lineId');
    await _drainPersistence();
    if (!_processing) unawaited(_processQueue());
  }

  Future<void> _cancelJob(SyncJob job) async {
    job.cancelled = true;
    _pending.remove(job);
    _failed.remove(job);
    final url = job.remoteUrl;
    final orphans = {
      ...job.orphanedRemoteUrls,
      if (url != null && !job.cloudMetadataSaved) url,
    };
    // Any of these can be the take the cast hears: the reply that said so
    // may have been lost. Those are deleted; the rest is only a file.
    for (final audioUrl in {...orphans, ?url}) {
      await deleteFromCloud(
        productionId: job.productionId,
        lineId: job.lineId,
        userId: job.userId,
        audioUrl: audioUrl,
      );
    }
    if (orphans.isEmpty) {
      _queueDelete(job.queueKey);
      return;
    }
    final cleanup = job.snapshot()
      ..orphanedRemoteUrls.clear()
      ..orphanedRemoteUrls.addAll(orphans);
    _pending.add(cleanup);
    _queueUpsert(cleanup, PersistedSyncJobState.pending);
  }

  /// Delete the cloud copy of a take. Recorded durably first, so it happens
  /// even when offline or when the app closes; a newer take of the line is
  /// never touched, because [audioUrl] names exactly this one.
  Future<void> deleteFromCloud({
    required String productionId,
    required String lineId,
    required String audioUrl,
    String? userId,
  }) async {
    final owner = userId ?? _account;
    if (owner == null) return; // signed out: nothing of ours is in the cloud
    final row = RecordingDeleteRow(
      productionId: productionId,
      lineId: lineId,
      userId: owner,
      audioUrl: audioUrl,
    );
    final database = _database;
    if (database == null) return _deleteFromCloud(row);
    await database.addRecordingDelete(row);
    _deletesAdded = true;
    if (!_processing) unawaited(_processQueue());
  }

  /// Drop the uploads of a production that is removed from this device, or only
  /// those of [onlyUser], who left it. Deletions already asked for still go.
  Future<void> forgetProduction(String productionId, {String? onlyUser}) async {
    await _restorePersisted();
    bool isGone(SyncJob job) =>
        job.productionId == productionId &&
        (onlyUser == null || job.userId == null || job.userId == onlyUser);
    final jobs = [..._pending.where(isGone), ..._failed.where(isGone)];
    for (final job in jobs) {
      job.productionGone = true;
      _pending.remove(job);
      _failed.remove(job);
      _queueDelete(job.queueKey);
    }
    _filesMissing.removeWhere(isGone);
    await _drainPersistence();
  }

  /// Cloud URLs of deleted takes that are still waiting to be removed.
  Future<Set<String>> pendingCloudDeletes() async => {
    for (final row
        in await _database?.loadRecordingDeletes() ??
            const <RecordingDeleteRow>[])
      row.audioUrl,
  };

  Future<void> _drainCloudDeletes() async {
    final database = _database;
    if (database == null) return;
    _deletesRemain = false;
    _deletesAdded = false;
    final me = _currentUserId();
    for (final row in await database.loadRecordingDeletes()) {
      if (row.userId != me) continue;
      try {
        await _inTime(_deleteFromCloud(row));
        await database.removeRecordingDelete(row);
      } catch (error) {
        _deletesRemain = true;
        _dlog.logError(
          LogCategory.network,
          'SyncQueue: deleting a cloud take will be retried '
          'line=${row.lineId}',
          error,
        );
        try {
          await database.markRecordingDeleteFailed(row, error);
        } catch (_) {
          // The note is still there, so it is tried again. A full device must
          // not keep the takes below from being sent.
        }
      }
    }
  }

  /// Retry everything now, including jobs that had given up.
  Future<void> retryNow() {
    _retryTimer?.cancel();
    _retryTimer = null;
    for (final job in _failed) {
      if (job.retryCount >= _quickAttempts) job.retryCount = 0;
    }
    _pending.addAll(_failed);
    _failed.clear();
    return _processQueue();
  }

  Future<void> _restorePersisted() {
    if (_loaded) return Future.value();
    final existing = _loadFuture;
    if (existing != null) return existing;
    final loading = _loadPersisted();
    _loadFuture = loading;
    return loading.catchError((Object error) {
      if (identical(_loadFuture, loading)) _loadFuture = null;
      throw error;
    });
  }

  Future<void> _loadPersisted() async {
    final rows = await _persistence.load();
    for (final row in rows) {
      final job = row.job;
      if (job.remoteUrl == null && !job.cancelled) {
        job.localPath = await RecordingPaths.locate(job.localPath);
      }
      // Recorded again since the app started: only the new take counts.
      final newer = [..._pending, ..._failed]
          .where(
            (live) => live.isTakeOf(job.productionId, job.lineId, job.userId),
          )
          .firstOrNull;
      if (newer != null) {
        for (final url in {
          ...job.orphanedRemoteUrls,
          if (job.remoteUrl != null && !job.cloudMetadataSaved) job.remoteUrl!,
        }) {
          if (!newer.orphanedRemoteUrls.contains(url)) {
            newer.orphanedRemoteUrls.add(url);
          }
        }
        if (newer.queueKey != job.queueKey) _queueDelete(job.queueKey);
        continue;
      }
      if (job.remoteUrl == null &&
          !job.cancelled &&
          !File(job.localPath).existsSync()) {
        _filesMissing.add(job);
        _queueDelete(job.queueKey);
        continue;
      }
      (row.state == PersistedSyncJobState.failed ? _failed : _pending).add(job);
    }
    _loaded = true;
  }

  void _queueUpsert(SyncJob job, PersistedSyncJobState state) {
    final generation = ++_dirtyGeneration;
    _mutations[job.queueKey] = _PersistenceMutation.upsert(
      generation,
      job.snapshot(),
      state,
    );
    unawaited(_drainPersistence());
  }

  void _queueDelete(String key) {
    final generation = ++_dirtyGeneration;
    _mutations[key] = _PersistenceMutation.delete(generation);
    unawaited(_drainPersistence());
  }

  Future<void> _drainPersistence() {
    return _persistFuture ??= _runPersistence().whenComplete(() {
      _persistFuture = null;
    });
  }

  Future<void> _runPersistence() async {
    try {
      await _restorePersisted();
      while (_mutations.isNotEmpty) {
        final entry = _mutations.entries.first;
        final mutation = entry.value;
        try {
          if (mutation.clear) {
            await _persistence.clear();
          } else if (mutation.job == null) {
            await _persistence.delete(entry.key);
          } else {
            await _persistence.upsert(mutation.job!, mutation.state!);
          }
        } catch (error) {
          _lastPersistenceError = error;
          _schedulePersistenceRetry();
          return;
        }
        if (identical(_mutations[entry.key], mutation)) {
          _mutations.remove(entry.key);
        }
        _durableGeneration = mutation.generation > _durableGeneration
            ? mutation.generation
            : _durableGeneration;
      }
      _lastPersistenceError = null;
      _persistenceFailureCount = 0;
      _persistenceRetryTimer?.cancel();
      _persistenceRetryTimer = null;
    } catch (error) {
      _lastPersistenceError = error;
      _schedulePersistenceRetry();
    }
  }

  void _schedulePersistenceRetry() {
    _persistenceFailureCount++;
    _dlog.logError(
      LogCategory.error,
      'SyncQueue: persistence unavailable; queue remains dirty',
      _lastPersistenceError,
    );
    _persistenceRetryTimer?.cancel();
    final exponent = _persistenceFailureCount < 5
        ? _persistenceFailureCount
        : 5;
    final delay = _persistenceRetryDelay * (1 << exponent);
    _persistenceRetryTimer = Timer(delay, () async {
      await _drainPersistence();
      if (_mutations.isEmpty && !_processing) unawaited(_processQueue());
    });
  }

  /// Attempts to make the latest queue generation durable and reports failure
  /// instead of silently treating an in-memory queue as persisted.
  @visibleForTesting
  Future<void> flushPersistence() async {
    await _restorePersisted();
    _persistenceRetryTimer?.cancel();
    _persistenceRetryTimer = null;
    await _drainPersistence();
    if (_mutations.isNotEmpty) {
      throw StateError(
        'Sync queue is not durable through generation $_dirtyGeneration: '
        '$_lastPersistenceError',
      );
    }
  }

  @visibleForTesting
  void reset() {
    _pending.clear();
    _failed.clear();
    _retryTimer?.cancel();
    _retryTimer = null;
    _processing = false;
    _loaded = true;
    final generation = ++_dirtyGeneration;
    _mutations
      ..clear()
      ..['__clear__'] = _PersistenceMutation.clear(generation);
    unawaited(_drainPersistence());
  }
}
