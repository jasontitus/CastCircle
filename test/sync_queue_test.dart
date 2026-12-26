import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart'
    show AppDatabase, RecordingDeleteRow;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:castcircle/data/services/supabase_service.dart'
    show
        RecordingFileGoneException,
        RecordingInUseException,
        RecordingSupersededException;
import 'package:castcircle/data/models/script_models.dart' show Recording;
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/sync_queue.dart';

/// In-memory uploader so queue behavior can be tested without Supabase.
class FakeUploader implements RecordingUploader {
  bool ready = true;
  bool failUpload = false;
  bool failMetadata = false;
  bool failDiscard = false;

  /// Called at the start of each upload, before it resolves — lets tests
  /// enqueue a replacement take while an upload is in flight.
  void Function(SyncJob job)? onUploadStarted;

  final List<SyncJob> uploads = [];
  final List<String> savedUrls = [];
  final List<SyncJob> savedMetadataJobs = [];
  final List<String> discardedUrls = [];
  @override
  bool get isReady => ready;

  @override
  Future<String> upload(SyncJob job) async {
    onUploadStarted?.call(job);
    // Yield so work scheduled by onUploadStarted (e.g. an enqueue) lands
    // mid-flight like a real slow network upload.
    await Future<void>.delayed(Duration.zero);
    if (failUpload) throw Exception('upload failed');
    uploads.add(job);
    return 'https://cloud.example/recordings/'
        '${job.productionId}/${job.characterName}/${job.lineId}/'
        '${uploads.length}.m4a';
  }

  @override
  Future<void> saveMetadata(SyncJob job, String remoteUrl) async {
    if (failMetadata) throw Exception('metadata failed');
    savedMetadataJobs.add(job);
    savedUrls.add(remoteUrl);
  }

  @override
  Future<void> discardUpload(SyncJob job, String remoteUrl) async {
    if (failDiscard) throw Exception('discard failed');
    discardedUrls.add(remoteUrl);
  }
}

/// Knows which upload the cloud uses for a line, like the server does.
class CloudUploader extends FakeUploader {
  final Map<String, String> current = {};

  /// The next metadata save is applied, but its reply gets lost.
  bool loseReply = false;
  void Function()? duringMetadata;

  /// When the take of a line that the cloud has was recorded.
  final Map<String, DateTime> recordedAt = {};

  /// Uploads the cloud has deleted since.
  final Set<String> gone = {};

  @override
  Future<void> saveMetadata(SyncJob job, String remoteUrl) async {
    if (gone.contains(remoteUrl)) throw const RecordingFileGoneException();
    if (recordedAt[job.lineId]?.isAfter(job.recordedAt) ?? false) {
      gone.add(remoteUrl);
      throw const RecordingSupersededException();
    }
    await super.saveMetadata(job, remoteUrl);
    current[job.lineId] = remoteUrl;
    recordedAt[job.lineId] = job.recordedAt;
    duringMetadata?.call();
    await Future<void>.delayed(Duration.zero);
    if (loseReply) {
      loseReply = false;
      throw Exception('connection closed');
    }
  }

  @override
  Future<void> discardUpload(SyncJob job, String remoteUrl) async {
    if (current.containsValue(remoteUrl)) throw const RecordingInUseException();
    await super.discardUpload(job, remoteUrl);
  }
}

/// The first upload of line-1 takes until [arrival].
class _StuckUploader extends FakeUploader {
  _StuckUploader(this.arrival);
  final Future<String> arrival;
  bool _started = false;

  @override
  Future<String> upload(SyncJob job) {
    if (job.lineId != 'line-1' || _started) return super.upload(job);
    _started = true;
    return arrival;
  }
}

class FlakyPersistence implements SyncQueuePersistence {
  int failuresRemaining;
  int writes = 0;
  final Map<String, PersistedSyncJob> rows = {};

  FlakyPersistence(this.failuresRemaining);

  Future<void> _maybeFail() async {
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw FileSystemException('disk unavailable');
    }
    writes++;
  }

  @override
  Future<void> clear() async {
    await _maybeFail();
    rows.clear();
  }

  @override
  Future<void> delete(String queueKey) async {
    await _maybeFail();
    rows.remove(queueKey);
  }

  @override
  Future<List<PersistedSyncJob>> load() async => rows.values.toList();

  @override
  Future<void> upsert(SyncJob job, PersistedSyncJobState state) async {
    await _maybeFail();
    rows[job.queueKey] = PersistedSyncJob(job.snapshot(), state);
  }
}

void main() {
  late Directory tempDir;
  late FakeUploader uploader;
  late SyncQueue queue;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sync_queue_test');
    uploader = FakeUploader();
    queue = SyncQueue.forTesting(uploader);
  });

  tearDown(() async {
    queue.reset();
    try {
      await tempDir.delete(recursive: true);
    } on FileSystemException {
      // A straggler async persist can re-create the file mid-delete
      // (observed as "Directory not empty" under full-suite load).
      await Future.delayed(const Duration(milliseconds: 200));
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> makeAudioFile(String name) async {
    final file = File('${tempDir.path}/$name.m4a');
    await file.writeAsBytes(List.filled(256, 7));
    return file.path;
  }

  group('SyncJob', () {
    test('recordedAt defaults to createdAt', () {
      final created = DateTime(2026, 1, 1);
      final job = SyncJob(
        id: 'job-1',
        productionId: 'prod-1',
        characterName: 'ELIZABETH',
        lineId: 'line-1',
        localPath: '/audio/recording.m4a',
        durationMs: 5000,
        createdAt: created,
      );

      expect(job.recordedAt, created);
      expect(job.retryCount, 0);
    });

    test('keeps explicit recordedAt', () {
      final recorded = DateTime(2026, 1, 2, 12, 30);
      final job = SyncJob(
        id: 'job-1',
        productionId: 'prod-1',
        characterName: 'DARCY',
        lineId: 'line-2',
        localPath: '/audio/rec2.m4a',
        durationMs: 3000,
        createdAt: DateTime(2026, 1, 3),
        recordedAt: recorded,
      );

      expect(job.recordedAt, recorded);
    });

    test('persists immutable recording identity across queue restart', () {
      final job = SyncJob(
        id: 'job-1',
        productionId: 'prod-1',
        characterName: 'DARCY',
        lineId: 'line-2',
        recordingId: 'recording-2',
        localPath: '/audio/rec2.m4a',
        durationMs: 3000,
        createdAt: DateTime.utc(2026),
      );

      expect(SyncJob.fromJson(job.toJson())!.recordingId, 'recording-2');
      final legacyJson = job.toJson()..remove('recordingId');
      expect(SyncJob.fromJson(legacyJson)!.recordingId, isNull);
    });
  });

  group('SyncQueue upload flow', () {
    test('uploads a queued recording and reports success', () async {
      final path = await makeAudioFile('line-1');
      final recorded = DateTime(2026, 5, 1, 9, 15);

      String? uploadedProduction;
      String? uploadedLine;
      String? uploadedUrl;
      queue.onUploaded = (job, url) async {
        uploadedProduction = job.productionId;
        uploadedLine = job.lineId;
        uploadedUrl = url;
      };

      uploader.ready = false; // hold processing until we trigger it
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 4200,
        recordedAt: recorded,
      );
      expect(queue.pending, hasLength(1));

      uploader.ready = true;
      await queue.processQueue();

      expect(queue.pending, isEmpty);
      expect(queue.failed, isEmpty);
      expect(uploader.uploads.single.lineId, 'line-1');
      expect(uploader.uploads.single.recordedAt, recorded);
      expect(uploader.savedMetadataJobs.single.durationMs, 4200);
      expect(uploadedProduction, 'prod-1');
      expect(uploadedLine, 'line-1');
      expect(uploadedUrl, contains('prod-1/HAMLET/line-1/1.m4a'));
    });

    test('does nothing while uploader is not ready', () async {
      final path = await makeAudioFile('line-1');
      uploader.ready = false;

      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );
      await queue.processQueue();

      expect(queue.pending, hasLength(1));
      expect(uploader.uploads, isEmpty);
    });

    test('drops job when local file is missing', () async {
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: '${tempDir.path}/does-not-exist.m4a',
        durationMs: 1000,
      );

      uploader.ready = true;
      await queue.processQueue();

      expect(queue.pending, isEmpty);
      expect(queue.failed, isEmpty);
      expect(uploader.uploads, isEmpty);
    });

    test('re-enqueueing the same line replaces the older job', () async {
      final oldPath = await makeAudioFile('take-1');
      final newPath = await makeAudioFile('take-2');
      uploader.ready = false;

      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: oldPath,
        durationMs: 1000,
      );
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: newPath,
        durationMs: 2000,
      );

      expect(queue.pending, hasLength(1));
      expect(queue.pending.single.localPath, newPath);
      expect(queue.pending.single.durationMs, 2000);

      // Different lines still queue separately
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-2',
        localPath: newPath,
        durationMs: 500,
      );
      expect(queue.pending, hasLength(2));
    });

    test('failed uploads move to failed list and can be retried', () async {
      final path = await makeAudioFile('line-1');
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );

      uploader.ready = true;
      uploader.failUpload = true;
      await queue.processQueue();

      expect(queue.pending, isEmpty);
      expect(queue.failed, hasLength(1));
      expect(queue.failed.single.retryCount, 1);
      expect(queue.pendingCount, 1);

      // Connectivity restored / retry fires — upload now succeeds
      uploader.failUpload = false;
      await queue.retryNow();

      expect(queue.failed, isEmpty);
      expect(queue.pending, isEmpty);
      expect(uploader.uploads, hasLength(1));
    });

    test('metadata failure also counts as a failed attempt', () async {
      final path = await makeAudioFile('line-1');
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );

      uploader.ready = true;
      uploader.failMetadata = true;
      await queue.processQueue();

      expect(queue.failed, hasLength(1));
      expect(uploader.savedUrls, isEmpty);
    });

    test('gives up after 5 attempts and reports it', () async {
      final path = await makeAudioFile('line-1');
      SyncJob? abandoned;
      queue.onGaveUp = (job, error) => abandoned = job;

      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );

      uploader.ready = true;
      uploader.failUpload = true;
      await queue.processQueue();
      for (var i = 0; i < 4; i++) {
        await queue.retryNow();
      }

      expect(queue.pending, isEmpty);
      expect(queue.failed, hasLength(1));
      expect(abandoned, isNotNull);
      expect(abandoned!.lineId, 'line-1');
      expect(abandoned!.retryCount, 5);
      expect(queue.unsentCount, 1);
    });

    test('re-recording while the old take is uploading keeps the new job '
        'and does not mark it uploaded with the stale URL', () async {
      final sharedPath = await makeAudioFile('take-shared');

      final uploadedUrls = <String>[];
      final uploadedRecordingIds = <String?>[];
      queue.onUploaded = (job, url) async {
        uploadedUrls.add(url);
        uploadedRecordingIds.add(job.recordingId);
      };

      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        recordingId: 'old-take',
        localPath: sharedPath,
        durationMs: 1000,
      );

      // While take-1 is in flight, the actor re-records the line.
      var replacedMidFlight = false;
      uploader.onUploadStarted = (job) {
        if (!replacedMidFlight && job.recordingId == 'old-take') {
          replacedMidFlight = true;
          queue.enqueue(
            productionId: 'prod-1',
            characterName: 'HAMLET',
            lineId: 'line-1',
            recordingId: 'new-take',
            localPath: sharedPath,
            durationMs: 2000,
          );
        }
      };

      uploader.ready = true;
      await queue.processQueue();
      // Drain the microtask-scheduled follow-up pass for the new job.
      await Future<void>.delayed(Duration.zero);
      await queue.processQueue();

      // The NEW take must survive and upload; the stale take-1 object must be
      // durably discarded and must never stamp the replacement row.
      expect(queue.pending, isEmpty);
      expect(queue.failed, isEmpty);
      expect(uploader.uploads.map((j) => j.localPath), contains(sharedPath));
      expect(uploadedUrls, hasLength(1));
      expect(uploadedRecordingIds, ['new-take']);
      expect(uploader.discardedUrls, hasLength(1));
      expect(uploader.discardedUrls.single, isNot(uploadedUrls.single));
      expect(uploader.uploads.last.durationMs, 2000);
      expect(uploader.savedMetadataJobs.last.durationMs, 2000);
    });

    test('persists orphan cleanup until a failed discard can retry', () async {
      final oldPath = await makeAudioFile('orphan-old');
      final newPath = await makeAudioFile('orphan-new');
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-orphan',
        localPath: oldPath,
        durationMs: 1000,
      );
      var replaced = false;
      uploader.onUploadStarted = (job) {
        if (!replaced) {
          replaced = true;
          queue.enqueue(
            productionId: 'prod-1',
            characterName: 'HAMLET',
            lineId: 'line-orphan',
            localPath: newPath,
            durationMs: 2000,
          );
        }
      };

      uploader
        ..ready = true
        ..failDiscard = true;
      await queue.processQueue();
      expect(queue.failed, hasLength(1));
      expect(queue.failed.single.orphanedRemoteUrls, hasLength(1));
      expect(uploader.uploads.map((job) => job.localPath), [oldPath, newPath]);
      expect(uploader.savedUrls, hasLength(1), reason: 'cleanup never blocks');

      uploader.failDiscard = false;
      await queue.retryNow();
      expect(queue.failed, isEmpty);
      expect(queue.pending, isEmpty);
      expect(uploader.discardedUrls, hasLength(1));
      expect(uploader.uploads.map((job) => job.localPath), [oldPath, newPath]);
    });

    test('awaits local persistence before settling an uploaded job', () async {
      final path = await makeAudioFile('delayed-stamp');
      final callbackStarted = Completer<void>();
      final allowCallback = Completer<void>();
      queue.onUploaded = (job, url) async {
        callbackStarted.complete();
        await allowCallback.future;
      };
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-delayed',
        localPath: path,
        durationMs: 1000,
      );

      uploader.ready = true;
      final processing = queue.processQueue();
      await callbackStarted.future;
      expect(queue.pending, hasLength(1));
      expect(uploader.uploads, hasLength(1));

      allowCallback.complete();
      await processing;
      expect(queue.pending, isEmpty);
    });

    test(
      'retries a failed local stamp without uploading bytes again',
      () async {
        final path = await makeAudioFile('stamp-retry');
        var failStamp = true;
        queue.onUploaded = (job, url) async {
          if (failStamp) throw StateError('zero affected rows');
        };
        uploader.ready = false;
        queue.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-stamp',
          localPath: path,
          durationMs: 1000,
        );

        uploader.ready = true;
        await queue.processQueue();
        expect(queue.failed, hasLength(1));
        expect(queue.failed.single.remoteUrl, isNotNull);
        expect(uploader.uploads, hasLength(1));

        failStamp = false;
        await queue.retryNow();
        expect(queue.failed, isEmpty);
        expect(uploader.uploads, hasLength(1));
      },
    );

    test(
      'persistence failure stays visible and automatically retries',
      () async {
        final path = await makeAudioFile('durable');
        final persistence = FlakyPersistence(2);
        final durableQueue = SyncQueue.forTesting(
          uploader,
          persistence: persistence,
          persistenceRetryDelay: const Duration(milliseconds: 1),
        );
        uploader.ready = false;
        durableQueue.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-durable',
          localPath: path,
          durationMs: 1000,
        );

        await Future<void>.delayed(Duration.zero);
        expect(durableQueue.lastPersistenceError, isNotNull);
        expect(durableQueue.persistenceHealthy, isFalse);

        await Future<void>.delayed(const Duration(milliseconds: 20));
        await durableQueue.flushPersistence();
        expect(durableQueue.persistenceHealthy, isTrue);
        expect(persistence.rows, hasLength(1));

        final restored = SyncQueue.forTesting(
          FakeUploader()..ready = false,
          persistence: persistence,
        );
        await restored.flushPersistence();
        expect(restored.pending.single.lineId, 'line-durable');
        durableQueue.stop();
        restored.stop();
      },
    );

    test(
      'offline enqueue performs one keyed persistence mutation per job',
      () async {
        final path = await makeAudioFile('shared-audio');
        final persistence = FlakyPersistence(0);
        final durableQueue = SyncQueue.forTesting(
          uploader,
          persistence: persistence,
        );
        uploader.ready = false;

        for (var i = 0; i < 1000; i++) {
          durableQueue.enqueue(
            productionId: 'prod-1',
            characterName: 'HAMLET',
            lineId: 'line-$i',
            localPath: path,
            durationMs: 1000,
          );
        }
        await durableQueue.flushPersistence();

        expect(persistence.rows, hasLength(1000));
        expect(persistence.writes, 1000);
        expect(durableQueue.durableGeneration, durableQueue.dirtyGeneration);
        durableQueue.stop();
      },
    );

    test(
      'queued uploads survive an app restart via the persistence file',
      () async {
        final persistPath = '${tempDir.path}/sync_queue.json';
        final path1 = await makeAudioFile('line-1');
        final path2 = await makeAudioFile('line-2');
        final goneFilePath = '${tempDir.path}/deleted-later.m4a';
        await File(goneFilePath).writeAsBytes(List.filled(64, 1));

        final q1 = SyncQueue.forTesting(uploader, persistPath: persistPath);
        uploader.ready = false; // offline — jobs stay queued
        q1.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-1',
          localPath: path1,
          durationMs: 1000,
        );
        q1.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-2',
          localPath: path2,
          durationMs: 2000,
        );
        q1.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-3',
          localPath: goneFilePath,
          durationMs: 500,
        );
        await q1.flushPersistence();

        // "App restart": new queue instance, audio for line-3 gone, and line-2
        // was re-recorded live before the restore ran.
        await File(goneFilePath).delete();
        final uploader2 = FakeUploader()..ready = false;
        final q2 = SyncQueue.forTesting(uploader2, persistPath: persistPath);
        final newPath2 = await makeAudioFile('line-2-take2');
        q2.enqueue(
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-2',
          localPath: newPath2,
          durationMs: 2500,
        );
        await q2.flushPersistence();

        expect(q2.pending, hasLength(2)); // line-1 restored, line-2 live take
        expect(
          q2.pending.map((j) => j.localPath),
          containsAll([path1, newPath2]),
        );
        expect(q2.pending.map((j) => j.lineId), isNot(contains('line-3')));

        uploader2.ready = true;
        await q2.processQueue();
        expect(q2.pending, isEmpty);
        expect(uploader2.uploads, hasLength(2));
        q2.reset();
      },
    );

    test('re-recording a permanently failed line re-queues it fresh', () async {
      final path = await makeAudioFile('line-1');
      uploader.ready = false;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );

      uploader.ready = true;
      uploader.failUpload = true;
      await queue.processQueue();
      expect(queue.failed, hasLength(1));

      // New take for the same line clears the failed job and uploads
      uploader.failUpload = false;
      uploader.ready = false;
      final newPath = await makeAudioFile('take-2');
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: newPath,
        durationMs: 1500,
      );
      uploader.ready = true;
      await queue.processQueue();

      expect(queue.failed, isEmpty);
      expect(queue.pending, isEmpty);
      expect(uploader.uploads.single.localPath, newPath);
    });
  });

  group('SyncQueue and deleted takes', () {
    late AppDatabase db;
    late List<String> deleted;
    Object? deleteError;
    String? me;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      deleted = [];
      deleteError = null;
      me = 'me';
      queue = SyncQueue.forTesting(
        uploader,
        database: db,
        currentUserId: () => me,
        deleteFromCloud: (row) async {
          if (deleteError case final error?) throw error;
          deleted.add(row.audioUrl);
        },
      );
    });
    tearDown(() => db.close());

    Future<void> enqueue([String line = 'line-1']) async => queue.enqueue(
      productionId: 'prod-1',
      characterName: 'HAMLET',
      lineId: line,
      localPath: await makeAudioFile(line),
      durationMs: 1000,
    );

    test('a deletion does not wait for all uploads', () async {
      uploader.ready = false;
      for (final line in ['line-1', 'line-2', 'line-3']) {
        await enqueue(line);
      }
      final deletedBefore = <String, int>{};
      uploader.onUploadStarted = (job) {
        deletedBefore[job.lineId] = deleted.length;
        if (job.lineId != 'line-1') return;
        unawaited(
          queue.deleteFromCloud(
            productionId: 'prod-1',
            lineId: 'line-9',
            audioUrl: 'https://x/recordings/a.m4a',
          ),
        );
      };
      uploader.ready = true;
      await queue.processQueue();
      expect(deletedBefore['line-3'], 1);
    });

    group('an upload that never ends', () {
      const late = 'https://x/recordings/late.m4a';
      late Completer<String> slow;
      late _StuckUploader stuck;

      SyncQueue launch() => SyncQueue.forTesting(
        stuck,
        database: db,
        persistence: SyncQueue.databasePersistence(db),
        currentUserId: () => me,
        timeLimit: const Duration(milliseconds: 50),
      );

      setUp(() async {
        slow = Completer();
        stuck = _StuckUploader(slow.future);
        queue = launch();
        await enqueue();
        await enqueue('line-2');
        await queue.processQueue();
      });

      test('does not hold up the others', () {
        expect(stuck.uploads.single.lineId, 'line-2');
        expect(queue.failed.single.lineId, 'line-1');
      });

      for (final deleted in [false, true]) {
        test('is discarded when it does arrive, even after a restart '
            '(take deleted meanwhile: $deleted)', () async {
          if (deleted) await queue.cancel('prod-1', 'line-1');
          stuck.failDiscard = true;
          slow.complete(late);
          await pumpEventQueue();
          await queue.flushPersistence();
          queue.stop();

          queue = launch();
          stuck.failDiscard = false;
          await queue.processQueue();
          await queue.retryNow();
          expect(stuck.discardedUrls, [late]);
          expect(stuck.uploads, hasLength(deleted ? 1 : 2));
          expect(queue.pendingCount, 0);
        });
      }
    });

    test('a long take gets more time', () async {
      final path = await makeAudioFile('line-1');
      await File(path).writeAsBytes(List.filled(4000, 7));
      final stuck = _StuckUploader(
        Future.delayed(const Duration(milliseconds: 300), () => 'https://x/a'),
      );
      queue = SyncQueue.forTesting(
        stuck,
        timeLimit: const Duration(milliseconds: 50),
      );
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        localPath: path,
        durationMs: 1000,
      );
      await queue.processQueue();
      expect(stuck.savedUrls, ['https://x/a']);
    });

    test('cancel drops a waiting upload', () async {
      uploader.ready = false;
      await enqueue();
      await queue.cancel('prod-1', 'line-1');
      expect(queue.pendingCount, 0);
      uploader.ready = true;
      await queue.processQueue();
      expect(uploader.uploads, isEmpty);
    });

    test('cancel drops a failed upload and leaves other lines', () async {
      uploader.failUpload = true;
      await enqueue();
      await enqueue('line-2');
      await queue.processQueue();
      await queue.cancel('prod-1', 'line-1');
      expect(queue.failed.single.lineId, 'line-2');
    });

    test('cancel during an upload removes the uploaded object', () async {
      uploader.onUploadStarted = (_) =>
          unawaited(queue.cancel('prod-1', 'line-1'));
      await enqueue();
      await queue.processQueue();
      await pumpEventQueue();
      expect(uploader.uploads, hasLength(1));
      expect(uploader.savedUrls, isEmpty);
      expect(uploader.discardedUrls, hasLength(1));
      expect(queue.pendingCount, 0);
    });

    test('a deletion made offline survives a restart', () async {
      uploader.ready = false;
      await queue.deleteFromCloud(
        productionId: 'prod-1',
        lineId: 'line-1',
        audioUrl: 'https://x/recordings/a.m4a',
      );
      expect(deleted, isEmpty);
      expect(await queue.pendingCloudDeletes(), {'https://x/recordings/a.m4a'});
      queue.reset();

      uploader.ready = true;
      queue = SyncQueue.forTesting(
        uploader,
        database: db,
        currentUserId: () => me,
        deleteFromCloud: (row) async => deleted.add(row.audioUrl),
      );
      await queue.processQueue();
      expect(deleted, ['https://x/recordings/a.m4a']);
      expect(await queue.pendingCloudDeletes(), isEmpty);
    });

    test('a refused deletion is kept and tried again', () async {
      deleteError = StateError('no network');
      await queue.deleteFromCloud(
        productionId: 'prod-1',
        lineId: 'line-1',
        audioUrl: 'https://x/recordings/a.m4a',
      );
      await queue.processQueue();
      expect(await queue.pendingCloudDeletes(), hasLength(1));
      deleteError = null;
      await queue.retryNow();
      expect(deleted, hasLength(1));
      expect(await queue.pendingCloudDeletes(), isEmpty);
    });

    test("another account does not carry out somebody's deletion", () async {
      await db.addRecordingDelete(
        const RecordingDeleteRow(
          productionId: 'prod-1',
          lineId: 'line-1',
          userId: 'someone',
          audioUrl: 'https://x/recordings/a.m4a',
        ),
      );
      await queue.processQueue();
      expect(deleted, isEmpty);
      me = 'someone';
      await queue.processQueue();
      expect(deleted, hasLength(1));
    });

    test('a take waits for the account that recorded it', () async {
      uploader.ready = false;
      await enqueue();
      me = 'someone';
      uploader.ready = true;
      await queue.processQueue();
      expect(uploader.uploads, isEmpty);
      expect(queue.pendingCount, 1);
      me = 'me';
      await queue.processQueue();
      expect(uploader.uploads, hasLength(1));
    });

    test('a take from before accounts were stored goes to the owner of its '
        'production', () async {
      await db.customStatement(
        'INSERT INTO productions (id, title, organizer_id, account_namespace) '
        "VALUES ('prod-1', 'Hamlet', 'someone', 'someone')",
      );
      uploader.ready = false;
      me = null;
      await enqueue();
      me = 'me';
      uploader.ready = true;
      await queue.processQueue();
      expect(uploader.uploads, isEmpty);
      me = 'someone';
      await queue.processQueue();
      expect(uploader.uploads.single.userId, 'someone');
    });

    test('takes for a production that is not shared wait for it', () async {
      await db.customStatement(
        'INSERT INTO productions (id, title, organizer_id) '
        "VALUES ('prod-1', 'Hamlet', 'local')",
      );
      await enqueue();
      await queue.processQueue();
      expect(uploader.uploads, isEmpty);
      expect(queue.pendingCount, 1);
      await db.customStatement("UPDATE productions SET organizer_id = 'me'");
      await queue.processQueue();
      expect(uploader.uploads, hasLength(1));
    });

    group('when the reply to a finished upload got lost', () {
      late CloudUploader cloud;

      setUp(() {
        uploader = cloud = CloudUploader()..loseReply = true;
        queue = SyncQueue.forTesting(
          cloud,
          database: db,
          currentUserId: () => me,
          deleteFromCloud: (row) async {
            if (deleteError case final error?) throw error;
            deleted.add(row.audioUrl);
            cloud.current.removeWhere((_, url) => url == row.audioUrl);
          },
        );
      });

      Future<String> uploadedWithoutReply() async {
        await enqueue();
        await queue.processQueue();
        expect(queue.failed.single.cloudMetadataSaved, isFalse);
        return cloud.current['line-1']!;
      }

      Future<void> settle() async {
        await queue.retryNow();
        await pumpEventQueue();
      }

      test('deleting the take removes it for the cast', () async {
        final url = await uploadedWithoutReply();
        await queue.cancel('prod-1', 'line-1');
        await settle();
        expect(cloud.current, isEmpty);
        expect(deleted, [url]);
        expect(cloud.discardedUrls, [url], reason: 'and leaves no file');
        expect(queue.pendingCount, 0);
      });

      test('recording twice more cleans up both old files', () async {
        final first = await uploadedWithoutReply();
        cloud.ready = false;
        await enqueue();
        await enqueue();
        cloud.ready = true;
        await settle();
        expect(cloud.uploads, hasLength(2));
        expect(cloud.discardedUrls, [first]);
      });

      test('recording again is not held up by the old file', () async {
        final old = await uploadedWithoutReply();
        await enqueue();
        await settle();
        expect(cloud.uploads, hasLength(2));
        expect(cloud.current['line-1'], isNot(old));
        expect(cloud.discardedUrls, [old]);
        expect(deleted, isEmpty);
        expect(queue.pendingCount, 0);
      });

      test('deleting the new take as well removes the old one', () async {
        final old = await uploadedWithoutReply();
        cloud.ready = false;
        await enqueue();
        await queue.cancel('prod-1', 'line-1');
        cloud.ready = true;
        await settle();
        expect(cloud.current, isEmpty);
        expect(deleted, [old]);
        expect(queue.pendingCount, 0);
      });

      test('deleting it while the reply is awaited removes it too', () async {
        cloud.duringMetadata = () =>
            unawaited(queue.cancel('prod-1', 'line-1'));
        await enqueue();
        await queue.processQueue();
        await settle();
        expect(cloud.savedUrls, hasLength(1));
        expect(cloud.current, isEmpty);
        expect(queue.pendingCount, 0);
      });
    });

    group('a take found missing by a sync', () {
      late CloudUploader cloud;
      late ProductionRepository repository;
      late List<String> problems;
      late bool lookupFails;

      SyncQueue launch() => SyncQueue.forTesting(
        cloud,
        database: db,
        persistence: SyncQueue.databasePersistence(db),
        currentUserId: () => me,
        deleteFromCloud: (row) async {
          deleted.add(row.audioUrl);
          cloud.current.removeWhere((_, url) => url == row.audioUrl);
        },
        takeInCloudAt: (job) async => lookupFails
            ? throw Exception('connection closed')
            : cloud.recordedAt[job.lineId],
      )..onSuperseded = ((job) => problems.add(job.recordingId!));

      setUp(() async {
        problems = [];
        lookupFails = false;
        uploader = cloud = CloudUploader();
        queue = launch();
        repository = ProductionRepository(db, accountNamespace: 'me');
        await db.customStatement(
          'INSERT INTO productions (id, title, organizer_id, '
          "account_namespace) VALUES ('prod-1', 'Hamlet', 'me', 'me')",
        );
      });

      Future<Recording> record(
        String id, {
        DateTime? at,
        String line = 'line-1',
      }) async {
        final take = Recording(
          id: id,
          scriptLineId: line,
          character: 'HAMLET',
          localPath: await makeAudioFile(id),
          durationMs: 1,
          recordedAt: at ?? DateTime.now(),
        );
        await repository.saveRecording('prod-1', take);
        return take;
      }

      Future<void> found(Recording take) => queue.enqueueMissing(
        account: 'me',
        productionId: 'prod-1',
        take: take,
      );

      /// The app ends here and starts again.
      Future<void> restart() async {
        await queue.flushPersistence();
        queue.stop();
        queue = launch();
        await queue.processQueue();
        await queue.retryNow();
        await pumpEventQueue();
        await queue.processQueue();
      }

      test('is sent once, however often it is found', () async {
        final take = await record('take');
        cloud.ready = false;
        await found(take);
        await found(take);
        expect(queue.pending.single.recordingId, 'take');
        cloud.ready = true;
        await queue.processQueue();
        expect(cloud.uploads, hasLength(1));

        await repository.markRecordingUploaded('prod-1', 'line-1', 'https://x');
        await found(take); // read before the upload was finished
        expect(queue.pendingCount, 0);
      });

      test('does not take the place of a newer one', () async {
        final old = await record('old', at: DateTime(2026));
        cloud.ready = false;
        final fresh = await record('fresh');
        await found(fresh);
        await found(old);
        expect(queue.pending.single.recordingId, 'fresh');
      });

      test('is not sent when it was deleted meanwhile', () async {
        final take = await record('take');
        cloud.onUploadStarted = (_) =>
            unawaited(repository.deleteRecording('take'));
        await found(take);
        await queue.processQueue();
        await pumpEventQueue();
        await queue.processQueue();
        expect(cloud.savedUrls, isEmpty);
        expect(cloud.discardedUrls, hasLength(1));
        expect(queue.pendingCount, 0);

        await found(take);
        expect(queue.pendingCount, 0);
      });

      test('deleted right before the app closed, with the reply lost, is '
          'removed for the cast', () async {
        cloud.loseReply = true;
        await found(await record('take'));
        await queue.processQueue();
        final url = cloud.current['line-1'];
        expect(url, isNotNull);

        await repository.deleteRecording('take'); // and no more than that
        await restart();
        expect(cloud.current, isEmpty);
        expect(deleted, [url]);
        expect(queue.pendingCount, 0);
      });

      test('given up for the old one, with the reply lost, gives way to it '
          'after a restart', () async {
        cloud.loseReply = true;
        await found(await record('rejected'));
        await queue.processQueue();
        final rejected = cloud.current['line-1'];

        final kept = await record('kept');
        await restart();
        expect(cloud.current.values, isNot(contains(rejected)));
        await found(kept); // the next sync
        await queue.processQueue();
        expect(cloud.uploads.last.recordingId, 'kept');
        expect(cloud.current['line-1'], isNotNull);
        expect(queue.pendingCount, 0);
      });

      for (final restarted in [false, true]) {
        test('stays with the cast when its production was left '
            '(app restarted: $restarted)', () async {
          cloud.loseReply = true;
          await found(await record('take'));
          await queue.processQueue();
          expect(queue.pendingCount, 1);
          await repository.deleteProduction('prod-1');
          restarted ? await restart() : await queue.retryNow();
          await pumpEventQueue();
          expect(cloud.current, isNotEmpty);
          expect(deleted, isEmpty);
          expect(queue.pendingCount, 0);
        });
      }

      test('waits for takes recorded after it, also after a restart', () async {
        cloud.ready = false;
        await found(await record('a', line: 'line-a'));
        await found(await record('b', line: 'line-b'));
        await restart();
        final fresh = await record('fresh', line: 'line-c');
        queue.enqueue(
          account: 'me',
          productionId: 'prod-1',
          characterName: 'HAMLET',
          lineId: 'line-c',
          recordingId: 'fresh',
          localPath: fresh.localPath,
          durationMs: 1,
        );
        cloud.ready = true;
        await queue.processQueue();
        expect(cloud.uploads.map((job) => job.recordingId), [
          'fresh',
          'a',
          'b',
        ]);
      });

      test('goes up again when another device replaced it and the reply was '
          'lost', () async {
        cloud.loseReply = true;
        await found(await record('take', at: DateTime(2026)));
        await queue.processQueue();
        cloud
          ..gone.add(cloud.current['line-1']!)
          ..current['line-1'] = 'https://cloud.example/other.m4a'
          ..recordedAt['line-1'] = DateTime(2026, 2);
        await queue.retryNow();
        await queue.retryNow();
        expect(cloud.uploads, hasLength(2));
        expect(problems, ['take']);
        expect(queue.pendingCount, 0);
      });

      group('while the cloud has a later one', () {
        late List<String> shared;
        setUp(() {
          shared = [];
          queue.onUploaded = (job, url) async => shared.add(url);
        });

        test('is not marked as shared, and the actor is told', () async {
          cloud.recordedAt['line-1'] = DateTime.now().subtract(
            const Duration(hours: 1),
          );
          queue.onRunEnded = () => problems.add('that is all');
          await found(await record('take', at: DateTime(2026)));
          await queue.processQueue();
          expect(problems, ['take', 'that is all']);
          expect(shared, isEmpty);
          expect(queue.pendingCount, 0);
        });

        test('goes up as the latest when made just now, by a clock that is '
            'behind', () async {
          final before = cloud.recordedAt['line-1'] = DateTime.now().add(
            const Duration(minutes: 5),
          );
          await found(await record('take'));
          await queue.processQueue();
          expect(problems, isEmpty);
          expect(shared, [cloud.current['line-1']]);
          expect(cloud.recordedAt['line-1']!.isAfter(before), isTrue);
          final stored = (await repository.getRecordings('prod-1'))['line-1']!;
          expect(
            stored.recordedAt.difference(before).inSeconds.abs(),
            lessThan(2),
          );
        });

        test('goes up again when the connection drops after it was refused, '
            'as its file is gone', () async {
          cloud.recordedAt['line-1'] = DateTime.now().add(
            const Duration(minutes: 5),
          );
          lookupFails = true;
          await found(await record('take'));
          await queue.processQueue();
          await queue.flushPersistence();
          final stored = await SyncQueue.databasePersistence(db).load();
          expect(stored.single.job.remoteUrl, isNull);

          lookupFails = false;
          await queue.retryNow();
          expect(
            cloud.gone,
            hasLength(2),
          ); // refused once more, then the latest
          expect(shared, [cloud.current['line-1']]);
          expect(queue.pendingCount, 0);
        });

        for (final (name, recorded, queued, other, latest) in [
          ('a minute is the latest', 1, 1, 60, true),
          ('about as long as the clock is off may be older', 1, 1, 1, false),
          ('longer may be older, however slow the clock', 10, 10, 60, false),
          ('is not when it was queued late', 10, 1, 60, false),
        ]) {
          test('a take that waited in the queue $name', () async {
            final now = DateTime.now();
            cloud.recordedAt['line-1'] = now.add(Duration(minutes: other));
            final take = await record(
              'take',
              at: now.subtract(Duration(minutes: recorded)),
            );
            queue.stop();
            await SyncQueue.databasePersistence(db).upsert(
              SyncJob(
                id: 'job',
                productionId: 'prod-1',
                characterName: 'HAMLET',
                lineId: 'line-1',
                recordingId: 'take',
                userId: 'me',
                localPath: take.localPath,
                durationMs: 1,
                createdAt: now.subtract(Duration(minutes: queued)),
                recordedAt: take.recordedAt,
              ),
              PersistedSyncJobState.pending,
            );
            queue = launch();
            await queue.processQueue();
            expect(problems, latest ? isEmpty : ['take']);
            expect(cloud.current, latest ? isNotEmpty : isEmpty);
            expect(queue.pendingCount, 0);
          });
        }

        test('but not when it may be older', () async {
          cloud.recordedAt['line-1'] = DateTime.now().add(
            const Duration(minutes: 5),
          );
          await found(
            await record(
              'take',
              at: DateTime.now().subtract(const Duration(hours: 1)),
            ),
          );
          await queue.processQueue();
          expect(problems, ['take']);
          expect(cloud.current, isEmpty);
        });
      });
    });

    test('a delete that cannot be crossed off neither spins nor holds up '
        'uploads', () async {
      var tries = 0;
      queue = SyncQueue.forTesting(
        uploader,
        database: db,
        currentUserId: () => me,
        deleteFromCloud: (row) async {
          // A queue that spins leaves no time for the test to end.
          if (++tries > 20) uploader.ready = false;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        },
      );
      for (final operation in ['UPDATE', 'DELETE']) {
        await db.customStatement(
          'CREATE TRIGGER full_$operation '
          'BEFORE $operation ON recording_delete_outbox '
          "BEGIN SELECT RAISE(ABORT, 'disk is full'); END",
        );
      }
      await queue.deleteFromCloud(
        productionId: 'prod-1',
        lineId: 'line-1',
        audioUrl: 'https://x/recordings/a.m4a',
      );
      await enqueue('line-2');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(uploader.uploads, hasLength(1));
      expect(tries, lessThan(4));
      expect(await queue.pendingCloudDeletes(), hasLength(1));
    });

    test(
      'an outbox that cannot be read is not tried without a pause',
      () async {
        var reads = 0;
        queue = SyncQueue.forTesting(
          uploader,
          database: db,
          persistenceRetryDelay: const Duration(seconds: 1),
          currentUserId: () {
            if (++reads > 50) uploader.ready = false; // as above
            return me;
          },
        );
        await enqueue();
        await db.customStatement('DROP TABLE recording_delete_outbox');
        reads = 0;
        unawaited(queue.processQueue());
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(reads, lessThan(20));
      },
    );

    group('when a production is removed', () {
      Future<List<String>> rows() async => [
        for (final row in await db.loadSyncQueueRows()) row.key,
      ];
      late List<String> problems;

      setUp(() {
        problems = [];
        queue =
            SyncQueue.forTesting(
                uploader,
                database: db,
                persistence: SyncQueue.databasePersistence(db),
                currentUserId: () => me,
              )
              ..onFileMissing = ((job) => problems.add(job.lineId))
              ..onGaveUp = ((job, _) => problems.add(job.lineId));
      });

      test('its uploads go with it, waiting and failed ones', () async {
        uploader.failUpload = true;
        await enqueue();
        await queue.processQueue();
        uploader.ready = false;
        await enqueue('line-2');
        queue.enqueue(
          productionId: 'prod-10',
          characterName: 'HAMLET',
          lineId: 'line-1',
          localPath: await makeAudioFile('other'),
          durationMs: 1,
        );
        await queue.forgetProduction('prod-1');
        expect(queue.pending.single.productionId, 'prod-10');
        expect(queue.failed, isEmpty);
        expect(await rows(), ['prod-10/line-1/me']);
        await File('${tempDir.path}/line-1.m4a').delete();
        uploader.ready = true;
        await queue.retryNow();
        expect(problems, isEmpty);
      });

      test('nobody is told that its files are missing', () async {
        queue.onFileMissing = null; // nobody is listening yet
        await enqueue();
        await File('${tempDir.path}/line-1.m4a').delete();
        await queue.processQueue();
        await queue.forgetProduction('prod-1');
        queue.onFileMissing = (job) => problems.add(job.lineId);
        await queue.processQueue();
        expect(problems, isEmpty);
      });

      test('a running upload does not come back', () async {
        uploader.onUploadStarted = (_) =>
            unawaited(queue.forgetProduction('prod-1'));
        await enqueue();
        await queue.processQueue();
        await pumpEventQueue();
        expect(uploader.savedUrls, isEmpty);
        expect(uploader.discardedUrls, hasLength(1));
        expect(queue.pendingCount, 0);
        expect(await rows(), isEmpty);
      });

      test('nor does one whose file cannot be discarded', () async {
        uploader
          ..failDiscard = true
          ..onUploadStarted = (_) =>
              unawaited(queue.forgetProduction('prod-1'));
        await enqueue();
        await queue.processQueue();
        await queue.retryNow();
        expect(queue.pendingCount, 0);
        expect(await rows(), isEmpty);
      });

      test('somebody who leaves keeps their hands off the others', () async {
        uploader.ready = false;
        await enqueue();
        me = 'someone';
        await enqueue();
        await queue.forgetProduction('prod-1', onlyUser: 'someone');
        expect(queue.pending.single.userId, 'me');
        expect(await rows(), ['prod-1/line-1/me']);
      });
    });

    test(
      'a take made after the session ended stays with its account',
      () async {
        uploader.ready = false;
        queue.start();
        me = null; // expired
        await enqueue();
        expect(queue.pending.single.userId, 'me');
        me = 'someone';
        uploader.ready = true;
        await queue.processQueue();
        expect(uploader.uploads, isEmpty);
      },
    );

    test('a job without an account belongs to whoever recorded it', () async {
      await db.customStatement(
        'INSERT INTO recordings (id, production_id, script_line_id, '
        'character, local_path, duration_ms, owner) '
        "VALUES ('take', 'prod-1', 'line-1', 'HAMLET', 'x', 1, 'someone')",
      );
      me = null;
      queue.enqueue(
        productionId: 'prod-1',
        characterName: 'HAMLET',
        lineId: 'line-1',
        recordingId: 'take',
        localPath: await makeAudioFile('line-1'),
        durationMs: 1,
      );
      me = 'me';
      await queue.processQueue();
      expect(uploader.uploads, isEmpty);
      me = 'someone';
      await queue.processQueue();
      expect(uploader.uploads, hasLength(1));
    });

    test('a cleanup that keeps failing never warns about a take', () async {
      final warnings = <SyncJob>[];
      queue.onGaveUp = (job, _) => warnings.add(job);
      uploader
        ..failDiscard = true
        ..onUploadStarted = (_) => unawaited(queue.cancel('prod-1', 'line-1'));
      await enqueue();
      for (var i = 0; i < 7; i++) {
        await queue.retryNow();
      }
      expect(warnings, isEmpty);
      expect(queue.pendingCount, 1);
      uploader.failDiscard = false;
      await queue.retryNow();
      expect(queue.pendingCount, 0);
    });
  });

  test('a take whose file is gone is reported, also after a restart', () async {
    final persistPath = '${tempDir.path}/sync_queue.json';
    final path = await makeAudioFile('line-1');
    final before = SyncQueue.forTesting(uploader, persistPath: persistPath);
    uploader.ready = false;
    before.enqueue(
      productionId: 'prod-1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: path,
      durationMs: 1,
    );
    await before.flushPersistence();
    before.reset();
    await File(path).delete();

    final missing = <String>[];
    queue = SyncQueue.forTesting(uploader, persistPath: persistPath);
    await queue.processQueue(); // read before anybody listens
    queue.onFileMissing = (job) => missing.add(job.lineId);
    await queue.processQueue();
    expect(missing, ['line-1']);
  });

  test("a take made after signing out is nobody's yet", () async {
    String? me = 'me';
    queue = SyncQueue.forTesting(uploader, currentUserId: () => me)..start();
    uploader.ready = false;
    await queue.teardownAccount();
    me = null;
    queue.enqueue(
      productionId: 'prod-1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: await makeAudioFile('line-1'),
      durationMs: 1,
    );
    expect(queue.pending.single.userId, isNull);
  });

  test('starting again after a sign-out resumes failed takes', () async {
    final connectivity = StreamController<List<ConnectivityResult>>.broadcast();
    addTearDown(connectivity.close);
    queue = SyncQueue.forTesting(
      uploader,
      connectivityChanges: connectivity.stream,
    )..start();
    uploader.failUpload = true;
    queue.enqueue(
      productionId: 'prod-1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: await makeAudioFile('line-1'),
      durationMs: 1,
    );
    await queue.processQueue();
    expect(queue.failed, hasLength(1));

    await queue.teardownAccount();
    uploader.failUpload = false;
    connectivity.add([ConnectivityResult.wifi]);
    await pumpEventQueue();
    expect(uploader.uploads, isEmpty, reason: 'signed out');

    queue.start();
    await pumpEventQueue();
    expect(uploader.uploads, hasLength(1));
  });

  test('giving up is not final: retryNow starts over', () async {
    uploader.failUpload = true;
    queue.enqueue(
      productionId: 'prod-1',
      characterName: 'HAMLET',
      lineId: 'line-1',
      localPath: await makeAudioFile('line-1'),
      durationMs: 1,
    );
    for (var i = 0; i < 6; i++) {
      await queue.retryNow();
    }
    uploader.failUpload = false;
    await queue.retryNow();
    expect(uploader.uploads, hasLength(1));
    expect(queue.pendingCount, 0);
  });
}
