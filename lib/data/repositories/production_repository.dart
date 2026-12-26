import 'dart:io';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';

import '../database/app_database.dart';
import '../models/cast_member_model.dart' as models;
import '../models/production_models.dart' as models;
import '../models/script_models.dart' as models;
import '../models/script_sync_models.dart';
import '../services/debug_log_service.dart';
import '../services/recording_paths.dart';
import 'script_backup.dart';
import 'script_files.dart';

const guestAccountNamespace = '__guest__';

/// Repository bridging the Drift database with app-level model objects.
/// Handles conversions between Drift table rows and domain models.
class ProductionRepository {
  final AppDatabase _db;
  final String accountNamespace;
  final Future<void> Function(String path) _deleteRecordingFile;
  final Future<String> Function(String path) _resolveRecordingPath;

  ProductionRepository(
    this._db, {
    this.accountNamespace = guestAccountNamespace,
    Future<void> Function(String path)? deleteRecordingFile,
    Future<String> Function(String path)? resolveRecordingPath,
  }) : _deleteRecordingFile =
           deleteRecordingFile ?? _deleteRecordingFileFromDisk,
       _resolveRecordingPath = resolveRecordingPath ?? RecordingPaths.locate;

  static Future<void> _deleteRecordingFileFromDisk(String path) async {
    final file = File(path);
    if (await file.exists()) await file.delete();
  }

  // ── Productions ─────────────────────────────────────

  Future<List<models.Production>> getAllProductions() async {
    final rows = await _db.getAllProductions(accountNamespace);
    return rows.map(_productionFromRow).toList();
  }

  Stream<List<models.Production>> watchAllProductions() {
    return _db
        .watchAllProductions(accountNamespace)
        .map((rows) => rows.map(_productionFromRow).toList());
  }

  Future<void> saveProduction(models.Production production) async {
    await _db.insertProduction(_productionCompanion(production));
  }

  Future<void> saveProductionPendingCloudCreate(
    models.Production production,
  ) async {
    await _db.insertProductionWithCloudCreate(_productionCompanion(production));
  }

  ProductionsCompanion _productionCompanion(models.Production production) =>
      ProductionsCompanion(
        id: Value(production.id),
        accountNamespace: Value(accountNamespace),
        title: Value(production.title),
        organizerId: Value(production.organizerId),
        status: Value(production.status.name),
        scriptPath: Value(production.scriptPath),
        locale: Value(production.locale),
        joinCode: Value(production.joinCode),
        createdAt: Value(production.createdAt),
      );

  /// Remove a production from this device. With [forEveryone] false the user
  /// only left it: what other accounts on this device have in it stays, and
  /// this returns false because the production is still here for them.
  Future<bool> deleteProduction(String id, {bool forEveryone = true}) async {
    final recordings = forEveryone
        ? await _db.getRecordingsForProduction(id)
        : await _db.getRecordingsOf(id, accountNamespace);
    final paths = [
      for (final recording in recordings)
        await _resolveRecordingPath(recording.localPath),
    ];

    // The relational state is the source of truth and commits atomically.
    // Files are only unlinked after commit so a failed transaction leaves a
    // completely usable production.
    var gone = true;
    if (forEveryone) {
      await _db.deleteProductionWithRelations(id);
    } else {
      gone = await _db.leaveProduction(id, accountNamespace);
    }

    try {
      if (gone) await ScriptBackup.delete(id);
    } catch (error) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Production deletion committed, but its script backup remains',
        error,
      );
    }
    try {
      if (gone) await deleteScriptFiles(id);
    } catch (error) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Production deletion committed, but its script files remain',
        error,
      );
    }
    for (final path in paths) {
      try {
        await _deleteRecordingFile(path);
      } catch (error) {
        DebugLogService.instance.logError(
          LogCategory.error,
          'Production deletion committed, but recording cleanup failed: $path',
          error,
        );
      }
    }
    return gone;
  }

  /// Remove what this account still has in productions that belong to other
  /// accounts on this device: its takes, and its unsent changes. Returns the
  /// files of those takes that could not be deleted.
  Future<List<String>> forgetAccount() async {
    final kept = <String>[];
    for (final stored in await _db.forgetAccount(accountNamespace)) {
      final path = await _resolveRecordingPath(stored);
      try {
        await _deleteRecordingFile(path);
      } catch (_) {
        kept.add(path);
      }
    }
    return kept;
  }

  Future<models.Production?> getProduction(String id) async {
    final row = await _db.getProduction(id, accountNamespace);
    return row == null ? null : _productionFromRow(row);
  }

  Future<List<ProductionCloudCreateRow>> getProductionCloudCreates() =>
      _db.loadProductionCloudCreates(account: accountNamespace);

  /// Turn a production made while signed out into one of [production]'s
  /// organizer, and queue everything the cloud needs for it: the production,
  /// its script and its open invitations. All of it or none.
  Future<void> shareLocalProduction(
    models.Production production,
    List<models.CastMemberModel> invitations,
  ) => _db.transaction(() async {
    await saveProductionPendingCloudCreate(production);
    if (invitations.isNotEmpty) await savePendingCastInvitations(invitations);
    if ((await _db.getScriptLines(production.id)).isNotEmpty) {
      await _db.addScriptPush(production.id, production.organizerId);
    }
  });

  Future<void> markProductionCloudCreateFailed(
    String productionId,
    Object error,
  ) => _db.markProductionCloudCreateFailed(productionId, error);

  Future<void> setJoinCode(String productionId, String joinCode) =>
      _db.setJoinCode(productionId, joinCode);

  Future<void> markProductionCloudCreateSynced(String productionId) =>
      _db.markProductionCloudCreateSynced(productionId);

  Future<void> markProductionCloudDeletionPending(String productionId) =>
      _db.markProductionCloudDeletionPending(productionId);

  Future<void> resumeProductionCloudCreate(String productionId) =>
      _db.resumeProductionCloudCreate(productionId);

  Future<void> cancelProductionCloudCreate(String productionId) =>
      _db.cancelProductionCloudCreate(productionId);

  models.Production _productionFromRow(Production row) {
    return models.Production(
      id: row.id,
      title: row.title,
      organizerId: row.organizerId ?? '',
      status: models.ProductionStatus.values.byName(row.status),
      scriptPath: row.scriptPath,
      locale: row.locale,
      joinCode: row.joinCode,
      createdAt: row.createdAt,
    );
  }

  // ── Cast Members ───────────────────────────────────

  Future<List<models.CastMemberModel>> getCastMembers(
    String productionId,
  ) async {
    final rows = await _db.getCastForProduction(productionId);
    return rows.map(_castMemberFromRow).toList();
  }

  Future<void> saveCastMember(models.CastMemberModel member) async {
    await _db.insertCastMember(_castCompanion(member));
  }

  CastMembersCompanion _castCompanion(models.CastMemberModel member) =>
      CastMembersCompanion(
        id: Value(member.id),
        productionId: Value(member.productionId),
        userId: Value(member.userId),
        characterName: Value(member.characterName),
        displayName: Value(member.displayName),
        role: Value(member.role.name),
        invitedAt: Value(member.invitedAt ?? DateTime.now()),
        joinedAt: Value(member.joinedAt),
      );

  Future<void> deleteCastMember(String id) async {
    await _db.deleteCastMember(id);
  }

  Future<void> savePendingCastInvitations(
    List<models.CastMemberModel> members,
  ) async {
    await _db
        .saveCastMembersWithInvitations(members.map(_castCompanion).toList(), [
          for (final member in members)
            PendingCastInvitationRow(
              localMemberId: member.id,
              productionId: member.productionId,
              characterName: member.characterName,
              displayName: member.displayName,
              contactInfo: member.contactInfo,
              role: member.role.name,
              createdAt: member.invitedAt ?? DateTime.now(),
            ),
        ]);
  }

  Future<List<PendingCastInvitationRow>> getPendingCastInvitations({
    String? productionId,
  }) => _db.loadPendingCastInvitations(
    productionId: productionId,
    account: accountNamespace,
  );

  Future<void> markCastInvitationFailed(String localMemberId, Object error) =>
      _db.markCastInvitationFailed(localMemberId, error);

  Future<void> reconcileCastInvitation(
    String localMemberId,
    models.CastMemberModel cloudMember,
  ) => _db.reconcileCastInvitation(localMemberId, _castCompanion(cloudMember));

  Future<void> reconcileCastInvitations(
    List<({String localMemberId, models.CastMemberModel cloudMember})>
    reconciliations,
  ) => _db.reconcileCastInvitations(
    [for (final item in reconciliations) item.localMemberId],
    [for (final item in reconciliations) _castCompanion(item.cloudMember)],
  );

  models.CastMemberModel _castMemberFromRow(CastMember row) {
    return models.CastMemberModel(
      id: row.id,
      productionId: row.productionId,
      userId: row.userId,
      characterName: row.characterName,
      displayName: row.displayName,
      role: models.CastRole.values.byName(row.role),
      invitedAt: row.invitedAt,
      joinedAt: row.joinedAt,
    );
  }

  // ── Script Lines ────────────────────────────────────

  Future<List<models.ScriptLine>> getScriptLines(String productionId) async {
    final rows = await _db.getScriptLines(productionId);
    return rows.map(_scriptLineFromRow).toList();
  }

  Future<void> saveScriptLines(
    String productionId,
    List<models.ScriptLine> lines,
  ) async {
    // One transaction: a crash/throw part-way would otherwise leave the
    // production with part of its script (permanent data loss).
    await _db.transaction(() async {
      await _captureBaseline(productionId);
      await _writeScriptLines(productionId, lines);
    });
  }

  /// Write only the lines that differ from what is stored. The position in
  /// [lines] is stored as the order, so two lines can never share one.
  ///
  /// A line belongs to one production. An earlier version could store some
  /// under the wrong one; only the cloud is trusted to [takeOver] those.
  Future<void> _writeScriptLines(
    String productionId,
    List<models.ScriptLine> lines, {
    bool takeOver = false,
  }) async {
    final stored = {
      for (final row in await _db.getScriptLines(productionId)) row.id: row,
    };
    final changed = <ScriptLinesCompanion>[];
    final added = <String>[];
    final kept = <String>{};
    for (final (index, line) in lines.indexed) {
      if (!kept.add(line.id)) {
        throw StateError('Script line ${line.id} occurs twice');
      }
      final row = ScriptLine(
        id: line.id,
        productionId: productionId,
        act: line.act,
        scene: line.scene,
        lineNumber: line.lineNumber,
        orderIndex: index,
        character: line.character,
        lineText: line.text,
        lineType: line.lineType.name,
        stageDirection: line.stageDirection,
        ocrConfidence: line.ocrConfidence,
        sourcePage: line.sourcePage,
        sourceLineOnPage: line.sourceLineOnPage,
        multiCharacters: line.multiCharacters.join(','),
      );
      final before = stored[line.id];
      if (before == null) added.add(line.id);
      if (before != row) changed.add(row.toCompanion(false));
    }
    final foreign = await _db.findForeignScriptLines(productionId, added);
    if (foreign.isNotEmpty && !takeOver) {
      throw StateError(
        '${foreign.length} script lines belong to another production',
      );
    }
    final removed = stored.keys.whereNot(kept.contains).toList();
    if (removed.isNotEmpty) await _db.deleteScriptLines(removed);
    if (changed.isNotEmpty) await _db.insertScriptLines(changed);
  }

  /// Save an edited script: lines and scenes together, and, when it has to
  /// reach the cloud, the note that it still must. [account] is the organizer
  /// who will push it, or null for scripts that are not pushed.
  ///
  /// Nothing is noted when the script is what the cloud already has. Returns
  /// false, and stores nothing, when another account on this device has edits
  /// that are not in the cloud yet.
  Future<bool> saveEditedScript(
    String productionId,
    List<models.ScriptLine> lines,
    List<models.ScriptScene> scenes, {
    required String? account,
  }) => _db.transaction(() async {
    final unsent = await getScriptPush(productionId);
    if (unsent != null && unsent.account != account) {
      DebugLogService.instance.log(
        LogCategory.general,
        'Script not stored: another account on this device has unsent edits',
      );
      return false;
    }
    if (account != null) await _captureBaseline(productionId);
    await _writeScriptLines(productionId, lines);
    await _writeScenes(productionId, scenes);
    final synced = (await getScriptSyncState(productionId))?.content;
    final content = ScriptContent.of(lines, scenes);
    if (account == null) {
      // The organizer may use this device too. Without a known cloud version
      // they are asked before edits that are not theirs reach the cast.
      if (synced != null && !content.isUnchangedIn(synced)) {
        await _db.removeScriptSyncState(productionId);
      }
      return true;
    }
    if (unsent == null &&
        synced != null &&
        synced.sameLines(content) &&
        synced.scenes == content.scenes) {
      return true;
    }
    await _db.addScriptPush(productionId, account);
    return true;
  });

  /// Scripts saved by a version that kept no sync state: what is stored before
  /// the first change is the best guess of what the cloud has. The first push
  /// checks it.
  Future<void> _captureBaseline(String productionId) async {
    if (await _db.loadScriptSyncState(productionId) != null) return;
    final before = await getScriptLines(productionId);
    if (before.isEmpty) return;
    await _saveSyncState(
      productionId,
      ScriptSyncState(
        content: ScriptContent.of(before, await getScenes(productionId)),
      ),
    );
  }

  /// Whether [productionId] has any of the lines [ids].
  Future<bool> hasAnyScriptLine(String productionId, Iterable<String> ids) =>
      _db.hasAnyScriptLine(productionId, ids.toList());

  /// Store a script exactly as the cloud has it.
  ///
  /// Returns false and stores nothing when another account on this device has
  /// edits to this script that are not in the cloud yet.
  Future<bool> saveSyncedScript(
    String productionId,
    List<models.ScriptLine> lines,
    List<models.ScriptScene> scenes, {
    required String account,
    required String? revision,
    required ScriptContent content,
  }) => _db.transaction(() async {
    final unsynced = await getScriptPush(productionId);
    if (unsynced != null && unsynced.account != account) return false;
    await _writeScriptLines(productionId, lines, takeOver: true);
    await _writeScenes(productionId, scenes);
    await _saveSyncState(
      productionId,
      ScriptSyncState(revision: revision, content: content),
    );
    await _db.removeScriptPush(productionId);
    return true;
  });

  Future<ScriptPushRow?> getScriptPush(String productionId) async =>
      (await _db.loadScriptPushes(productionId: productionId)).firstOrNull;

  /// Scripts [account] saved on this device that the cloud does not have yet.
  Future<List<ScriptPushRow>> getScriptPushes(String account) =>
      _db.loadScriptPushes(account: account);

  Future<int> addScriptPush(String productionId, String account) =>
      _db.addScriptPush(productionId, account);

  Future<void> markScriptPushFailed(String productionId, Object error) =>
      _db.markScriptPushFailed(productionId, error);

  Future<ScriptSyncState?> getScriptSyncState(String productionId) async {
    final row = await _db.loadScriptSyncState(productionId);
    if (row == null) return null;
    return ScriptSyncState(
      revision: row.revision,
      content: ScriptContent.decode(row.content),
      inFlight: ScriptContent.decode(row.inFlight),
    );
  }

  Future<void> saveScriptSyncState(
    String productionId,
    ScriptSyncState state,
  ) => _saveSyncState(productionId, state);

  Future<void> _saveSyncState(String productionId, ScriptSyncState state) =>
      _db.saveScriptSyncState(
        productionId,
        ScriptSyncStateRow(
          revision: state.revision,
          content: state.content?.encode(),
          inFlight: state.inFlight?.encode(),
        ),
      );

  /// The cloud now has [content] as [revision]. Edits saved after [version]
  /// stay in the outbox.
  Future<void> markScriptPushed(
    String productionId, {
    required int version,
    required String? revision,
    required ScriptContent content,
  }) => _db.transaction(() async {
    await _saveSyncState(
      productionId,
      ScriptSyncState(revision: revision, content: content),
    );
    await _db.removeScriptPush(productionId, version: version);
  });

  models.ScriptLine _scriptLineFromRow(ScriptLine row) {
    return models.ScriptLine(
      id: row.id,
      act: row.act,
      scene: row.scene,
      lineNumber: row.lineNumber,
      orderIndex: row.orderIndex,
      character: row.character,
      text: row.lineText,
      lineType: models.LineType.values.byName(row.lineType),
      stageDirection: row.stageDirection,
      ocrConfidence: row.ocrConfidence,
      sourcePage: row.sourcePage,
      sourceLineOnPage: row.sourceLineOnPage,
      multiCharacters: row.multiCharacters.isEmpty
          ? const []
          : row.multiCharacters.split(','),
    );
  }

  // ── Scenes ──────────────────────────────────────────

  Future<List<models.ScriptScene>> getScenes(String productionId) async {
    final rows = await _db.getScenesForProduction(productionId);
    return rows.map(_sceneFromRow).toList();
  }

  Future<void> saveScenes(
    String productionId,
    List<models.ScriptScene> scenes,
  ) async {
    // Delete + reinsert must be atomic (same guarantee saveScriptLines
    // makes): a crash between the two would permanently lose every scene.
    await _db.transaction(() => _writeScenes(productionId, scenes));
  }

  Future<void> _writeScenes(
    String productionId,
    List<models.ScriptScene> scenes,
  ) async {
    final companions = scenes
        .asMap()
        .entries
        .map(
          (e) => ScenesCompanion(
            id: Value(e.value.id),
            productionId: Value(productionId),
            sceneName: Value(e.value.sceneName),
            act: Value(e.value.act),
            location: Value(e.value.location),
            description: Value(e.value.description),
            startLineIndex: Value(e.value.startLineIndex),
            endLineIndex: Value(e.value.endLineIndex),
            sortOrder: Value(e.key),
            characters: Value(e.value.characters.join(',')),
          ),
        )
        .toList();
    await _db.deleteScenesForProduction(productionId);
    await _db.insertScenes(companions);
  }

  models.ScriptScene _sceneFromRow(Scene row) {
    return models.ScriptScene(
      id: row.id,
      act: row.act,
      sceneName: row.sceneName,
      location: row.location,
      description: row.description,
      startLineIndex: row.startLineIndex,
      endLineIndex: row.endLineIndex,
      characters: row.characters.isEmpty ? [] : row.characters.split(','),
    );
  }

  // ── Recordings ──────────────────────────────────────

  Future<Map<String, models.Recording>> getRecordings(
    String productionId,
  ) async {
    final rows = await _db.getRecordingsOf(productionId, accountNamespace);
    final map = <String, models.Recording>{};
    for (final row in rows) {
      map[row.scriptLineId] = _recordingFromRow(
        row,
        await _resolveRecordingPath(row.localPath),
      );
    }
    return map;
  }

  Future<void> saveRecording(
    String productionId,
    models.Recording recording,
  ) async {
    await _db.insertRecording(
      RecordingsCompanion(
        id: Value(recording.id),
        productionId: Value(productionId),
        scriptLineId: Value(recording.scriptLineId),
        character: Value(recording.character),
        localPath: Value(recording.localPath),
        remoteUrl: Value(recording.remoteUrl),
        durationMs: Value(recording.durationMs),
        recordedAt: Value(recording.recordedAt),
        superseded: Value(recording.superseded),
      ),
      accountNamespace: accountNamespace,
    );
  }

  /// Returns the cloud URL the take had by now; an upload may have finished
  /// just before.
  Future<String?> deleteRecording(String id) => _db.transaction(() async {
    final url = (await _db.getRecording(id))?.remoteUrl;
    await _db.deleteRecording(id);
    return url;
  });

  /// Queue the deletion of a take's cloud copy, so it happens even if the app
  /// is offline or closed right after.
  Future<void> addRecordingDelete(RecordingDeleteRow row) =>
      _db.addRecordingDelete(row);

  Future<void> markRecordingSuperseded(String id) =>
      _db.markRecordingSuperseded(id);

  /// Persist the remote URL when the local take has not been superseded.
  Future<bool> markRecordingUploaded(
    String productionId,
    String scriptLineId,
    String remoteUrl, {
    String? expectedRecordingId,
    DateTime? expectedRecordedAt,
  }) async {
    final changed = await _db.markRecordingUploaded(
      productionId,
      scriptLineId,
      remoteUrl,
      expectedRecordingId: expectedRecordingId,
      expectedRecordedAt: expectedRecordedAt,
    );
    final guarded = expectedRecordingId != null || expectedRecordedAt != null;
    if (changed > 1 || (changed == 0 && !guarded)) {
      throw StateError(
        'Expected one recording for $productionId/$scriptLineId, '
        'updated $changed',
      );
    }
    return changed == 1;
  }

  models.Recording _recordingFromRow(Recording row, String localPath) {
    return models.Recording(
      id: row.id,
      scriptLineId: row.scriptLineId,
      character: row.character,
      localPath: localPath,
      remoteUrl: row.remoteUrl,
      durationMs: row.durationMs,
      recordedAt: row.recordedAt,
      superseded: row.superseded,
    );
  }
}
