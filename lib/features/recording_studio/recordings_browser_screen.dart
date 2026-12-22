import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/responsive.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/audio_level_service.dart';
import '../../data/services/playback_session.dart';
import '../../data/services/sync_queue.dart';
import '../../providers/production_providers.dart';
import '../../core/toast.dart';
import 'recording_sharing.dart';
import 'studio_recorder.dart';

/// Browse all recordings for the current production, grouped by character.
class RecordingsBrowserScreen extends ConsumerStatefulWidget {
  const RecordingsBrowserScreen({super.key});

  @override
  ConsumerState<RecordingsBrowserScreen> createState() =>
      _RecordingsBrowserScreenState();
}

class _RecordingsBrowserScreenState
    extends ConsumerState<RecordingsBrowserScreen> {
  late final AudioPlayer _player = ref.read(takePlayerFactoryProvider)();
  StreamSubscription? _playerSub;
  String? _playingLineId;
  String? _filterCharacter; // null = show all
  bool _retryingUploads = false;

  /// recording.id → whether its audio actually resolves on disk. Resolving a
  /// path hits the filesystem (and the download cache), so it can't happen in
  /// build(): tiles start optimistic and flip when the scan comes back. This
  /// used to be a hardcoded `true`, which made the missing-file indicator and
  /// the "don't try to play it" guard dead code.
  final Map<String, bool> _fileResolved = {};
  String? _scannedKey;
  int _scanGeneration = 0;

  @override
  void initState() {
    super.initState();
    _playerSub = _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        if (mounted) setState(() => _playingLineId = null);
      }
    });
  }

  @override
  void dispose() {
    _scanGeneration++;
    _playerSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  List<_RecordedLine>? _entriesCache;
  (List<ScriptLine>, Map<String, Recording>, String?)? _entriesKey;

  List<_RecordedLine> _memoEntries(
    ParsedScript script,
    Map<String, Recording> recordings,
  ) {
    if (_entriesCache != null &&
        identical(_entriesKey?.$1, script.lines) &&
        identical(_entriesKey?.$2, recordings) &&
        _entriesKey?.$3 == _filterCharacter) {
      return _entriesCache!;
    }
    final linesById = {for (final l in script.lines) l.id: l};
    final entries = <_RecordedLine>[];
    for (final entry in recordings.entries) {
      final line = linesById[entry.key];
      if (line != null &&
          (_filterCharacter == null || line.character == _filterCharacter)) {
        entries.add(_RecordedLine(line: line, recording: entry.value));
      }
    }
    entries.sort((a, b) => a.line.orderIndex.compareTo(b.line.orderIndex));
    _scanFileExistence(entries);
    _entriesKey = (script.lines, recordings, _filterCharacter);
    return _entriesCache = entries;
  }

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);
    final recordings = ref.watch(recordingsProvider);

    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Recordings')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    // Derived lists memoized on (lines, recordings, filter): every play/stop
    // tap toggles _playingLineId via setState, and rebuilding + re-sorting
    // the whole recording library per tap stuttered with hundreds of takes.
    final recordedEntries = _memoEntries(script, recordings);

    // Characters that have at least one recording
    final recordedCharacters = <String>{};
    for (final entry in recordings.values) {
      recordedCharacters.add(entry.character);
    }

    // Stats
    final totalRecordings = recordings.length;
    final totalDialogueLines = script.lines
        .where((l) => l.lineType == LineType.dialogue)
        .length;
    final totalDurationMs = recordings.values.fold<int>(
      0,
      (sum, r) => sum + r.durationMs,
    );

    final shared = isSharedProduction(ref.watch(currentProductionProvider));
    final unshared = shared
        ? recordings.values.where(_isUnsharedTake).length
        : 0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Recordings'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.pop(),
        ),
        actions: [
          if (_playingLineId != null)
            IconButton(
              icon: const Icon(Icons.stop),
              tooltip: 'Stop playback',
              onPressed: _stopPlayback,
            ),
        ],
      ),
      body: recordings.isEmpty
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.mic_off, size: 64, color: Colors.grey),
                  SizedBox(height: 16),
                  Text(
                    'No recordings yet',
                    style: TextStyle(color: Colors.grey),
                  ),
                  SizedBox(height: 8),
                  Text(
                    'Head to the Recording Studio to get started',
                    style: TextStyle(color: Colors.grey, fontSize: 12),
                  ),
                ],
              ),
            )
          : Column(
              children: [
                // Summary bar
                _buildSummary(
                  context,
                  totalRecordings,
                  totalDialogueLines,
                  totalDurationMs,
                ),
                const Divider(height: 1),
                if (unshared > 0) _buildUnsharedBanner(context, unshared),
                // Character filter chips
                if (recordedCharacters.length > 1)
                  _buildCharacterFilter(context, script, recordedCharacters),
                // Recordings list
                Expanded(
                  child: ContentConstraint(
                    maxWidth: 720,
                    child: ListView.builder(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      itemCount: recordedEntries.length,
                      itemBuilder: (context, index) => _buildRecordingTile(
                        context,
                        script,
                        recordedEntries[index],
                        shared: shared,
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  /// Resolve every listed recording's file once per list contents, off the
  /// build path. See [_fileResolved].
  void _scanFileExistence(List<_RecordedLine> entries) {
    final key = entries
        .map(
          (entry) =>
              '${entry.recording.id}\u0000${entry.recording.localPath}'
              '\u0000${entry.recording.scriptLineId}',
        )
        .join('\u0001');
    if (key == _scannedKey) return;
    _scannedKey = key;
    final generation = ++_scanGeneration;
    unawaited(() async {
      _recordingCacheIndexFuture = null;
      final resolved = await scanRecordingFiles(
        entries.map((entry) => entry.recording).toList(),
        (recording) => _resolveRecordingPath(recording),
        isCurrent: () =>
            mounted && generation == _scanGeneration && key == _scannedKey,
      );
      if (resolved == null) return;
      final missing = resolved.values.where((ok) => !ok).length;
      if (missing > 0) {
        DebugLogService.instance.log(
          LogCategory.general,
          'Recordings: $missing of ${resolved.length} recording file(s) '
          'missing on this device',
        );
      }
      setState(() {
        _fileResolved
          ..clear()
          ..addAll(resolved);
      });
    }());
  }

  Widget _buildSummary(
    BuildContext context,
    int totalRecordings,
    int totalLines,
    int totalDurationMs,
  ) {
    final duration = Duration(milliseconds: totalDurationMs);
    return Container(
      padding: const EdgeInsets.all(16),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _statColumn(context, '$totalRecordings', 'Recorded'),
          _statColumn(context, '$totalLines', 'Total Lines'),
          _statColumn(
            context,
            // A script with no dialogue lines makes this Infinity/NaN, and
            // double.toInt() THROWS on those — the whole screen went blank.
            totalLines > 0
                ? '${(totalRecordings / totalLines * 100).toInt()}%'
                : '—',
            'Coverage',
          ),
          _statColumn(context, _formatDuration(duration), 'Duration'),
        ],
      ),
    );
  }

  Widget _statColumn(BuildContext context, String value, String label) {
    // Four in a row have to share a small screen, also with large text.
    return Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          children: [
            Text(
              value,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 4),
            Text(label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }

  Widget _buildCharacterFilter(
    BuildContext context,
    ParsedScript script,
    Set<String> recordedCharacters,
  ) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          FilterChip(
            label: const Text('All'),
            selected: _filterCharacter == null,
            onSelected: (_) => setState(() => _filterCharacter = null),
          ),
          const SizedBox(width: 8),
          ...script.characters
              .where((c) => recordedCharacters.contains(c.name))
              .map((char) {
                final color = AppTheme.colorForCharacter(char.colorIndex);
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: FilterChip(
                    avatar: CircleAvatar(
                      backgroundColor: color,
                      radius: 8,
                      child: null,
                    ),
                    label: Text(char.name),
                    selected: _filterCharacter == char.name,
                    onSelected: (_) => setState(() {
                      _filterCharacter = _filterCharacter == char.name
                          ? null
                          : char.name;
                    }),
                  ),
                );
              }),
        ],
      ),
    );
  }

  Widget _buildRecordingTile(
    BuildContext context,
    ParsedScript script,
    _RecordedLine entry, {
    required bool shared,
  }) {
    final line = entry.line;
    final recording = entry.recording;
    final isPlaying = _playingLineId == line.id;

    final charIdx = script.characters.indexWhere(
      (c) => c.name == line.character,
    );
    final charColor = charIdx >= 0
        ? AppTheme.colorForCharacter(charIdx)
        : Colors.blue;
    // Optimistic until the async scan says otherwise (see [_fileResolved]);
    // the resolver, not a raw path check, decides — stale container paths and
    // cloud-cached copies still count as present.
    final fileExists = _fileResolved[recording.id] ?? true;

    return Dismissible(
      key: ValueKey(recording.id),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        margin: const EdgeInsets.only(bottom: 8),
        decoration: BoxDecoration(
          color: Colors.red,
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      confirmDismiss: (_) async =>
          await _confirmDelete(line, shared: shared) == true &&
          mounted &&
          _currentTake(recording) != null,
      onDismissed: (_) => _deleteRecording(recording),
      child: Card(
        margin: const EdgeInsets.only(bottom: 8),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: fileExists
              ? () => isPlaying
                    ? _stopPlayback()
                    : _playRecording(recording, line.id)
              : null,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                // Play/stop indicator
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: isPlaying
                        ? charColor.withValues(alpha: 0.2)
                        : Colors.grey[900],
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isPlaying ? charColor : Colors.grey[700]!,
                      width: isPlaying ? 2 : 1,
                    ),
                  ),
                  child: Icon(
                    isPlaying ? Icons.stop : Icons.play_arrow,
                    color: isPlaying ? charColor : Colors.white70,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                // Line info
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: charColor.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              line.character,
                              style: TextStyle(
                                color: charColor,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          Text(
                            '${line.act} ${line.scene}'.trim(),
                            style: TextStyle(
                              color: Colors.grey[400],
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        line.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                      if (shared && _isUnsharedTake(recording)) ...[
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            const Icon(
                              Icons.cloud_upload_outlined,
                              size: 14,
                              color: Colors.amber,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                'Not shared yet',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: Colors.amber),
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (shared && recording.superseded) ...[
                        const SizedBox(height: 4),
                        Text(
                          'Newer take on another device',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                // Duration and status
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      _formatDurationShort(
                        Duration(milliseconds: recording.durationMs),
                      ),
                      style: TextStyle(
                        color: Colors.grey[500],
                        fontSize: 12,
                        fontFamily: 'monospace',
                      ),
                    ),
                    const SizedBox(height: 4),
                    if (!fileExists)
                      Icon(Icons.cloud_off, size: 14, color: Colors.grey[600]),
                  ],
                ),
                const SizedBox(width: 4),
                PopupMenuButton<_TakeAction>(
                  tooltip: 'Recording options',
                  onSelected: (action) => switch (action) {
                    _TakeAction.play =>
                      isPlaying
                          ? _stopPlayback()
                          : _playRecording(recording, line.id),
                    _TakeAction.reRecord => _reRecord(recording, line),
                    _TakeAction.delete => _deleteAfterConfirming(
                      recording,
                      line,
                      shared: shared,
                    ),
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: _TakeAction.play,
                      enabled: fileExists,
                      child: ListTile(
                        leading: Icon(
                          isPlaying ? Icons.stop : Icons.play_arrow,
                        ),
                        title: Text(isPlaying ? 'Stop' : 'Play'),
                      ),
                    ),
                    const PopupMenuItem(
                      value: _TakeAction.reRecord,
                      child: ListTile(
                        leading: Icon(Icons.mic),
                        title: Text('Re-record'),
                      ),
                    ),
                    const PopupMenuItem(
                      value: _TakeAction.delete,
                      child: ListTile(
                        leading: Icon(Icons.delete_outline),
                        title: Text('Delete'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// A take of the actor's own that has not reached the cast.
  static bool _isUnsharedTake(Recording recording) =>
      !recording.id.startsWith('cache_') &&
      !recording.superseded &&
      (recording.remoteUrl == null || recording.remoteUrl!.isEmpty);

  Widget _buildUnsharedBanner(BuildContext context, int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              count == 1
                  ? '1 recording is not shared with the cast yet.'
                  : '$count recordings are not shared with the cast yet.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          TextButton(
            onPressed: _retryingUploads ? null : _retryUploads,
            child: Text(_retryingUploads ? 'Sharing…' : 'Retry uploads'),
          ),
        ],
      ),
    );
  }

  Future<void> _retryUploads() async {
    if (!ref.read(recordingUploadsReadyProvider)()) {
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text(
            'Sign in to share your recordings. They are safe on this device.',
          ),
        ),
      );
      return;
    }
    final queue = ref.read(recordingUploadQueueProvider);
    final productionId = ref.read(currentProductionProvider)?.id;
    setState(() => _retryingUploads = true);
    try {
      await queue.retryNow();
      if (!mounted || productionId == null) return;
      if (ref.read(currentProductionProvider)?.id != productionId) return;
      // A take can be unshared without being queued, for example after the
      // queue's record of it was lost. Queue those as well.
      final queued = {
        for (final job in [...queue.pending, ...queue.failed])
          if (job.productionId == productionId) job.lineId,
      };
      for (final take in ref.read(recordingsProvider).values.toList()) {
        if (!_isUnsharedTake(take) || queued.contains(take.scriptLineId)) {
          continue;
        }
        final path = await _resolveRecordingPath(take);
        if (!mounted) return;
        if (path == null) continue;
        queue.enqueue(
          productionId: productionId,
          characterName: take.character,
          lineId: take.scriptLineId,
          recordingId: take.id,
          localPath: path,
          durationMs: take.durationMs,
          recordedAt: take.recordedAt,
        );
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Recordings: retrying uploads failed',
        e,
      );
    } finally {
      if (mounted) setState(() => _retryingUploads = false);
    }
    if (!mounted) return;
    final takes = ref.read(recordingsProvider).values;
    ScaffoldMessenger.of(context).showAutoToast(
      SnackBar(
        content: Text(
          takes.any(_isUnsharedTake)
              ? 'Some recordings are still waiting. They are safe on this '
                    'device and will be shared when the connection allows.'
              : takes.any((take) => take.superseded)
              ? 'Your cast has your latest recordings. Some of them were made '
                    'on another device.'
              : 'All your recordings are shared with the cast.',
        ),
      ),
    );
  }

  /// Open the studio on exactly this line.
  void _reRecord(Recording recording, ScriptLine line) {
    unawaited(_stopPlayback());
    // A shared line's own `character` is the joint name, which nobody plays.
    ref
        .read(recordingCharacterProvider.notifier)
        .state = line.isForCharacter(recording.character)
        ? recording.character
        : line.multiCharacters.firstOrNull ?? line.character;
    ref.read(recordingStudioLineProvider.notifier).state = line.id;
    context.push('/recording-studio');
  }

  Future<void> _deleteAfterConfirming(
    Recording recording,
    ScriptLine line, {
    required bool shared,
  }) async {
    final confirmed = await _confirmDelete(line, shared: shared);
    if (confirmed != true || !mounted) return;
    await _deleteRecording(recording);
  }

  Future<bool?> _confirmDelete(ScriptLine line, {required bool shared}) {
    final text = line.text.length > 50
        ? '${line.text.substring(0, 47)}...'
        : line.text;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Recording?'),
        content: Text(
          'Delete recording for "$text"?\n\n'
          '${shared ? "It is removed from this device and from the cast's "
                    'cloud copy.' : 'It is removed from this device.'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  /// [take] as it is now, or null when it is no longer the take of its line.
  /// While the question was open it can have been shared or recorded again.
  Recording? _currentTake(Recording take) {
    final now = ref.read(recordingsProvider)[take.scriptLineId];
    if (now?.id == take.id) return now;
    if (now != null) {
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text(
            'That line was recorded again, so nothing was deleted.',
          ),
        ),
      );
    }
    return null;
  }

  Future<void> _deleteRecording(Recording asked) async {
    final recording = _currentTake(asked);
    if (recording == null) return;
    final dlog = DebugLogService.instance;
    // Read providers before the first await: riverpod throws if `ref` is used
    // after the user navigates away mid-delete.
    final notifier = ref.read(recordingsProvider.notifier);
    final productionId = ref.read(currentProductionProvider)?.id;
    final queue = ref.read(recordingUploadQueueProvider);

    // Cancel any upload before anything is removed, or one that finishes
    // later would put the take back in the cloud. Started now but awaited
    // below, because the row has to leave the list in this same frame.
    final cancelled = productionId == null
        ? Future<void>.value()
        : _cancelUpload(
            queue,
            productionId,
            recording.scriptLineId,
          );

    // Provider state FIRST — remove() drops the row from state
    // synchronously before its own await, which is what lets the
    // Dismissible leave the tree this frame. File and cloud cleanup follow.
    String? remoteUrl;
    try {
      remoteUrl = await notifier.remove(recording.scriptLineId);
    } catch (e) {
      dlog.logError(
        LogCategory.error,
        'Delete: could not remove recording row ${recording.id}',
        e,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: const Text(
              "Couldn't delete that recording. Please try again.",
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }
      return;
    }
    await cancelled;

    // Delete local file
    var localFileGone = true;
    try {
      final file = File(recording.localPath);
      if (file.existsSync()) await file.delete();
    } catch (e) {
      // Was a bare `catch (_) {}`: the take stayed on disk and kept playing
      // through the path resolver, with the UI insisting it was deleted.
      localFileGone = false;
      dlog.logError(
        LogCategory.error,
        'Delete: could not remove file ${recording.localPath}',
        e,
      );
    }

    final cloudHandled = await _deleteCloudCopy(
      queue,
      recording,
      remoteUrl ?? recording.remoteUrl,
      productionId,
    );

    if (!mounted) return;
    final problems = <String>[
      if (!localFileGone) 'the audio file is still on this device',
      if (!cloudHandled)
        'the cloud copy could not be removed, so castmates may still hear it',
    ];
    ScaffoldMessenger.of(context).showAutoToast(
      SnackBar(
        content: Text(
          problems.isEmpty
              ? 'Recording deleted'
              : 'Recording removed here, but ${problems.join(', and ')}.',
        ),
        duration: Duration(seconds: problems.isEmpty ? 4 : 8),
      ),
    );
  }

  Future<void> _cancelUpload(
    SyncQueue queue,
    String productionId,
    String lineId,
  ) async {
    try {
      await queue.cancel(productionId, lineId);
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Delete: queued upload could not be cancelled',
        e,
      );
    }
  }

  /// Have this take removed from the cloud, now or as soon as we are online.
  /// Returns false when even that could not be recorded.
  Future<bool> _deleteCloudCopy(
    SyncQueue queue,
    Recording recording,
    String? audioUrl,
    String? productionId,
  ) async {
    // A castmate's take cached on this device is not ours to delete from the
    // cloud; removing it here just stops it playing locally.
    if (productionId == null ||
        audioUrl == null ||
        audioUrl.isEmpty ||
        recording.id.startsWith('cache_')) {
      return true;
    }
    try {
      await queue.deleteFromCloud(
        productionId: productionId,
        lineId: recording.scriptLineId,
        audioUrl: audioUrl,
      );
      return true;
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Delete: could not note the cloud copy for removal',
        e,
        stack,
      );
      return false;
    }
  }

  /// Resolve a recording's local path — if the stored absolute path is stale
  /// (app container UUID changed after reinstall), try the current Documents dir.
  // Documents dir resolved once — _resolveRecordingPath runs per recording
  // during the existence scan (hundreds of platform-channel hops otherwise).
  Directory? _docsDirCache;
  Future<Directory>? _docsDirFuture;
  Future<Directory> _documentsDirectory() async {
    final cached = _docsDirCache;
    if (cached != null) return cached;
    final existing = _docsDirFuture;
    if (existing != null) return await existing;
    final loading = getApplicationDocumentsDirectory();
    _docsDirFuture = loading;
    try {
      final directory = await loading;
      _docsDirCache = directory;
      return directory;
    } catch (_) {
      if (identical(_docsDirFuture, loading)) _docsDirFuture = null;
      rethrow;
    }
  }

  Future<String?> _resolveRecordingPath(
    Recording recording, {
    bool refreshCacheOnMiss = false,
  }) async {
    // Async exists(): this runs per recording in the existence scan — the
    // sync stat variant blocked the UI isolate N times on first paint.
    if (await File(recording.localPath).exists()) return recording.localPath;

    // Try current Documents/recordings/{filename}
    final docsDir = await _documentsDirectory();
    final filename = p.basename(recording.localPath);
    final resolved = p.join(docsDir.path, 'recordings', filename);
    if (await File(resolved).exists()) return resolved;

    // Try recording cache (downloaded from cloud). Both basename and line-id
    // indexes are built during the single directory walk, so every lookup is
    // O(1) rather than rescanning all cached files.
    var cache = await _cachedRecordingIndex(docsDir.path);
    var cachePath =
        cache.byBasename[filename] ?? cache.byLineId[recording.scriptLineId];
    if (cachePath == null && refreshCacheOnMiss) {
      _recordingCacheIndexFuture = null;
      cache = await _cachedRecordingIndex(docsDir.path);
      cachePath =
          cache.byBasename[filename] ?? cache.byLineId[recording.scriptLineId];
    }
    return cachePath;
  }

  Future<RecordingCacheIndex>? _recordingCacheIndexFuture;

  Future<RecordingCacheIndex> _cachedRecordingIndex(String docsPath) {
    return _recordingCacheIndexFuture ??= () async {
      final dir = Directory(p.join(docsPath, 'recording_cache'));
      if (!await dir.exists()) return const RecordingCacheIndex();
      final byBasename = <String, String>{};
      final byLineId = <String, String>{};
      await for (final entity in dir.list(recursive: true)) {
        if (entity is! File) continue;
        final basename = p.basename(entity.path);
        byBasename.putIfAbsent(basename, () => entity.path);
        byLineId.putIfAbsent(
          p.basenameWithoutExtension(basename),
          () => entity.path,
        );
      }
      return RecordingCacheIndex(byBasename: byBasename, byLineId: byLineId);
    }();
  }

  Future<void> _playRecording(Recording recording, String lineId) async {
    final dlog = DebugLogService.instance;
    final correlation = recording.scriptLineId.length >= 8
        ? recording.scriptLineId.substring(0, 8)
        : recording.scriptLineId;
    dlog.log(LogCategory.general, 'Play: resolving recording=$correlation');

    try {
      // Selecting another row always replaces the current playback. Stop and
      // clear A before validating B so a missing/empty B cannot leave A
      // audibly playing while the UI reports an error for B.
      await _player.stop();
      if (!mounted) return;
      setState(() => _playingLineId = null);

      final resolvedPath = await _resolveRecordingPath(
        recording,
        refreshCacheOnMiss: true,
      );
      if (!mounted) return;
      if (resolvedPath == null) {
        dlog.log(
          LogCategory.error,
          'Play: file not found recording=$correlation',
        );
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              'This recording is not on this device any more. '
              'Record the line again.',
            ),
          ),
        );
        return;
      }

      final size = await File(resolvedPath).length();
      if (!mounted) return;
      dlog.log(
        LogCategory.general,
        'Play: file resolved recording=$correlation sizeBytes=$size',
      );

      if (size < 100) {
        dlog.log(
          LogCategory.error,
          'Play: file empty recording=$correlation sizeBytes=$size',
        );
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text('This recording is empty. Record the line again.'),
          ),
        );
        return;
      }

      await PlaybackSession.ensurePlayback();
      if (!mounted) return;
      await _player.setFilePath(resolvedPath);
      if (!mounted) return;
      await _player.setVolume(
        await AudioLevelService.instance.volumeFor(resolvedPath),
      );
      if (!mounted) return;
      setState(() => _playingLineId = lineId);
      await _player.play();
    } catch (error, stack) {
      dlog.logError(
        LogCategory.error,
        'Play: playback failed recording=$correlation',
        error,
        stack,
      );
      if (!mounted) return;
      setState(() => _playingLineId = null);
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(content: Text("Couldn't play that recording.")),
      );
    }
  }

  Future<void> _stopPlayback() async {
    await _player.stop();
    if (!mounted) return;
    setState(() => _playingLineId = null);
  }

  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
    }
    if (d.inMinutes > 0) {
      return '${d.inMinutes}m ${d.inSeconds.remainder(60)}s';
    }
    return '${d.inSeconds}s';
  }

  String _formatDurationShort(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}

@visibleForTesting
class RecordingCacheIndex {
  final Map<String, String> byBasename;
  final Map<String, String> byLineId;

  const RecordingCacheIndex({
    this.byBasename = const {},
    this.byLineId = const {},
  });
}

@visibleForTesting
Future<Map<String, bool>?> scanRecordingFiles(
  List<Recording> recordings,
  Future<String?> Function(Recording recording) resolve, {
  required bool Function() isCurrent,
  int maxConcurrent = 8,
}) async {
  final resolved = <String, bool>{};
  var next = 0;
  Future<void> worker() async {
    while (next < recordings.length) {
      final recording = recordings[next++];
      resolved[recording.id] = await resolve(recording) != null;
    }
  }

  final workerCount = recordings.length < maxConcurrent
      ? recordings.length
      : maxConcurrent;
  await Future.wait(List.generate(workerCount, (_) => worker()));
  return isCurrent() ? resolved : null;
}

class _RecordedLine {
  final ScriptLine line;
  final Recording recording;

  const _RecordedLine({required this.line, required this.recording});
}

enum _TakeAction { play, reRecord, delete }
