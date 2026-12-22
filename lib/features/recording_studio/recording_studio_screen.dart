import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/app_theme.dart';
import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/recording_paths.dart';
import '../../data/services/stt_adaptation_service.dart';
import '../../data/services/stt_service.dart';
import '../../data/services/audio_level_service.dart';
import '../../data/services/playback_session.dart';
import '../../providers/production_providers.dart';
import '../../features/settings/settings_screen.dart';
import '../../main.dart' show databaseProvider, rootScaffoldMessengerKey;
import '../../core/toast.dart';
import 'recording_sharing.dart';
import 'studio_recorder.dart';
import 'studio_take.dart';

export 'studio_take.dart' show persistSttSampleBestEffort;

@visibleForTesting
bool isSelectedActorContextLine(ScriptLine line, String? character) {
  return character != null && line.isForCharacter(character);
}

/// Recording state for the studio.
enum RecordingStatus {
  idle,
  recording,
  recorded, // has a recording, ready to review
  playing, // playing back the recording
}

class RecordingStudioScreen extends ConsumerStatefulWidget {
  const RecordingStudioScreen({super.key});

  @override
  ConsumerState<RecordingStudioScreen> createState() =>
      _RecordingStudioScreenState();
}

class _RecordingStudioScreenState extends ConsumerState<RecordingStudioScreen> {
  StudioRecorder? _recorder;
  AudioPlayer? _player;
  StreamSubscription? _playerSub;
  StreamSubscription<void>? _interruptionSub;
  RecordingStatus _status = RecordingStatus.idle;
  int _currentLineIdx = 0;
  // ValueNotifier, not a field + setState: the 10 Hz tick used to rebuild
  // the ENTIRE studio screen for the whole recording (re-running the
  // recorded-count scan and context-line walk while the device encoded
  // audio). Only the timer label listens now.
  final ValueNotifier<Duration> _recordingDuration = ValueNotifier(
    Duration.zero,
  );
  Timer? _durationTimer;
  String? _initError;

  List<ScriptLine> _myLines = const [];
  ParsedScript? _myLinesScript; // identity key for the _myLines memo
  String? _character;

  /// The take being recorded or saved. While it is set the line list is
  /// frozen, so a background script refresh cannot move the actor off the
  /// line they are reading.
  StudioTake? _take;

  /// A saved re-recording the actor has not yet chosen to keep.
  StudioTake? _undecided;

  /// The recorder is being started. Leaving meanwhile must not dispose it
  /// under the start call.
  bool _starting = false;

  /// The microphone failed before the start call had answered.
  bool _failedWhileStarting = false;

  /// Counts requests to play, and everything that overtakes one. A take that
  /// is still loading must not start over a recording or on another line.
  int _playRequest = 0;

  /// Done once the last request to play has finished with the audio session,
  /// which the recorder then takes over.
  Future<void> _playbackSession = Future.value();

  /// Moving to another line or leaving, which may first have to save a take.
  bool _moving = false;

  /// The running stop-and-save, shared by everything that asks for one.
  Future<bool>? _saving;

  /// The running "keep new / keep old". Until it is done the line may still
  /// point at a take that is about to be deleted.
  Future<bool>? _choosing;

  late final SttAdaptationService _sttAdaptation;

  /// Line to open on, from the recordings list. Null opens on the first line
  /// without a take.
  String? _openOnLineId;
  bool _openedOnce = false;

  @override
  void initState() {
    super.initState();
    _sttAdaptation = SttAdaptationService(ref.read(databaseProvider));
    final requestedLine = ref.read(recordingStudioLineProvider.notifier);
    _openOnLineId = ref.read(recordingStudioLineProvider);
    if (_openOnLineId != null) {
      // Providers may not change while the tree is building.
      Future(() => requestedLine.state = null);
    }
    _initAudio();
    unawaited(_removeStalePartials());
  }

  void _initAudio() {
    try {
      _recorder = ref.read(studioRecorderFactoryProvider)();
      _interruptionSub = _recorder!.interruptions.listen(
        (_) => _onInterrupted(),
        onError: _onMicrophoneFailed,
      );
      _player = ref.read(takePlayerFactoryProvider)();
      _playerSub = _player!.playerStateStream.listen((state) {
        // The player also repeats this later, for example when the recorder
        // takes the sound over.
        if (state.processingState == ProcessingState.completed &&
            _status == RecordingStatus.playing &&
            mounted) {
          setState(() => _status = RecordingStatus.recorded);
        }
      });
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: audio initialization failed',
        e,
      );
      _initError =
          "Recording isn't available on this device right now. "
          'Close the app, open it again and retry.';
    }
  }

  Future<void> _removeStalePartials() async {
    try {
      await StudioTake.removeStalePartials(await RecordingPaths.directory());
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: recordings folder unavailable',
        e,
      );
    }
  }

  @override
  void dispose() {
    _durationTimer?.cancel();
    final take = _take;
    if (_starting || _saving != null) {
      // _startRecording / _stopRecording will release the recorder itself.
    } else if (take != null) {
      // The screen went away without passing through [_leave], for example
      // when a link opened another page. Finish the take anyway.
      unawaited(
        _finishTakeAfterDispose(
          take,
          _recorder!,
          _recordingDuration.value.inMilliseconds,
        ),
      );
    } else {
      unawaited(_releaseRecorder(_recorder));
    }
    // Leaving without choosing keeps the new take.
    final undecided = _undecided;
    if (undecided != null && _choosing == null) {
      unawaited(undecided.keepNew());
    }
    _recordingDuration.dispose();
    _interruptionSub?.cancel();
    _playerSub?.cancel();
    _player?.dispose();
    super.dispose();
  }

  static Future<void> _releaseRecorder(StudioRecorder? recorder) async {
    try {
      await recorder?.dispose();
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: recorder could not be released',
        e,
      );
    }
  }

  /// Stop + save a take whose screen is already gone. Runs detached from the
  /// widget, so failures go to the log and the app-wide messenger.
  static Future<void> _finishTakeAfterDispose(
    StudioTake take,
    StudioRecorder recorder,
    int durationMs,
  ) async {
    String message;
    try {
      await take.finish(recorder, durationMs);
      message =
          'Saved the ${take.character.toUpperCase()} line you were '
          'recording when you left the studio.';
      unawaited(take.keepNew());
    } on StudioTakeException catch (e) {
      message = e.message;
    } finally {
      await _releaseRecorder(recorder);
    }
    _toast(message);
  }

  /// The app-wide messenger, not this screen's: the message has to be seen
  /// even when the actor has already moved to another screen.
  static void _toast(String message) =>
      rootScaffoldMessengerKey.currentState?.showAutoToast(
        SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
      );

  /// Work out this character's lines, and keep the actor on the line they
  /// were on when the script has changed underneath them.
  void _refreshLines(
    ParsedScript script,
    String character,
    Map<String, Recording> recordings,
  ) {
    if (_character == character && identical(_myLinesScript, script)) return;
    final currentId = _currentLineIdx < _myLines.length
        ? _myLines[_currentLineIdx].id
        : null;
    final sameCharacter = _character == character;
    _myLinesScript = script;
    _character = character;
    _myLines = script.linesForCharacter(character);

    var index = -1;
    if (_openedOnce && sameCharacter) {
      index = _myLines.indexWhere((l) => l.id == currentId);
      if (index < 0) index = _currentLineIdx; // that line was removed
    } else {
      if (_openOnLineId != null) {
        index = _myLines.indexWhere((l) => l.id == _openOnLineId);
      }
      if (index < 0) {
        index = _myLines.indexWhere((l) => !recordings.containsKey(l.id));
      }
      _openedOnce = true;
    }
    _currentLineIdx = _myLines.isEmpty
        ? 0
        : index.clamp(0, _myLines.length - 1);
    if (_myLines.isNotEmpty && _myLines[_currentLineIdx].id != currentId) {
      _status = recordings.containsKey(_myLines[_currentLineIdx].id)
          ? RecordingStatus.recorded
          : RecordingStatus.idle;
    }
  }

  @override
  Widget build(BuildContext context) {
    final watchedScript = ref.watch(currentScriptProvider);
    final watchedCharacter = ref.watch(recordingCharacterProvider);
    final recordings = ref.watch(recordingsProvider);

    // Postpone any change of script while a take is being recorded or saved.
    final frozen = _take != null;
    final script = frozen ? _myLinesScript : watchedScript;
    final character = frozen ? _character : watchedCharacter;

    if (script == null || character == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Recording Studio')),
        body: const Center(child: Text('No script or character selected')),
      );
    }

    if (_initError != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Recording Studio')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_initError!, textAlign: TextAlign.center),
          ),
        ),
      );
    }

    if (!frozen) _refreshLines(script, character, recordings);

    if (_myLines.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Recording Studio')),
        body: Center(child: Text('$character has no dialogue lines')),
      );
    }

    final recordedCount = _myLines
        .where((l) => recordings.containsKey(l.id))
        .length;
    final progress = recordedCount / _myLines.length;
    final currentLine = _myLines[_currentLineIdx];
    final hasRecording = recordings.containsKey(currentLine.id);

    final charIdx = script.characters.indexWhere((c) => c.name == character);
    final charColor = charIdx >= 0
        ? AppTheme.colorForCharacter(charIdx)
        : Colors.blue;

    return PopScope(
      // A take in progress is saved before the screen closes.
      canPop: _take == null && !_starting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(
            children: [
              // Top bar
              _buildTopBar(context, character, recordedCount),
              // Progress bar
              LinearProgressIndicator(
                value: progress,
                backgroundColor: Colors.grey[900],
                color: charColor,
                semanticsLabel: 'Lines recorded',
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: LayoutBuilder(
                    builder: (context, box) {
                      // Little room (landscape, or large text): what remains
                      // above the controls belongs to the line itself.
                      final roomy =
                          box.maxHeight /
                              MediaQuery.textScalerOf(context).scale(1) >=
                          420;
                      return Column(
                        children: [
                          if (roomy)
                            _buildContextLines(context, script, charColor),
                          Expanded(child: _buildLine(currentLine, charColor)),
                          SizedBox(height: roomy ? 16 : 4),
                          // Pinned: always on screen however long the line is
                          if (_undecided != null)
                            _buildTakeChoice(context, charColor)
                          else
                            _buildRecordingControls(hasRecording, charColor),
                          SizedBox(height: roomy ? 16 : 4),
                          _buildNavigation(charColor),
                          SizedBox(height: roomy ? 16 : 0),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    String character,
    int recordedCount,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white70),
            tooltip: 'Close',
            onPressed: _leave,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Recording: $character',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                Text(
                  '$recordedCount / ${_myLines.length} lines recorded',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey[400], fontSize: 12),
                ),
              ],
            ),
          ),
          Text(
            '${_currentLineIdx + 1} / ${_myLines.length}',
            style: TextStyle(color: Colors.grey[400], fontSize: 12),
          ),
        ],
      ),
    );
  }

  // line.id → full-script index, built once per script.
  Map<String, int>? _fullIdxById;
  ParsedScript? _fullIdxScript;

  Widget _buildContextLines(
    BuildContext context,
    ParsedScript script,
    Color charColor,
  ) {
    if (_fullIdxScript != script) {
      _fullIdxScript = script;
      _fullIdxById = {
        for (var i = 0; i < script.lines.length; i++) script.lines[i].id: i,
      };
    }
    // Show the 2 lines before the current one in the full script
    final currentLine = _myLines[_currentLineIdx];
    final fullIdx = _fullIdxById![currentLine.id] ?? -1;
    final contextLines = <ScriptLine>[];
    for (var i = fullIdx - 1; i >= 0 && contextLines.length < 2; i--) {
      final line = script.lines[i];
      if (line.lineType == LineType.dialogue) {
        contextLines.insert(0, line);
      }
    }

    if (contextLines.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: contextLines.map((line) {
        final isMe = isSelectedActorContextLine(line, _character);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                isMe ? 'YOU' : line.character,
                style: TextStyle(
                  color: isMe ? charColor : Colors.grey[400],
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                line.text,
                style: TextStyle(color: Colors.grey[400], fontSize: 13),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  /// The line to read, centred when it fits and scrolling when it does not.
  Widget _buildLine(ScriptLine line, Color charColor) {
    return LayoutBuilder(
      builder: (context, box) => Scrollbar(
        // A new line gets a new scroll view, so it always starts at the top.
        key: ValueKey(line.id),
        child: SingleChildScrollView(
          primary: true,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight),
            child: Center(child: _buildCurrentLine(line, charColor)),
          ),
        ),
      ),
    );
  }

  Widget _buildCurrentLine(ScriptLine line, Color charColor) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: charColor.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: charColor.withValues(alpha: 0.3), width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (line.stageDirection.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '(${line.stageDirection})',
                style: TextStyle(
                  fontStyle: FontStyle.italic,
                  color: Colors.grey[400],
                  fontSize: 14,
                ),
              ),
            ),
          Text(
            line.text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingControls(bool hasRecording, Color charColor) {
    final recording = _status == RecordingStatus.recording;
    final playing = _status == RecordingStatus.playing;
    final busy = _starting || _saving != null || _moving || _choosing != null;
    return Column(
      children: [
        if (recording) ...[
          Semantics(
            liveRegion: true,
            label: 'Recording',
            child: ExcludeSemantics(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.fiber_manual_record,
                    color: Colors.redAccent,
                    size: 12,
                  ),
                  const SizedBox(width: 6),
                  ValueListenableBuilder<Duration>(
                    valueListenable: _recordingDuration,
                    builder: (context, d, _) => Text(
                      _formatDuration(d),
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
        ],
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // Play existing recording
            if (hasRecording && !recording) ...[
              _circleButton(
                icon: playing ? Icons.stop : Icons.play_arrow,
                label: playing ? 'Stop playing' : 'Play recording',
                color: Colors.white70,
                size: 48,
                onTap: busy
                    ? null
                    : playing
                    ? _stopPlayback
                    : _playRecording,
              ),
              const SizedBox(width: 24),
            ],
            // Record button
            _circleButton(
              icon: recording ? Icons.stop : Icons.mic,
              label: recording
                  ? 'Stop recording'
                  : hasRecording
                  ? 'Record again'
                  : 'Record',
              color: recording ? Colors.redAccent : charColor,
              size: 72,
              onTap: busy
                  ? null
                  : recording
                  ? _stopRecording
                  : _startRecording,
              filled: true,
            ),
            // Keeps the record button in the middle when Play is beside it.
            if (hasRecording && !recording) const SizedBox(width: 72),
          ],
        ),
      ],
    );
  }

  /// After a re-recording: the line has two takes until the actor picks one.
  Widget _buildTakeChoice(BuildContext context, Color charColor) {
    final choice = _undecided!;
    final busy = _moving || _saving != null || _choosing != null;
    final playing = _status == RecordingStatus.playing;
    final plain = TextButton.styleFrom(foregroundColor: Colors.white);
    return Column(
      children: [
        Semantics(
          liveRegion: true,
          child: const Text(
            'New take saved. Which one do you want to keep?',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white, fontSize: 14),
          ),
        ),
        const SizedBox(height: 4),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: [
            if (playing)
              TextButton.icon(
                onPressed: _stopPlayback,
                icon: const Icon(Icons.stop),
                label: const Text('Stop'),
                style: plain,
              )
            else ...[
              TextButton.icon(
                onPressed: busy ? null : () => _play(choice.saved!),
                icon: const Icon(Icons.play_arrow),
                label: const Text('New'),
                style: plain,
              ),
              TextButton.icon(
                onPressed: busy ? null : () => _play(choice.previous!),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Old'),
                style: plain,
              ),
            ],
            OutlinedButton(
              onPressed: busy ? null : () => _choose(keepNew: false),
              style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
              child: const Text('Keep old'),
            ),
            FilledButton(
              onPressed: busy ? null : () => _choose(keepNew: true),
              child: const Text('Keep new'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildNavigation(Color charColor) {
    final busy = _starting || _moving || _choosing != null;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        // Flexible + scaleDown: both labels fit a 320 pt phone at the
        // largest text sizes.
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: TextButton.icon(
              onPressed: !busy && _currentLineIdx > 0
                  ? () => _moveBy(-1)
                  : null,
              icon: const Icon(Icons.chevron_left),
              label: const Text('Previous'),
              style: TextButton.styleFrom(foregroundColor: Colors.white70),
            ),
          ),
        ),
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: TextButton.icon(
              onPressed: !busy && _currentLineIdx < _myLines.length - 1
                  ? () => _moveBy(1)
                  : null,
              iconAlignment: IconAlignment.end,
              icon: const Icon(Icons.chevron_right),
              label: const Text('Next'),
              style: TextButton.styleFrom(foregroundColor: charColor),
            ),
          ),
        ),
      ],
    );
  }

  Widget _circleButton({
    required IconData icon,
    required String label,
    required Color color,
    required double size,
    required VoidCallback? onTap,
    bool filled = false,
  }) {
    return IconButton(
      onPressed: onTap,
      tooltip: label,
      icon: Icon(icon),
      iconSize: size * 0.45,
      style: IconButton.styleFrom(
        fixedSize: Size.square(size),
        padding: EdgeInsets.zero,
        shape: const CircleBorder(),
        side: BorderSide(color: color, width: filled ? 3 : 1),
        foregroundColor: color,
        disabledForegroundColor: color.withValues(alpha: 0.5),
        backgroundColor: filled
            ? color.withValues(alpha: 0.2)
            : Colors.grey[900],
      ),
    );
  }

  // ── Recording Actions ─────────────────────────────────

  Future<void> _startRecording() async {
    final recorder = _recorder;
    final character = _character;
    if (recorder == null || character == null) return;
    if (_starting || _take != null || _undecided != null) return;

    // Bound here, at the tap. See [StudioTake].
    final line = _myLines[_currentLineIdx];
    final production = ref.read(currentProductionProvider);
    final notifier = ref.read(recordingsProvider.notifier);
    final queue = ref.read(recordingUploadQueueProvider);
    final previous = ref.read(recordingsProvider)[line.id];

    _playRequest++;
    _failedWhileStarting = false;
    setState(() => _starting = true);
    String? partialPath;
    try {
      await _playbackSession;
      await _silencePlayer();

      if (!await recorder.hasPermission()) {
        if (!mounted) return;
        setState(() => _status = _restingStatus(line.id));
        unawaited(_explainMicrophone());
        return;
      }

      final directory = await RecordingPaths.directory();
      partialPath = p.join(
        directory.path,
        RecordingPaths.partialFileName(line.id),
      );
      await recorder.start(partialPath);
      if (!mounted) {
        // The studio closed while the recorder was starting.
        await recorder.stop();
        await File(partialPath).delete();
        return;
      }
      _take = StudioTake(
        line: line,
        character: character,
        productionId: production?.id,
        shared: isSharedProduction(production),
        partialPath: partialPath,
        previous: previous,
        recordings: notifier,
        queue: queue,
        adaptation: _sttAdaptation,
      );
      _recordingDuration.value = Duration.zero;
      _durationTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (mounted) {
          _recordingDuration.value += const Duration(milliseconds: 100);
        }
      });
      _status = RecordingStatus.recording;
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: recorder.start failed',
        e,
      );
      if (mounted) {
        _status = _restingStatus(line.id);
        ScaffoldMessenger.of(
          context,
        ).showAutoToast(const SnackBar(content: Text(_microphoneFailed)));
      }
    } finally {
      _starting = false;
      if (mounted) {
        setState(() {});
      } else {
        await _releaseRecorder(recorder);
      }
    }
    if (mounted && _failedWhileStarting) await _endFailedTake();
  }

  static const _microphoneFailed =
      "Couldn't start recording. Check that no other app is using "
      'the microphone, then try again.';

  /// Also when a take was heard to its end: the player still counts as
  /// playing then, and would start again with the next file.
  Future<void> _silencePlayer() async {
    try {
      await _player?.stop();
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: player could not be stopped',
        e,
      );
    }
  }

  RecordingStatus _restingStatus(String lineId) =>
      ref.read(recordingsProvider).containsKey(lineId)
      ? RecordingStatus.recorded
      : RecordingStatus.idle;

  /// Nothing the app already ships can open the system settings, so say
  /// where to go instead.
  Future<void> _explainMicrophone() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('CastCircle needs the microphone'),
      content: SingleChildScrollView(
        child: Text(
          'To record your lines, allow microphone access:\n\n'
          '${Platform.isAndroid
              ? 'Open Settings, then Apps, CastCircle, '
                    'Permissions, and allow Microphone.'
              : Platform.isMacOS
              ? 'Open System Settings, then Privacy & Security, '
                    'Microphone, and turn on CastCircle.'
              : 'Open Settings, find CastCircle in the list of apps, '
                    'and turn on Microphone.'}\n\n'
          'Then come back and tap the microphone again.',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('OK'),
        ),
        // The steps above stay useful where this is not possible (macOS).
        if (Platform.isAndroid || Platform.isIOS)
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              unawaited(SttService.instance.openAppSettings());
            },
            child: const Text('Open Settings'),
          ),
      ],
    ),
  );

  /// A phone call, or another app that took the sound: the recorder has
  /// stopped listening, so end the take here instead of pretending to go on.
  Future<void> _onInterrupted() async {
    if (_take == null || _saving != null) return;
    DebugLogService.instance.log(
      LogCategory.general,
      'Studio: recording interrupted',
    );
    if (await _stopRecording()) {
      _toast('Recording was interrupted. What you had recorded is saved.');
    }
  }

  void _onMicrophoneFailed(Object error) {
    DebugLogService.instance.logError(
      LogCategory.error,
      'Studio: recorder reported an error',
      error,
    );
    if (_starting) {
      _failedWhileStarting = true;
    } else {
      unawaited(_endFailedTake());
    }
  }

  Future<void> _endFailedTake() async {
    if (_take == null || _saving != null) return;
    if (await _stopRecording(ifLost: _microphoneFailed)) {
      _toast('The microphone stopped. What you had recorded is saved.');
    }
  }

  /// Stop and save the take in progress. False when it could not be saved.
  /// The actor is then told why, or [ifLost] where the reason is known.
  Future<bool> _stopRecording({String? ifLost}) {
    final running = _saving;
    if (running != null) return running;
    final saving = _saving = _saveTake(ifLost).whenComplete(() {
      _saving = null;
      // dispose() ran during the save and left the recorder to us.
      if (mounted) {
        setState(() {});
      } else {
        unawaited(_releaseRecorder(_recorder));
      }
    });
    setState(() {});
    return saving;
  }

  Future<bool> _saveTake(String? ifLost) async {
    final take = _take;
    final recorder = _recorder;
    if (take == null || recorder == null) return true;
    _durationTimer?.cancel();

    var saved = false;
    try {
      await take.finish(recorder, _recordingDuration.value.inMilliseconds);
      saved = true;
    } on StudioTakeException catch (e) {
      _toast(ifLost ?? e.message);
    }
    _take = null;
    if (!mounted) {
      if (saved) unawaited(take.keepNew());
      return saved;
    }
    if (saved) {
      if (take.previous != null) {
        _undecided = take;
      } else {
        unawaited(take.keepNew());
      }
    }
    _status = _restingStatus(take.line.id);
    return saved;
  }

  /// Settle a pending "keep new / keep old". True when nothing is pending.
  /// The first answer counts; asking again waits for it to be carried out.
  Future<bool> _choose({required bool keepNew}) {
    final running = _choosing;
    if (running != null) return running;
    final choice = _undecided;
    if (choice == null) return Future.value(true);
    final choosing = _choosing = _carryOut(choice, keepNew: keepNew)
        .whenComplete(() {
          _choosing = null;
          if (mounted) setState(() {});
        });
    setState(() {});
    return choosing;
  }

  Future<bool> _carryOut(StudioTake choice, {required bool keepNew}) async {
    _playRequest++;
    if (_status == RecordingStatus.playing) await _player?.stop();
    if (mounted) setState(() => _status = RecordingStatus.recorded);
    if (keepNew) {
      await choice.keepNew();
      _undecided = null;
      return true;
    }
    final current = mounted
        ? ref.read(recordingsProvider)[choice.line.id]
        : null;
    try {
      await choice.keepOld(current);
      _undecided = null;
      return true;
    } on StudioTakeException catch (e) {
      // Still undecided. With the screen gone nobody can choose any more, so
      // the new take stays, as when leaving without choosing.
      if (!mounted) unawaited(choice.keepNew());
      _toast(e.message);
      return false;
    }
  }

  Future<void> _playRecording() async {
    final recording = ref.read(
      recordingsProvider,
    )[_myLines[_currentLineIdx].id];
    if (recording != null) await _play(recording);
  }

  Future<void> _play(Recording recording) async {
    final path = recording.localPath;
    final request = ++_playRequest;
    bool overtaken() => !mounted || request != _playRequest;
    try {
      // The recorder leaves iOS in the .record category; without this the
      // player runs silently. Force a playback session first.
      await (_playbackSession = PlaybackSession.ensurePlayback());
      if (overtaken()) return;
      // After a take was heard to its end the player still counts as playing
      // and would start as soon as the file is loaded, overtaken or not.
      await _player!.pause();
      await _player!.setFilePath(path);
      if (overtaken()) return;
      await _player!.setSpeed(ref.read(playbackSpeedProvider));
      await _player!.setVolume(
        await AudioLevelService.instance.volumeFor(path),
      );
      if (overtaken()) return;
      setState(() => _status = RecordingStatus.playing);
      await _player!.play();
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Studio: playback failed',
        e,
      );
      if (overtaken()) return;
      setState(() => _status = RecordingStatus.recorded);
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text("Couldn't play that take. Try recording it again."),
        ),
      );
    }
  }

  Future<void> _stopPlayback() async {
    _playRequest++;
    await _player?.stop();
    if (mounted) setState(() => _status = RecordingStatus.recorded);
  }

  /// Save whatever is in progress. False when the actor should stay, because
  /// the take could not be saved and they have been told so.
  Future<bool> _settleTake() async {
    if (_take != null || _saving != null) {
      if (!await _stopRecording()) return false;
    }
    return _choose(keepNew: true);
  }

  /// Previous / Next. During a recording this means "stop, save, move on".
  Future<void> _moveBy(int step) async {
    if (_moving || _starting) return;
    _playRequest++;
    setState(() => _moving = true);
    try {
      final settled = await _settleTake();
      if (!mounted || !settled) return;
      await _player?.stop();
      if (!mounted) return;
      final script = ref.read(currentScriptProvider);
      final character = ref.read(recordingCharacterProvider);
      if (script == null || character == null) return;
      // Pick up a script refresh that waited for the take, before counting.
      final recordings = ref.read(recordingsProvider);
      _refreshLines(script, character, recordings);
      if (_myLines.isEmpty) return;
      _currentLineIdx = (_currentLineIdx + step).clamp(0, _myLines.length - 1);
      _status = _restingStatus(_myLines[_currentLineIdx].id);
    } finally {
      _moving = false;
      if (mounted) setState(() {});
    }
  }

  /// Close the studio, saving a take in progress first.
  Future<void> _leave() async {
    if (_moving || _starting) return;
    setState(() => _moving = true);
    try {
      if (!await _settleTake()) return;
    } finally {
      _moving = false;
      if (mounted) setState(() {});
    }
    if (mounted) Navigator.of(context).pop();
  }

  String _formatDuration(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    final tenths = (d.inMilliseconds.remainder(1000) ~/ 100).toString();
    return '$minutes:$seconds.$tenths';
  }
}
