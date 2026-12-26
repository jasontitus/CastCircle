import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart';

import '../../core/theme/app_theme.dart';
import '../../core/responsive.dart';
import '../../data/models/script_models.dart';
import '../../data/models/rehearsal_models.dart';
import '../../data/models/voice_preset.dart';
import '../../data/services/tts_service.dart';
import '../../data/services/stt_service.dart';
import '../../data/services/stt_channel.dart';
import '../../data/services/live_asr_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/stt_adaptation_service.dart';
import '../../data/services/stt_vocabulary_service.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/media_control_service.dart';
import '../../data/services/memory_pressure_service.dart';
import '../../data/services/model_download_service.dart';
import '../../data/services/sync_queue.dart';
import '../../data/services/voice_config_service.dart';
import '../../data/services/audio_level_service.dart';
import '../../data/services/playback_session.dart';
import '../../providers/production_providers.dart';
import '../../main.dart' show databaseProvider;
import '../../features/settings/settings_screen.dart';
import 'rehearsal_controls.dart';
import 'rehearsal_history_screen.dart';
import 'rehearsal_labels.dart';
import 'rehearsal_settings.dart';
import 'rehearsal_summary.dart';
import 'rehearsal_takes.dart';
import 'save_takes_dialog.dart';
import '../../core/toast.dart';

/// Rehearsal state machine.
enum RehearsalState {
  ready, // waiting to start or between lines
  playingOther, // playing another character's recording/TTS
  listeningForMe, // STT active, waiting for actor to speak
  prompting, // reading the actor's own line to them after "Line?"
  paused, // user paused
  sceneComplete, // all lines done
}

/// Provider tracking the rehearsal engine state.
final rehearsalStateProvider = StateProvider<RehearsalState>(
  (ref) => RehearsalState.ready,
);

/// Current line index within the scene.
final currentLineIndexProvider = StateProvider<int>((ref) => 0);

/// How much of a hidden line the actor has asked to see.
enum _LineHelp { none, opening, whole }

/// What Restart cleared, for Undo.
typedef _BeforeRestart = ({
  int lineIndex,
  String sessionId,
  DateTime startedAt,
  List<LineAttempt> attempts,
  Set<String> linesHeard,
});

/// A recording the native side has open, or is being asked to open.
class _OpenCapture {
  const _OpenCapture(this.lineId, this.path, this.sequence);
  final String lineId;
  final String path;
  final int sequence;
}

/// Tells the rehearsal that another page is on top of it. Belongs to the
/// router.
final rehearsalCoveredObserver = RouteObserver<PageRoute<dynamic>>();

class RehearsalScreen extends ConsumerStatefulWidget {
  const RehearsalScreen({super.key});

  /// Overrides which way the actor's line is captured (see
  /// [_RehearsalScreenState._usesRecordOnlyCapture]).
  @visibleForTesting
  static bool? debugRecordOnlyCapture;

  @override
  ConsumerState<RehearsalScreen> createState() => _RehearsalScreenState();
}

class _RehearsalScreenState extends ConsumerState<RehearsalScreen>
    with WidgetsBindingObserver, RouteAware {
  late ScrollController _scrollController;
  final AudioPlayer _player = AudioPlayer();
  final TtsService _tts = TtsService.instance;
  final SttService _stt = SttService.instance;
  late final SttAdaptationService _sttAdapt;
  final SttVocabularyService _sttVocab = SttVocabularyService.instance;
  String? _activeAdapter; // per-actor or per-production LoRA adapter path
  final GlobalKey _currentLineKey = GlobalKey();
  StreamSubscription? _playerSub;

  final bool _autoPlay = true; // auto-advance through other characters' lines
  // Live STT state. ValueNotifiers, not setState fields, for the same reason
  // as _micLevel below: the recognizer emits several partial results per
  // second and only the transcript line and the match-feedback bar care.
  final ValueNotifier<String> _recognizedText = ValueNotifier('');
  final ValueNotifier<double> _matchScore = ValueNotifier(0.0);
  final ValueNotifier<bool> _showMatchFeedback = ValueNotifier(false);
  // Smoothed mic input level (0..1) while listening. A ValueNotifier consumed
  // by only the mic indicator: the native tap reports ~12 events/sec, and
  // routing that through setState rebuilt the ENTIRE screen (including ~70
  // offscreen list items force-built by cacheExtent: 10000) twelve times a
  // second for the whole time the actor speaks.
  final ValueNotifier<double> _micLevel = ValueNotifier(0.0);
  String _lastRecognizedRaw = ''; // last uncorrected transcript, for learning
  bool _matchConfirmed = false; // guards double-advance from timer + VAD
  bool _showJumpBackHint =
      false; // Set in initState based on how many times shown

  // Rehearsal audio capture: the actor's lines, kept if they choose to
  final Map<String, RehearsalTake> _takes = {};
  final ValueNotifier<int> _takeCount = ValueNotifier(0);
  _OpenCapture? _capture;
  int _captureSequence = 0;

  /// Captures that are being written out.
  final Set<Future<void>> _finalizing = {};
  bool _offeredToSave = false; // only ask unprompted once per session
  bool _saveDialogOpen = false;
  bool _leaving = false;

  /// The microphone level said someone was speaking during this attempt.
  bool _heardVoice = false;

  // Help with the current line
  final ValueNotifier<_LineHelp> _lineHelp = ValueNotifier(_LineHelp.none);
  bool _linePrompted = false;
  bool _quietPromptShown = false;

  /// Nothing is listening on the actor's line: they say it and tap Next line.
  final ValueNotifier<bool> _manualAdvance = ValueNotifier(false);
  final ValueNotifier<RehearsalNotice?> _notice = ValueNotifier(null);

  final ValueNotifier<_BeforeRestart?> _undoRestart = ValueNotifier(null);
  Timer? _undoTimer;

  AndroidAudioInterruptions? _androidInterruptions;
  // Android: "download the live-matching model" tip, once per rehearsal
  bool _liveAsrNoticeShown = false;
  // Android: whether live word-matching is driving the CURRENT line. A field
  // (not a closure capture) because the recognizer can finish loading and
  // attach mid-line — the silence endpointing must see the upgrade.
  bool _liveMatchingActive = false;

  // Prefetched Kokoro TTS audio: lineId → per-CHUNK synthesis futures.
  // Populated in the background while the actor speaks THEIR line and while
  // the previous line plays, so the next other-character line starts
  // instantly. Futures (inserted before synthesis begins) rather than
  // results, for two measured reasons: playback of a line whose prefetch is
  // in flight awaits the same synthesis instead of duplicating it (the
  // results version lost that race by 100 ms), and speak() starts playing
  // chunk 0 the moment it resolves instead of waiting for the whole line
  // (a 416-char line used to sit silent for 15 s). Pruned on use (.remove)
  // and cleared on dispose / scene change.
  final Map<String, List<Future<String?>>> _ttsPrefetch = {};

  // Debounce rapid taps to prevent stack overflow from reentrancy
  bool _jumpBackInProgress = false;
  bool _processingLine = false;
  Timer? _deferredProcess;

  /// One-time pre-roll at session start: synthesize the first few lines
  /// BEFORE playback begins so the voice pipeline starts with a lead.
  /// (done, total) chunk progress while waiting; null = not preparing.
  bool _didPreRoll = false;
  final ValueNotifier<(int, int)?> _preparingVoices = ValueNotifier(null);

  // Silence timeout — auto-advance when no new STT results for a while
  Timer? _silenceTimer;
  static const _silenceTimeout = Duration(seconds: 5);

  /// How much longer to wait once a prompt has been shown.
  static const _promptedSilenceTimeout = Duration(seconds: 8);

  /// When listening for the current actor line began. The silence timeout's
  /// "still audibly speaking" re-arm defers advancing while the mic hears
  /// anything above the threshold — in a room with steady background noise
  /// that loop starved the timeout FOREVER (field: 35+ s of dead air after
  /// the actor finished, until they tapped next themselves). [_listenDeadline]
  /// is the un-starvable ceiling: generous enough for slow delivery of the
  /// line's actual length, but noise can no longer postpone it.
  DateTime? _listenStartedAt;
  Duration _listenMaxWait = const Duration(seconds: 30);

  /// Ceiling for how long we listen for [line]: ~3× a slow reading of the
  /// text (12 s floor for one-word lines, 45 s cap for monologues).
  static Duration _maxListenFor(ScriptLine line) {
    final words = line.text.split(RegExp(r'\s+')).length;
    // ~140 wpm reading pace → seconds, tripled for hesitant delivery.
    final secs = (words / 140.0 * 60.0 * 3.0).clamp(12.0, 45.0);
    return Duration(milliseconds: (secs * 1000).round());
  }

  // Match confirmation timer — don't advance while actor is still speaking.
  // When match score exceeds threshold, wait for a brief silence before advancing
  // to ensure the actor has finished reading a long multi-sentence line.
  Timer? _matchConfirmTimer;

  /// Noise-proof confirm deadline. Both pause detectors assume a quiet room:
  /// the level gate needs a 150 ms sample under the silence threshold, and
  /// the no-new-results window needs the transcript to stop churning —
  /// steady background noise starves BOTH indefinitely (field: "recognized
  /// perfectly and still sits there 5-10 seconds"). Once the score holds
  /// over threshold this rolling deadline confirms a line that is
  /// demonstrably COMPLETE — ending heard + physically-plausible reading
  /// time — without ever requiring quiet.
  Timer? _strongMatchDeadline;

  /// Invalidates delayed starts/recognition/timers whenever an attempt starts
  /// or ends, the active line changes, or the session pauses. A state check
  /// alone is insufficient: retry/jump can return to listeningForMe while an
  /// old callback is still waiting for audio-session release.
  int _lineGeneration = 0;

  /// Latched true the moment the line's ending appears at the tail of the
  /// transcript. Under noise the recognizer appends garbage AFTER the
  /// actor's final words, so the ending stops being the "last two words"
  /// almost immediately — the latch keeps that evidence.
  bool _lineEndingHeard = false;

  // matchScore is coverage (fraction of the line's words recognized). At/above
  // this, the actor has said essentially the whole line, so we advance after
  // only [_fastConfirmMs] of no-new-results (a snappy "finish line → next line"
  // loop) instead of the long confirm. The timer only fires once the actor
  // actually stops, so a high threshold + short wait can't clip them.
  static const double _fullLineMatchThreshold = 0.9;
  static const int _fastConfirmMs = 200;

  // Session tracking
  /// One history entry per run through the scene, however often it ends.
  String _sessionId = const Uuid().v4();
  late DateTime _sessionStartedAt;
  DateTime? _sessionEndedAt;
  final Set<String> _linesHeard = {};
  final List<LineAttempt> _lineAttempts = [];
  int _currentAttemptCount = 0;
  double _currentBestScore = 0.0;

  // Progress autosave — persist the current line position per
  // production+scene+character+mode so a force-quit (or just leaving) doesn't
  // drop the actor back to the top of the scene next time.
  Timer? _progressSaveTimer;

  /// Force-dismisses the resume toast (see _showResumeSnackBar).
  Timer? _toastTimer;

  /// One 'first result' log per line (see onResult).
  bool _loggedFirstResultForLine = false;
  // When listening for the current line began — used to sanity-check a
  // high match score against physically-possible reading speed.
  DateTime _listeningStartedAt = DateTime.now();
  ProviderSubscription<int>? _progressSub;
  // Cached while the screen is mounted so the debounce timer, app-lifecycle
  // callback, and dispose() can persist progress WITHOUT touching `ref` after
  // the widget is unmounted (Riverpod throws "Using ref ... is unsafe" then).
  String? _persistKey;
  int _lastLineIndex = 0;
  int? _pendingResumeLine; // surfaced as a snackbar once the screen is built

  // STT failed to init (permission denied / recognizer unavailable): skip the
  // per-line wait-for-init poll and let the actor advance by hand.
  bool _sttInitFailed = false;
  bool _sttInitStarted = false;
  String _sttLocale = 'en-US';
  String? _voiceConfigurationWarning;

  /// The rehearsal screen on top. One that is closing can overlap the next by
  /// the length of a page transition, and the voice, the microphone and the
  /// headset buttons are shared: only this screen may use or stop them.
  static _RehearsalScreenState? _onTop;
  bool get _isOnTop => mounted && identical(_onTop, this);

  /// Voices, events and the starting line are in place. Until then nothing is
  /// played: a line could end before anyone listens for its end.
  bool _readyToPlay = false;

  @override
  void initState() {
    super.initState();
    final previous = _onTop;
    _onTop = this;
    _sttAdapt = SttAdaptationService(ref.read(databaseProvider));
    _scrollController = ScrollController();
    WidgetsBinding.instance.addObserver(this);

    _sessionStartedAt = DateTime.now();
    MemoryPressureService.instance.rehearsalStarted(this);
    unawaited(_sweepOldCaptures());

    // Reset to beginning
    WidgetsBinding.instance.addPostFrameCallback((_) {
      previous?._giveWay();
      if (!mounted) return;
      ref.read(currentLineIndexProvider.notifier).state = 0;
      ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
      unawaited(_initAudio());
    });

    // Listen for playback completion to auto-advance (real recordings only)
    _playerSub = _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed &&
          _recordingPlays &&
          _autoPlay &&
          mounted) {
        final rs = ref.read(rehearsalStateProvider);
        if (rs == RehearsalState.playingOther) {
          _recordingPlays = false;
          _dlog.log(LogCategory.rehearsal, 'Recording player completed');
          _onOtherLineFinished();
        }
      }
    });
  }

  /// Another rehearsal has opened. Go quiet before it starts.
  void _giveWay() {
    if (mounted) {
      _invalidateLineSession();
      // The position is shared too, and is about to go back to the top.
      _progressSub?.close();
      _progressSaveTimer?.cancel();
      unawaited(_persistProgress(_lastLineIndex));
      _persistKey = null;
    }
    _stopAudio('anotherRehearsal');
  }

  /// The current line is being played from a recording. A player whose
  /// recording is over says so again when a phone call pauses it, long after
  /// the scene has moved on.
  bool _recordingPlays = false;

  static bool _sweptOldCaptures = false;

  Future<void> _sweepOldCaptures() async {
    if (_sweptOldCaptures) return;
    _sweptOldCaptures = true;
    try {
      await RehearsalTake.sweepLeftovers(await getTemporaryDirectory());
    } catch (e) {
      _dlog.logError(LogCategory.rehearsal, 'Old captures not cleared', e);
    }
  }

  final _dlog = DebugLogService.instance;
  final _mediaControl = MediaControlService.instance;

  Future<void> _initAudio() async {
    try {
      await _setUpAudio();
    } catch (e, stack) {
      // The scene still has to start: Play waits for this to be over.
      _dlog.logError(LogCategory.rehearsal, 'Setting up failed', e, stack);
    }
    if (!_isOnTop) return;
    _preparingVoices.value = null;

    // Begin watching the position so subsequent advances are autosaved. Started
    // *after* the resume read above so the initial reset-to-0 can't clobber a
    // saved checkpoint.
    _startProgressAutosave();

    // Auto-start playback immediately — don't wait for STT. This is also what
    // a tap on Play has been waiting for.
    _readyToPlay = true;
    if (_autoPlay) {
      _processCurrentLine();
    }

    // Let the actor know we picked up where they left off (with an escape hatch).
    if (_pendingResumeLine != null) {
      _showResumeSnackBar(_pendingResumeLine!);
      _pendingResumeLine = null;
    }

    // Defer STT init to background — it's only needed when it's the user's
    // turn to speak, not for TTS playback of other characters' lines.
    // Skip entirely in readthrough mode (no character, no STT needed).
    if (ref.read(rehearsalModeProvider) != RehearsalMode.readthrough) {
      _startSpeechRecognition();
    }
  }

  void _onVoiceFinished() {
    if (_autoPlay && mounted) {
      _onOtherLineFinished();
    }
  }

  Future<void> _setUpAudio() async {
    _dlog.log(LogCategory.rehearsal, 'Rehearsal starting');
    _dlog.startMemoryMonitoring();

    final character = ref.read(rehearsalCharacterProvider) ?? 'unknown';
    final rehearsalMode = ref.read(rehearsalModeProvider);
    AnalyticsService.instance.logRehearsalStarted(
      character: character,
      mode: rehearsalMode.name,
    );

    // Keep screen on during rehearsal
    WakelockPlus.enable();

    // Before anything that takes time or can fail: a line whose end nobody
    // hears leaves the scene on "Playing" for good.
    _tts.setCompletionHandler(_onVoiceFinished);
    // Pipelining anchor: the moment a line's audio starts playing, queue
    // synthesis for the upcoming lines so it overlaps the playback.
    _tts.onPlaybackStarted = _prefetchUpcomingOtherLines;

    // A phone call / Siri / unplugged headphones kills the audio engine and
    // (on the playback path) never delivers a completion — the state machine
    // used to strand on "Playing" forever. Pause cleanly instead; the actor
    // resumes with the Pause/Resume button.
    _stt.onAudioInterruption = (began, shouldResume) {
      if (!mounted || !began) return;
      _pauseForInterruption('Audio was interrupted');
    };
    _stt.onAudioRouteLost = () {
      if (!mounted) return;
      _pauseForInterruption('Headphones disconnected');
    };
    _stt.onRecordingLost = _onRecordingLost;

    // Show AirPods/Action Button hint for the first 5 sessions
    final prefs = await SharedPreferences.getInstance();
    // Guard after every await: backing out of the screen during init would
    // otherwise use ref/setState after unmount (crash) and re-activate media
    // controls AFTER dispose() deactivated them, leaving lock-screen controls
    // hijacked app-wide. Same bug class as the fixed _persistProgress crash.
    if (!_isOnTop) return;
    // Android has no media-button support yet, so nothing to hint at there.
    final hintCount = prefs.getInt('jumpback_hint_shown') ?? 0;
    if (Platform.isIOS && hintCount < 5) {
      setState(() => _showJumpBackHint = true);
      prefs.setInt('jumpback_hint_shown', hintCount + 1);
    }

    // Activate AirPods / lock screen remote controls
    _mediaControl.activate(
      onJumpBack: _handleRemoteJumpBack,
      onSkip: _handleRemoteSkip,
      onPlayPause: _handleRemotePlayPause,
    );
    // Loading the voices again (they are unloaded when memory runs low) takes
    // several seconds. Say so rather than sit there.
    final slowVoices = Timer(const Duration(milliseconds: 300), () {
      if (mounted) _preparingVoices.value = (0, 0);
    });
    try {
      await _tts.init();
    } finally {
      slowVoices.cancel();
    }
    if (!_isOnTop) return;
    _preparingVoices.value = null;
    _maybeWarnSystemVoiceFallback();

    final production = ref.read(currentProductionProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final script = ref.read(currentScriptProvider);

    // Use per-character locale if set, otherwise production default
    var locale = production?.locale ?? 'en-US';
    if (production != null && myCharacter != null) {
      final charLocale = await VoiceConfigService.instance.getLocale(
        production.id,
        myCharacter,
      );
      if (charLocale != null) locale = charLocale;
    }

    // Set system TTS locale and assign voices
    await _tts.setLocale(locale);
    if (!_isOnTop) return;
    await _assignVoices(production, script, locale);
    if (!_isOnTop) return;

    if (Platform.isAndroid) {
      // The events only arrive while the app holds audio focus.
      await PlaybackSession.ensurePlayback();
      final interruptions = await AndroidAudioInterruptions.listen(
        onInterrupted: () {
          if (mounted) _pauseForInterruption('Audio was interrupted');
        },
        onRouteLost: () {
          if (mounted) _pauseForInterruption('Headphones disconnected');
        },
      );
      if (!_isOnTop) {
        unawaited(interruptions.cancel());
        return;
      }
      _androidInterruptions = interruptions;
    }

    // Decide the starting line: a saved checkpoint (resume where they left off)
    // takes precedence; otherwise Cue Practice jumps a few lines before the
    // actor's first line, and other modes start from the beginning.
    final mode = ref.read(rehearsalModeProvider);
    final scene = ref.read(selectedSceneProvider);

    int? resumeIdx;
    if (script != null && scene != null) {
      final dialogueLines = _getRehearsalLines(script, scene, myCharacter);
      resumeIdx = await _loadProgressCheckpoint(
        production,
        scene,
        myCharacter,
        dialogueLines.length,
      );
      if (!_isOnTop) return;
    }

    if (ref.read(currentLineIndexProvider) != 0) {
      // The actor has already moved on while the voices were loading.
    } else if (resumeIdx != null) {
      ref.read(currentLineIndexProvider.notifier).state = resumeIdx;
      _scrollToCurrentLine();
      _pendingResumeLine = resumeIdx;
    } else if (mode == RehearsalMode.cuePractice &&
        script != null &&
        myCharacter != null &&
        scene != null) {
      final dialogueLines = _getRehearsalLines(script, scene, myCharacter);
      final firstMyIdx = dialogueLines.indexWhere(
        (l) => l.isForCharacter(myCharacter),
      );
      if (firstMyIdx > 0) {
        // Start 3 lines before actor's first line (minimum 0)
        final startIdx = (firstMyIdx - 3).clamp(0, dialogueLines.length - 1);
        ref.read(currentLineIndexProvider.notifier).state = startIdx;
        _scrollToCurrentLine();
      }
    }
  }

  void _startSpeechRecognition() {
    if (_sttInitStarted) return;
    _sttInitStarted = true;
    // The recognizer listens to the ACTOR's speech, so it follows the
    // DEVICE locale — never the production's dialect. A British-dialect
    // P&P handed en-GB to SFSpeechRecognizer, which heard an American
    // actor as "I feels your" / "Bennel" and starved endpointing of
    // results. The dialect keeps shaping TTS voices.
    final device = ui.PlatformDispatcher.instance.locale;
    _sttLocale = device.languageCode == 'en' && device.countryCode != null
        ? '${device.languageCode}-${device.countryCode}'
        : 'en-US';
    unawaited(
      _initSttDeferred(
        ref.read(currentProductionProvider),
        ref.read(rehearsalCharacterProvider),
        ref.read(currentScriptProvider),
        _sttLocale,
      ),
    );
  }

  /// Kokoro (AI voices) silently degrading to robotic system voices was a
  /// real user complaint — say it out loud, once per app session, with the
  /// reason.
  static bool _systemVoiceNoticeShown = false;

  /// Lifts a toast clear of the controls, which must stay usable under it.
  static const _toastMargin = EdgeInsets.fromLTRB(16, 0, 16, 120);

  Future<void> _maybeWarnSystemVoiceFallback() async {
    if (_systemVoiceNoticeShown) return;
    if (_tts.activeEngine != TtsEngine.system) return;
    _systemVoiceNoticeShown = true;

    String reason;
    if (!Platform.isIOS) {
      reason = 'AI voices aren\'t supported on this device yet';
    } else if (await ModelDownloadService.instance.isKokoroReady()) {
      reason = 'the AI voice model failed to load';
      _dlog.logError(
        LogCategory.tts,
        'Kokoro model is downloaded but did not load — using system voices',
      );
    } else {
      reason =
          'the AI voice model isn\'t downloaded '
          '(Settings → AI Models)';
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showAutoToast(
      SnackBar(
        content: Text('Using system voices — $reason.'),
        behavior: SnackBarBehavior.floating,
        margin: _toastMargin,
        duration: const Duration(seconds: 6),
      ),
    );
  }

  Future<void> _initSttDeferred(
    dynamic production,
    String? myCharacter,
    ParsedScript? script,
    String locale,
  ) async {
    final sttOk = await _stt.init(locale: locale, microphone: true);
    if (!mounted) return;
    // Android: warm the on-device recognizer NOW, while the opening lines
    // play — a lazy start on the actor's first line cost 11 s (model load
    // competing with TTS synthesis) with the mic dead the whole time.
    if (Platform.isAndroid) {
      unawaited(LiveAsrService.instance.ensureStarted());
    }
    if (!sttOk && !Platform.isAndroid) {
      // Said on the actor's first line, where they can act on it.
      _sttInitFailed = true;
      _dlog.logError(
        LogCategory.stt,
        'Rehearsal: STT init failed — line matching disabled this session',
      );
    }

    // Build STT vocabulary from script for correction
    if (script != null && production != null) {
      _sttVocab.buildFromScript(production.id, script.lines);
    }
    // Check for per-actor or per-production STT adapter
    if (production != null && myCharacter != null) {
      _activeAdapter = _sttAdapt.getBestAdapter(production.id, myCharacter);
      if (_activeAdapter != null) {
        debugPrint('Rehearsal: custom STT adaptation enabled');
      }
    }
  }

  // ── Progress autosave ─────────────────────────────────
  //
  // The live position lives in [currentLineIndexProvider] (in-memory). Without
  // persistence, a force-quit or even just backgrounding mid-scene drops the
  // actor back to line 0. We checkpoint the index per
  // production+scene+character+mode (mode matters because Cue Practice uses a
  // filtered line list with a different index space) and resume on re-entry.

  String? _progressKey(
    dynamic production,
    ScriptScene scene,
    String? character,
  ) {
    final pid = production?.id;
    if (pid == null) return null;
    final mode = ref.read(rehearsalModeProvider).name;
    return 'rehearsal_pos:$pid:${scene.sceneName}:${character ?? '_all'}:$mode';
  }

  /// Reads a saved checkpoint for the current scene. Returns the resume index
  /// only when it's a meaningful mid-scene position; expires stale checkpoints.
  Future<int?> _loadProgressCheckpoint(
    dynamic production,
    ScriptScene scene,
    String? character,
    int lineCount,
  ) async {
    final key = _progressKey(production, scene, character);
    if (key == null) return null;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(key);
    if (raw == null) return null;

    final parts = raw.split('|');
    final idx = int.tryParse(parts.first) ?? 0;
    if (parts.length > 1) {
      final millis = int.tryParse(parts[1]);
      if (millis != null) {
        final age = DateTime.now().millisecondsSinceEpoch - millis;
        if (age > const Duration(days: 14).inMilliseconds) {
          await prefs.remove(key);
          return null;
        }
      }
    }
    // Only resume from a real mid-scene position (not the very start or a stale
    // index past the end of a since-edited script).
    if (idx <= 0 || idx >= lineCount) return null;
    return idx;
  }

  void _startProgressAutosave() {
    // Seed the cache while we're definitely mounted.
    _lastLineIndex = ref.read(currentLineIndexProvider);
    _persistKey = _currentProgressKey();
    _progressSub = ref.listenManual<int>(currentLineIndexProvider, (
      prev,
      next,
    ) {
      // Refresh the cache from inside the (mounted) listener so the debounce
      // timer and dispose() can persist without reading ref after unmount.
      _lastLineIndex = next;
      _persistKey = _currentProgressKey() ?? _persistKey;
      // Debounce: advancing fires rapidly during a readthrough.
      _progressSaveTimer?.cancel();
      _progressSaveTimer = Timer(
        const Duration(milliseconds: 600),
        () => _persistProgress(next),
      );
    });
  }

  /// Build the checkpoint key from providers. Uses `ref`, so call ONLY while
  /// the widget is mounted (autosave setup + the listener).
  String? _currentProgressKey() {
    final production = ref.read(currentProductionProvider);
    final scene = ref.read(selectedSceneProvider);
    final character = ref.read(rehearsalCharacterProvider);
    if (scene == null) return null;
    return _progressKey(production, scene, character);
  }

  /// Persist the checkpoint using the cached key — never touches `ref`, so it is
  /// safe from the debounce timer, the app-lifecycle callback, and dispose(),
  /// even after the screen has been unmounted.
  Future<void> _persistProgress(int idx) async {
    final key = _persistKey;
    if (key == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (idx <= 0) {
      await prefs.remove(key);
    } else {
      await prefs.setString(
        key,
        '$idx|${DateTime.now().millisecondsSinceEpoch}',
      );
    }
  }

  Future<void> _clearProgressCheckpoint() async {
    final production = ref.read(currentProductionProvider);
    final scene = ref.read(selectedSceneProvider);
    final character = ref.read(rehearsalCharacterProvider);
    if (scene == null) return;
    final key = _progressKey(production, scene, character);
    if (key == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }

  /// Brief, non-blocking toast. `duration` alone is NOT enough: Flutter keeps a
  /// SnackBar up indefinitely when the platform reports accessible navigation,
  /// and any snackbar queued behind it extends the bar's presence — which is
  /// how this ended up docked over the controls for a whole 2-minute run.
  /// So: float it above the content, and force-dismiss on our own timer.
  void _showResumeSnackBar(int idx) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showAutoToast(
        SnackBar(
          content: Text('Resumed at line ${idx + 1}'),
          behavior: SnackBarBehavior.floating,
          margin: _toastMargin,
          duration: const Duration(seconds: 3),
        ),
      );
    _toastTimer?.cancel();
    _toastTimer = Timer(const Duration(seconds: 3), () {
      // Not `mounted`-guarded on the messenger: it outlives this screen, and
      // hiding a snackbar that already went away is a no-op.
      messenger.hideCurrentSnackBar();
    });
  }

  void _cancelLineTimers() {
    _lineGeneration++;
    _deferredProcess?.cancel();
    _deferredProcess = null;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _matchConfirmTimer?.cancel();
    _matchConfirmTimer = null;
    _strongMatchDeadline?.cancel();
    _strongMatchDeadline = null;
  }

  void _invalidateLineSession() {
    _cancelLineTimers();
    _manualAdvance.value = false;
    _notice.value = null;
  }

  bool _isCurrentLineSession(int generation) =>
      mounted && generation == _lineGeneration;

  /// Silence everything and drop an unfinished capture. The capture goes
  /// first: `stop` on its own would leave it open.
  void _stopAudio(String reason) {
    _recordingPlays = false;
    _abandonCapture();
    unawaited(_tts.stop(reason: reason));
    unawaited(_stt.stop(discard: true));
    unawaited(_player.stop().catchError((_) {}));
  }

  void _releasePrefetchedAudio() {
    for (final preparedChunks in _ttsPrefetch.values) {
      unawaited(_tts.releasePreparedKokoro(preparedChunks));
    }
    _ttsPrefetch.clear();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute) rehearsalCoveredObserver.subscribe(this, route);
  }

  /// A page opened above this one: AI Models from the notice, or an invite
  /// link. The scene must not go on behind it, nor the microphone stay open.
  @override
  void didPushNext() {
    // The router tells it while it builds.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _pauseForInterruption('Paused while you were away');
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_recheckMicrophone());
    // Backgrounding is the most likely moment before a force-quit — checkpoint now.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _persistProgress(_lastLineIndex);
    }
  }

  /// The actor may be back from allowing the microphone in Settings.
  ///
  /// Coming back proves nothing by itself: the app is also paused and resumed
  /// by the system's own permission question. Trying again on every resume
  /// could therefore bring up the next question, and so on for ever.
  Future<void> _recheckMicrophone() async {
    if (_usesRecordOnlyCapture) {
      if (!_manualAdvance.value) return;
      final allowed = await _stt.microphoneAllowed();
      if (!mounted) return;
      final sentToSettings = _sentToSettings;
      _sentToSettings = false;
      if (!(allowed ?? sentToSettings)) return;
    } else if (_sttInitFailed) {
      final ok = await _stt.init(locale: _sttLocale, microphone: true);
      if (!mounted || !ok) return;
      _sttInitFailed = false;
    }
    if (_manualAdvance.value) _processCurrentLine(sameLine: true);
  }

  /// The actor used Fix in Settings since the last attempt to listen.
  bool _sentToSettings = false;

  Future<void> _openSystemSettings() async {
    _sentToSettings = true;
    final messenger = ScaffoldMessenger.of(context);
    if (await _stt.openAppSettings()) return;
    messenger.showAutoToast(
      const SnackBar(
        content: Text(
          "Open your device's Settings, find CastCircle, and allow the "
          'microphone and speech recognition.',
        ),
        duration: Duration(seconds: 8),
      ),
    );
  }

  @override
  void dispose() {
    rehearsalCoveredObserver.unsubscribe(this);
    MemoryPressureService.instance.rehearsalEnded(this);
    WidgetsBinding.instance.removeObserver(this);
    // Stop listening + debouncing first so nothing reads `ref` during teardown,
    // then persist the final position from the cached key/index (no `ref`).
    _progressSub?.close();
    _progressSaveTimer?.cancel();
    _deferredProcess?.cancel();
    _preparingVoices.dispose();
    _persistProgress(_lastLineIndex);
    _dlog.log(LogCategory.rehearsal, 'Rehearsal ended');
    _cancelLineTimers();
    _toastTimer?.cancel();
    _undoTimer?.cancel();
    unawaited(_androidInterruptions?.cancel());
    // Before _stt.stop() below, which does not close a capture.
    _abandonCapture();
    _deleteTakes();
    _releasePrefetchedAudio();
    _takeCount.dispose();
    _lineHelp.dispose();
    _manualAdvance.dispose();
    _notice.dispose();
    _undoRestart.dispose();
    _micLevel.dispose();
    _recognizedText.dispose();
    _matchScore.dispose();
    _showMatchFeedback.dispose();
    _scrollController.dispose();
    _playerSub?.cancel();
    unawaited(
      _player.dispose().catchError((Object e) {
        _dlog.logError(LogCategory.rehearsal, 'Player close failed', e);
      }),
    );
    // The services outlive this screen: do not leave them holding on to it.
    _tts.removeHandlers(
      completion: _onVoiceFinished,
      playbackStarted: _prefetchUpcomingOtherLines,
    );
    if (identical(_onTop, this)) {
      _onTop = null;
      _stopSharedServices();
    }
    // Note: the production-level recording subscription is owned by the
    // home screen (set up when the production is opened) — do not tear
    // it down here or castmates' new recordings stop arriving.
    super.dispose();
  }

  void _stopSharedServices() {
    WakelockPlus.disable(); // Allow screen to sleep again
    _dlog.stopMemoryMonitoring();
    _stt.onAudioInterruption = null;
    _stt.onAudioRouteLost = null;
    _stt.onRecordingLost = null;
    _tts.stop(reason: 'dispose');
    _stt.stop();
    if (Platform.isAndroid) {
      // Detach callbacks but keep the recognizer engine WARM: stopping it
      // here orphaned the in-flight load of the next rehearsal (scene switch
      // = dispose + immediate restart), which then ran its first lines with
      // live matching dead. It holds ~150 MB and takes ~8 s to load, so it
      // goes only once no rehearsal has wanted it for a while.
      SttChannel.instance.onPcm = null;
      LiveAsrService.instance.onPartial = null;
      LiveAsrService.instance.stopWhenIdle();
    }
    _mediaControl.deactivate();
  }

  /// Assign voices to all characters. Batches SharedPreferences reads
  /// to avoid sequential await per character.
  Future<void> _assignVoices(
    dynamic production,
    ParsedScript? script,
    String locale,
  ) async {
    if (script == null) return;
    final voiceConfig = VoiceConfigService.instance;

    if (production != null) {
      // Batch-load overrides and genders in one go
      final genderOverrides = await voiceConfig.getGenders(production.id);
      Map<String, CharacterVoiceConfig> overrides;
      try {
        overrides = await voiceConfig.getOverrides(production.id);
      } on VoiceOverridesCorruptException catch (error, stack) {
        _dlog.logError(
          LogCategory.rehearsal,
          'Rehearsal using default voices because overrides are unreadable',
          error,
          stack,
        );
        if (!mounted) return;
        setState(() {
          _voiceConfigurationWarning =
              'Saved character voice overrides could not be read. This '
              'rehearsal is using default voices, and the saved settings '
              'were left unchanged.';
        });
        overrides = const {};
      }
      final preset = await voiceConfig.getPreset(production.id, locale: locale);

      // Compute adjacency-aware default assignments
      final autoAssignment = VoiceConfigService.assignVoicesFromScript(
        lines: script.lines,
        characters: script.characters,
        femaleVoices: preset.femaleVoices,
        maleVoices: preset.maleVoices,
        genderOverrides: genderOverrides,
      );

      for (var i = 0; i < script.characters.length; i++) {
        final char = script.characters[i];
        final gender = genderOverrides[char.name] ?? char.gender;

        // Manual override takes priority
        String voiceId;
        double speed;
        final override = overrides[char.name];
        if (override != null) {
          voiceId = override.voiceId;
          speed = override.speed;
        } else {
          voiceId = autoAssignment[char.name] ?? 'af_heart';
          speed = preset.defaultSpeed;
        }

        _tts.assignVoice(
          char.name,
          i,
          voiceId: voiceId,
          speed: speed,
          locale: locale,
          isMale: gender == CharacterGender.male,
        );
      }
    } else {
      // No production — still use adjacency-aware assignment with defaults
      final autoAssignment = VoiceConfigService.assignVoicesFromScript(
        lines: script.lines,
        characters: script.characters,
        femaleVoices: VoicePresets.modernAmerican.femaleVoices,
        maleVoices: VoicePresets.modernAmerican.maleVoices,
      );
      for (var i = 0; i < script.characters.length; i++) {
        final char = script.characters[i];
        _tts.assignVoice(
          char.name,
          i,
          voiceId: autoAssignment[char.name],
          locale: locale,
          isMale: char.gender == CharacterGender.male,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Drop any prefetched TTS audio when the line set changes (different scene)
    // so we never play stale paths for a line that no longer exists.
    ref.listen<ScriptScene?>(selectedSceneProvider, (prev, next) {
      if (prev != next) _releasePrefetchedAudio();
    });

    final script = ref.watch(currentScriptProvider);
    final scene = ref.watch(selectedSceneProvider);
    final myCharacter = ref.watch(rehearsalCharacterProvider);
    final jumpBackLines = ref.watch(jumpBackLinesProvider);

    if (script == null || scene == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Rehearsal')),
        body: const Center(child: Text('No scene selected')),
      );
    }

    final mode = ref.watch(rehearsalModeProvider);
    final dialogueLines = _getRehearsalLines(script, scene, myCharacter);

    // REBUILD-STORM FIX: currentLineIndexProvider and rehearsalStateProvider
    // are the app's fastest-changing providers (every line advance, every
    // STT state flip). They used to be watched HERE, so each advance rebuilt
    // the entire screen — including every realized list row (the large
    // cacheExtent keeps ~dozens alive). Every consumer of the pair below is
    // now a scoped Consumer, and the line list itself never rebuilds on an
    // advance: rows subscribe to their own `select`s (see _buildScriptView).
    bool isMyLineAt(int idx) {
      if (mode == RehearsalMode.readthrough || myCharacter == null) {
        return false;
      }
      if (idx >= dialogueLines.length) return false;
      return dialogueLines[idx].isForCharacter(myCharacter);
    }

    final screen = Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Consumer(
              builder: (context, ref, _) {
                final currentIdx = ref.watch(currentLineIndexProvider);
                final rehearsalState = ref.watch(rehearsalStateProvider);
                final progress = dialogueLines.isEmpty
                    ? 0.0
                    : currentIdx / dialogueLines.length;
                return Column(
                  children: [
                    _buildTopBar(
                      context,
                      scene,
                      progress,
                      rehearsalState,
                      mode,
                      isMyLineAt(currentIdx),
                    ),
                    LinearProgressIndicator(
                      value: progress,
                      backgroundColor: Colors.grey[900],
                      color: isMyLineAt(currentIdx)
                          ? Theme.of(context).colorScheme.primary
                          : Colors.grey[600],
                    ),
                  ],
                );
              },
            ),
            // Session-start voice pre-roll progress (see _preRollVoices).
            ValueListenableBuilder<(int, int)?>(
              valueListenable: _preparingVoices,
              builder: (context, prep, _) {
                if (prep == null) return const SizedBox.shrink();
                final (done, total) = prep;
                return Container(
                  width: double.infinity,
                  color: Colors.grey[900],
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          value: total == 0 ? null : done / total,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          total == 0
                              ? 'Preparing voices…'
                              : 'Preparing voices… $done of $total',
                          style: TextStyle(
                            color: Colors.grey[300],
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            if (_voiceConfigurationWarning case final warning?)
              Container(
                width: double.infinity,
                color: Colors.amber.shade900,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
                child: Text(
                  warning,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
              ),
            Expanded(
              // Rebuilds only when completion flips, not per advance.
              child: Consumer(
                builder: (context, ref, _) {
                  final isComplete = ref.watch(
                    currentLineIndexProvider.select(
                      (i) => i >= dialogueLines.length,
                    ),
                  );
                  return isComplete
                      ? _buildCompletionView(
                          context,
                          scene,
                          dialogueLines,
                          myCharacter,
                        )
                      : _buildScriptView(
                          context,
                          script,
                          dialogueLines,
                          myCharacter,
                        );
                },
              ),
            ),
            // Match feedback for STT. Listens instead of reading the field so
            // a new partial result repaints this bar alone.
            Consumer(
              builder: (context, ref, _) {
                final onMyLine = ref.watch(
                  currentLineIndexProvider.select((i) => isMyLineAt(i)),
                );
                if (!onMyLine) return const SizedBox.shrink();
                return ValueListenableBuilder<bool>(
                  valueListenable: _showMatchFeedback,
                  builder: (context, show, _) => show
                      ? _buildMatchFeedback(context)
                      : const SizedBox.shrink(),
                );
              },
            ),
            // AirPods / Action Button hint
            if (_showJumpBackHint && MediaQuery.sizeOf(context).height >= 480)
              Consumer(
                builder: (context, ref, _) {
                  final isComplete = ref.watch(
                    currentLineIndexProvider.select(
                      (i) => i >= dialogueLines.length,
                    ),
                  );
                  return isComplete
                      ? const SizedBox.shrink()
                      : _buildJumpBackHint(context);
                },
              ),
            _buildNoticeStrip(),
            Consumer(
              builder: (context, ref, _) {
                final currentIdx = ref.watch(currentLineIndexProvider);
                final rehearsalState = ref.watch(rehearsalStateProvider);
                return ValueListenableBuilder<bool>(
                  valueListenable: _manualAdvance,
                  builder: (context, manual, _) => _buildControls(
                    rehearsalState,
                    isMyLine: isMyLineAt(currentIdx),
                    manualAdvance: manual,
                    currentIdx: currentIdx,
                    totalLines: dialogueLines.length,
                    jumpBackLines: mode == RehearsalMode.cuePractice
                        ? 2
                        : jumpBackLines,
                    hasOwnLines:
                        mode != RehearsalMode.readthrough &&
                        myCharacter != null,
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );

    return ValueListenableBuilder<int>(
      valueListenable: _takeCount,
      // The system back gesture must ask about takes just as the X does.
      builder: (context, takes, child) => PopScope(
        canPop: takes == 0,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _savePartialSession();
          } else {
            unawaited(_leave());
          }
        },
        child: child!,
      ),
      child: screen,
    );
  }

  /// One strip at a time above the controls: Undo while it is offered, else
  /// whatever the current line needs.
  Widget _buildNoticeStrip() => ListenableBuilder(
    listenable: Listenable.merge([_undoRestart, _notice]),
    builder: (context, _) {
      final notice = _undoRestart.value != null
          ? RehearsalNotice(
              'Back to the top',
              actionLabel: 'Undo',
              onAction: _undoLastRestart,
            )
          : _notice.value;
      if (notice == null) return const SizedBox.shrink();
      return RehearsalNoticeStrip(notice: notice);
    },
  );

  Widget _buildTopBar(
    BuildContext context,
    ScriptScene scene,
    double progress,
    RehearsalState rehearsalState,
    RehearsalMode mode,
    bool isMyLine,
  ) => RehearsalTopBar(
    sceneName: scene.sceneName,
    modeLabel: rehearsalModeLabel(mode),
    linesHidden:
        ref.watch(hideMyLinesProvider) && mode != RehearsalMode.readthrough,
    turn: _buildStateChip(rehearsalState, isMyLine),
    progress: progress,
    onClose: _leave,
    onDisplayOptions: () => RehearsalOptionsSheet.show(
      context,
      showQuietSetting: mode != RehearsalMode.readthrough,
      recognitionIsPersonal: _activeAdapter != null,
    ),
  );

  Widget _buildStateChip(RehearsalState state, bool isMyLine) {
    final grey = Colors.grey[400]!;
    return switch (state) {
      RehearsalState.playingOther => TurnChip(
        label: 'Playing',
        icon: Icons.volume_up,
        color: Colors.green[300]!,
      ),
      RehearsalState.listeningForMe => TurnChip(
        label: 'Listening',
        icon: Icons.mic,
        color: Colors.orange[300]!,
        announce: true,
      ),
      RehearsalState.prompting => TurnChip(
        label: 'Prompt',
        icon: Icons.record_voice_over,
        color: Colors.lightBlue[200]!,
      ),
      RehearsalState.paused => TurnChip(
        label: 'Paused',
        icon: Icons.pause,
        color: grey,
      ),
      RehearsalState.sceneComplete => TurnChip(
        label: 'Done',
        icon: Icons.check,
        color: Colors.lightBlue[200]!,
      ),
      RehearsalState.ready when isMyLine => TurnChip(
        label: 'Your line',
        icon: Icons.mic,
        color: Colors.orange[300]!,
        announce: true,
      ),
      RehearsalState.ready => TurnChip(
        label: 'Ready',
        icon: Icons.hourglass_empty,
        color: grey,
      ),
    };
  }

  Widget _buildScriptView(
    BuildContext context,
    ParsedScript script,
    List<ScriptLine> dialogueLines,
    String? myCharacter,
  ) {
    // Hoisted out of itemBuilder: with cacheExtent forcing ~145 rows built,
    // a per-row indexWhere over the cast was O(rows × characters) per frame.
    final script = ref.read(currentScriptProvider);
    final charIndexByName = <String, int>{
      if (script != null)
        for (var i = 0; i < script.characters.length; i++)
          script.characters[i].name: i,
    };
    // Watched ONCE here, not inside itemBuilder — per-item watches gave
    // every built row its own provider subscription.
    final baseFontSize = ref.watch(rehearsalFontSizeProvider);
    final hideMyLines = ref.watch(hideMyLinesProvider);
    final mode = ref.read(rehearsalModeProvider);

    final list = ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      // Generous cache so _currentLineKey is materialized for key-based
      // scrolling across normal advances (estimated-offset fallback covers
      // long jumps). Was 10000 — with the per-advance rebuild storm fixed,
      // the remaining cost of cached rows is construction on the RARE full
      // rebuild, but ~30-50 rows a side is still plenty.
      cacheExtent: 3000,
      itemCount: dialogueLines.length,
      itemBuilder: (context, index) {
        final line = dialogueLines[index];
        final isMe =
            mode != RehearsalMode.readthrough &&
            myCharacter != null &&
            line.isForCharacter(myCharacter);

        // For multi-character lines, use first individual for color lookup
        final colorLookupName = line.multiCharacters.isNotEmpty
            ? line.multiCharacters.first
            : line.character;
        final charIdx = charIndexByName[colorLookupName] ?? -1;

        // Each row watches ONLY its own derived booleans: on a line advance
        // exactly the outgoing and incoming rows rebuild (their selects
        // flip); every other realized row's subscriptions are unchanged.
        return Consumer(
          builder: (context, ref, _) {
            final isCurrent = ref.watch(
              currentLineIndexProvider.select((i) => i == index),
            );
            final isPast = ref.watch(
              currentLineIndexProvider.select((i) => index < i),
            );
            // Only the current row shows state-dependent chrome (mic pulse /
            // speaker icon), so only it subscribes to the STT state flips.
            final rehearsalState = isCurrent
                ? ref.watch(rehearsalStateProvider)
                : RehearsalState.ready;
            final fontSize = isCurrent ? baseFontSize : baseFontSize - 3;
            final color = charIdx >= 0
                ? AppTheme.colorForCharacter(charIdx)
                : Colors.grey;

            double opacity;
            if (isCurrent) {
              opacity = 1.0;
            } else if (isPast) {
              opacity = 0.25;
            } else {
              opacity = 0.5;
            }
            // Alpha baked into each color instead of an Opacity widget: a
            // non-1.0 Opacity forces a saveLayer offscreen buffer PER ROW, and
            // with cacheExtent building the whole scene every rebuild handed the
            // raster thread hundreds of them.
            Color dim(Color c) =>
                opacity == 1.0 ? c : c.withValues(alpha: opacity);

            return Container(
              key: isCurrent ? _currentLineKey : null,
              margin: const EdgeInsets.symmetric(vertical: 6),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isCurrent
                    ? (isMe
                          ? Theme.of(
                              context,
                            ).colorScheme.primary.withValues(alpha: 0.15)
                          : Colors.grey[900])
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                border: isCurrent
                    ? Border.all(
                        color: isMe
                            ? Theme.of(context).colorScheme.primary
                            : Colors.grey[700]!,
                        width: isMe ? 2 : 1,
                      )
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: dim(color),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          isMe ? 'YOU (${line.character})' : line.character,
                          style: TextStyle(
                            color: dim(color),
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      if (isCurrent && isMe) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child:
                                  rehearsalState ==
                                      RehearsalState.listeningForMe
                                  ? _pulsingMic(context)
                                  : _yourLineTag(context),
                            ),
                          ),
                        ),
                      ],
                      if (isCurrent &&
                          !isMe &&
                          rehearsalState == RehearsalState.playingOther) ...[
                        const SizedBox(width: 8),
                        Icon(
                          Icons.volume_up,
                          size: 14,
                          color: Colors.green[400],
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (line.stageDirection.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        '(${line.stageDirection})',
                        style: TextStyle(
                          fontStyle: FontStyle.italic,
                          color: dim(Colors.grey[600]!),
                          fontSize: 13,
                        ),
                      ),
                    ),
                  // Hide the actor's upcoming lines in blind mode, apart
                  // from what they asked to see of the current one.
                  if (hideMyLines && isMe && !isPast)
                    ValueListenableBuilder<_LineHelp>(
                      valueListenable: _lineHelp,
                      builder: (context, help, _) {
                        final shown = isCurrent ? help : _LineHelp.none;
                        final hidden = shown == _LineHelp.none;
                        return Text(
                          switch (shown) {
                            _LineHelp.none => 'Say your line...',
                            _LineHelp.opening => _openingWords(line),
                            _LineHelp.whole => line.text,
                          },
                          style: TextStyle(
                            color: dim(
                              hidden ? Colors.grey[400]! : Colors.white,
                            ),
                            fontSize: fontSize,
                            height: 1.4,
                            fontStyle: hidden
                                ? FontStyle.italic
                                : FontStyle.normal,
                          ),
                        );
                      },
                    )
                  else
                    Text(
                      line.text,
                      style: TextStyle(
                        color: dim(Colors.white),
                        fontSize: fontSize,
                        height: 1.4,
                      ),
                    ),
                  // Show recognized text under current line if listening.
                  // Only the current line subscribes, so a partial result
                  // repaints one Text instead of every built list item.
                  if (isCurrent && isMe)
                    ValueListenableBuilder<String>(
                      valueListenable: _recognizedText,
                      builder: (context, recognized, _) => recognized.isEmpty
                          ? const SizedBox.shrink()
                          : Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                recognized,
                                style: TextStyle(
                                  color: Colors.grey[400],
                                  fontSize: 14,
                                  fontStyle: FontStyle.italic,
                                ),
                              ),
                            ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
    // Cap the reading column on tablets so script lines stay comfortably
    // readable instead of stretching the full iPad width. Full-width on phones.
    return ContentConstraint(maxWidth: 760, child: list);
  }

  Widget _yourLineTag(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.mic, size: 16, color: color),
        const SizedBox(width: 4),
        Text(
          'YOUR LINE',
          style: TextStyle(
            color: color,
            fontSize: 12,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }

  Widget _pulsingMic(BuildContext context) {
    // Mic glow follows the actor's actual voice level (smoothed RMS from
    // the native tap) instead of a fixed animation — speaking visibly
    // "lights up" the indicator. Only this widget listens to the ~12Hz level
    // stream, so the rest of the screen doesn't rebuild with it.
    return ValueListenableBuilder<double>(
      valueListenable: _micLevel,
      builder: (context, level, _) {
        final intensity = (level / 0.15).clamp(0.0, 1.0);
        return AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: Colors.orange.withValues(alpha: 0.10 + 0.25 * intensity),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.mic,
                size: 16 + 3 * intensity,
                color: Color.lerp(
                  Colors.orange[300],
                  Colors.orange[600],
                  intensity,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                'LISTENING...',
                style: TextStyle(
                  color: Colors.orange[400],
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMatchFeedback(BuildContext context) {
    final threshold = ref.read(matchThresholdProvider) / 100.0;

    // The score changes with every partial result — rebuild just this bar.
    return ValueListenableBuilder<double>(
      valueListenable: _matchScore,
      builder: (context, score, _) {
        final matched = score >= threshold;
        final percentage = (score * 100).toInt();

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: matched
              ? Colors.green.withValues(alpha: 0.2)
              : Colors.orange.withValues(alpha: 0.2),
          child: Row(
            children: [
              Icon(
                matched ? Icons.check_circle : Icons.info_outline,
                color: matched ? Colors.green[300] : Colors.orange[300],
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  matched ? 'Match! $percentage%' : '$percentage% — keep going',
                  style: TextStyle(
                    color: matched ? Colors.green[300] : Colors.orange[300],
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCompletionView(
    BuildContext context,
    ScriptScene scene,
    List<ScriptLine> dialogueLines,
    String? myCharacter,
  ) => RehearsalSummaryView(
    sceneName: scene.sceneName,
    score: RehearsalScore.of(
      _lineAttempts,
      ownLines: myCharacter == null
          ? 0
          : dialogueLines.where((l) => l.isForCharacter(myCharacter)).length,
    ),
    duration: (_sessionEndedAt ?? DateTime.now()).difference(_sessionStartedAt),
    linesHeard: _linesHeard.length,
    hasPart: myCharacter != null,
    unsavedTakes: _takeCount,
    onSaveTakes: _offerToSaveTakes,
    onRehearse: _rehearseNow,
    onRunAgain: _restartScene,
    onHistory: () => context.push('/history'),
    onLeave: _leave,
  );

  Widget _buildJumpBackHint(BuildContext context) {
    return Container(
      color: Colors.blueGrey[900],
      padding: const EdgeInsets.only(left: 16),
      child: Row(
        children: [
          Icon(Icons.headphones, size: 16, color: Colors.blueGrey[100]),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                style: TextStyle(color: Colors.blueGrey[100], fontSize: 12),
                children: [
                  const TextSpan(
                    text: 'Tip: ',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const TextSpan(
                    text: 'Tap your AirPods to jump back to your last cue',
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, size: 18, color: Colors.blueGrey[100]),
            tooltip: 'Hide tip',
            onPressed: () => setState(() => _showJumpBackHint = false),
          ),
        ],
      ),
    );
  }

  Widget _buildControls(
    RehearsalState state, {
    required bool isMyLine,
    required bool manualAdvance,
    required int currentIdx,
    required int totalLines,
    required int jumpBackLines,
    required bool hasOwnLines,
  }) {
    if (currentIdx >= totalLines) return const SizedBox.shrink();
    final paused = state == RehearsalState.paused;
    final canAskForLine =
        isMyLine && (state == RehearsalState.listeningForMe || manualAdvance);

    // Restart is kept apart from the main button: it clears the most.
    return RehearsalControlBar(
      buttons: [
        RehearsalControlButton(
          icon: Icons.restart_alt,
          label: 'Restart',
          onTap: () => _restartScene(undoable: true),
        ),
        RehearsalControlButton(
          icon: Icons.replay,
          label: 'Back $jumpBackLines',
          onTap: currentIdx > 0
              ? () => _jumpBack(jumpBackLines, totalLines)
              : null,
        ),
        _buildMainButton(state, isMyLine, manualAdvance, totalLines),
        if (hasOwnLines)
          RehearsalControlButton(
            icon: Icons.contact_support_outlined,
            label: 'Line?',
            onTap: canAskForLine ? _askForLine : null,
          ),
        RehearsalControlButton(
          icon: paused ? Icons.skip_next : Icons.pause,
          label: paused ? 'Next' : 'Pause',
          onTap: paused ? () => _skipLine(totalLines) : _togglePause,
        ),
      ],
    );
  }

  Widget _buildMainButton(
    RehearsalState state,
    bool isMyLine,
    bool manualAdvance,
    int totalLines,
  ) {
    void skip() => _skipLine(totalLines);
    final (icon, label, VoidCallback onTap) = switch (state) {
      RehearsalState.paused => (Icons.play_arrow, 'Resume', _togglePause),
      RehearsalState.ready when manualAdvance => (
        Icons.skip_next,
        'Next line',
        skip,
      ),
      RehearsalState.ready => (
        isMyLine ? Icons.mic : Icons.play_arrow,
        isMyLine ? 'Speak' : 'Play',
        _processCurrentLine,
      ),
      RehearsalState.prompting => (Icons.mic, 'My turn', _endPrompt),
      RehearsalState.listeningForMe => (Icons.skip_next, 'Skip', skip),
      RehearsalState.playingOther ||
      RehearsalState.sceneComplete => (Icons.skip_next, 'Next', skip),
    };
    return RehearsalControlButton(
      icon: icon,
      label: label,
      onTap: onTap,
      primary: true,
    );
  }

  /// Move on from the current line by hand, whoever's it is.
  void _skipLine(int totalLines) {
    if (_myCurrentLine != null) {
      final threshold = ref.read(matchThresholdProvider) / 100.0;
      // Tapped after saying it, before the app had moved on: keep the take.
      if (_wordsAreChecked && _matchScore.value >= threshold) {
        _closeCapture(matched: true);
      }
      _recordCurrentLineAttempt();
    }
    // Mark state as ready BEFORE stopping TTS so the completion handler
    // sees we're no longer in playingOther and won't double-advance.
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _advanceLine(totalLines);
  }

  /// Heard enough of the prompt.
  void _endPrompt() {
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _stopAudio('endPrompt');
    _listenAgain();
  }

  // ── Cue-to-Cue Filtering ─────────────────────────────

  // Memo for _getRehearsalLines: it's called from build() (and per line
  // advance), and the underlying script/scene/character/mode change rarely —
  // recomputing the filtered list per rebuild is pure waste.
  List<ScriptLine>? _rehearsalLinesCache;
  Object? _rehearsalLinesKey;

  /// Returns the dialogue lines to rehearse, filtered for cue-to-cue mode
  /// if enabled. In cue-to-cue mode, only the actor's lines plus one cue
  /// line before each are included.
  List<ScriptLine> _getRehearsalLines(
    ParsedScript script,
    ScriptScene scene,
    String? myCharacter,
  ) {
    final mode = ref.read(rehearsalModeProvider);
    final key = (identityHashCode(script), scene.id, myCharacter, mode);
    if (_rehearsalLinesCache != null && _rehearsalLinesKey == key) {
      return _rehearsalLinesCache!;
    }

    final sceneLines = script.linesInScene(scene);
    final allDialogue = sceneLines
        .where((l) => l.lineType == LineType.dialogue)
        .toList();

    List<ScriptLine> result;
    if (mode != RehearsalMode.cuePractice || myCharacter == null) {
      result = allDialogue;
    } else {
      // Build a filtered list: for each of the actor's lines, include
      // the immediately preceding line (the cue) plus the actor's line.
      final filtered = <ScriptLine>[];
      final included = <String>{};
      for (var i = 0; i < allDialogue.length; i++) {
        if (allDialogue[i].isForCharacter(myCharacter)) {
          // Add cue line (the one before) if not already added
          if (i > 0 && included.add(allDialogue[i - 1].id)) {
            filtered.add(allDialogue[i - 1]);
          }
          if (included.add(allDialogue[i].id)) {
            filtered.add(allDialogue[i]);
          }
        }
      }
      result = filtered;
    }

    _rehearsalLinesCache = result;
    _rehearsalLinesKey = key;
    return result;
  }

  // ── Engine Logic ──────────────────────────────────────

  /// Process the current line: play audio/TTS for others, or start listening for me.
  ///
  /// [sameLine] carries on with the line the actor is already on (after a
  /// pause or a prompt), so its attempts and any help they had still count.
  void _processCurrentLine({bool sameLine = false}) {
    // Not lost: opening the screen ends by playing the line it is on.
    if (!_readyToPlay || !_isOnTop) return;
    // A delayed autoplay request must not restart an already active attempt.
    if (!mounted || ref.read(rehearsalStateProvider) != RehearsalState.ready) {
      return;
    }
    if (_processingLine) {
      // A LEGITIMATE advance can land inside the debounce window — an
      // all-stage-direction line's completion arrives while the previous
      // processCurrentLine is still within its 50 ms guard. Dropping the
      // call silently hung the rehearsal (field: stuck dead after
      // "(To audience: ...)" until the actor gave up). Defer instead of
      // dropping; duplicates coalesce into one deferred run.
      final generation = _lineGeneration;
      _deferredProcess ??= Timer(const Duration(milliseconds: 60), () {
        _deferredProcess = null;
        if (_isCurrentLineSession(generation)) {
          _processCurrentLine(sameLine: sameLine);
        }
      });
      return;
    }
    _processingLine = true;
    Future.delayed(const Duration(milliseconds: 50), () {
      _processingLine = false;
    });

    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final currentIdx = ref.read(currentLineIndexProvider);

    if (script == null || scene == null) {
      _dlog.log(
        LogCategory.rehearsal,
        'processCurrentLine: script=${script != null} scene=${scene != null}',
      );
      return;
    }

    final sceneLines = script.linesInScene(scene);
    _dlog.log(
      LogCategory.rehearsal,
      'processCurrentLine: start=${scene.startLineIndex} '
      'end=${scene.endLineIndex} totalLines=${script.lines.length} '
      'sceneLines=${sceneLines.length}',
    );

    final dialogueLines = _getRehearsalLines(script, scene, myCharacter);

    _dlog.log(
      LogCategory.rehearsal,
      'processCurrentLine: dialogueLines=${dialogueLines.length} '
      'currentIdx=$currentIdx',
    );

    if (currentIdx >= dialogueLines.length) {
      _completeScene(dialogueLines);
      return;
    }

    // Claim this attempt, invalidating other delayed starts for the same line.
    _invalidateLineSession();
    _abandonCapture();
    _releaseSkippedPrefetches(dialogueLines, currentIdx);

    final line = dialogueLines[currentIdx];
    final mode = ref.read(rehearsalModeProvider);
    // In readthrough mode, no line is "mine" — all lines are played via TTS.
    final isMyLine =
        mode != RehearsalMode.readthrough &&
        myCharacter != null &&
        line.isForCharacter(myCharacter);

    // Update lock screen / AirPods now-playing info
    final production = ref.read(currentProductionProvider);
    _mediaControl.updateNowPlaying(
      title: production?.title ?? scene.sceneName,
      character:
          '${line.character}: ${line.text.length > 60 ? '${line.text.substring(0, 57)}...' : line.text}',
    );

    // Always scroll to the current line so the actor can see it
    _scrollToCurrentLine();

    // Reset attempt tracking for new line
    if (!sameLine) {
      _currentAttemptCount = 0;
      _currentBestScore = 0.0;
      _resetLineHelp();
    }

    if (isMyLine) {
      _dlog.log(
        LogCategory.rehearsal,
        'Actor line started textLength=${line.text.length}',
      );
      // While the actor reads their line, synthesize the next other-character
      // line's Kokoro audio in the background so playback starts instantly.
      _prefetchLineAudio(
        _nextOtherLine(dialogueLines, currentIdx, myCharacter, mode),
      );
      _startListeningForMyLine(line);
    } else {
      _playOtherLine(line);
    }
  }

  /// Everything that must happen exactly once when the scene finishes,
  /// whichever path got us here (auto-advance, actor's last line, playback
  /// completion): stop keeping the screen awake, record the session in
  /// history, drop the resume checkpoint, and offer to save recordings.
  void _completeScene(List<ScriptLine> dialogueLines) {
    // Clear any lingering toast so it can't sit on top of the summary.
    _invalidateLineSession();
    _toastTimer?.cancel();
    if (mounted) ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ref.read(rehearsalStateProvider.notifier).state =
        RehearsalState.sceneComplete;
    WakelockPlus.disable(); // Allow screen to sleep at scene end
    _sessionEndedAt = DateTime.now();
    if (dialogueLines.isNotEmpty) _saveSession(dialogueLines);
    _progressSaveTimer?.cancel(); // don't let a late debounce re-checkpoint
    _clearProgressCheckpoint(); // finished the scene — nothing to resume
    unawaited(_offerToSaveAtEnd());
  }

  void _resetLineHelp() {
    _linePrompted = false;
    _lineHelp.value = _LineHelp.none;
  }

  bool get _sceneIsComplete =>
      ref.read(rehearsalStateProvider) == RehearsalState.sceneComplete;

  /// The line the actor is on, if it is theirs to say.
  ScriptLine? get _myCurrentLine {
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final character = ref.read(rehearsalCharacterProvider);
    if (script == null || scene == null || character == null) return null;
    if (ref.read(rehearsalModeProvider) == RehearsalMode.readthrough) {
      return null;
    }
    final lines = _getRehearsalLines(script, scene, character);
    final index = ref.read(currentLineIndexProvider);
    if (index >= lines.length) return null;
    return lines[index].isForCharacter(character) ? lines[index] : null;
  }

  /// Return the next dialogue line after [currentIdx] that is NOT the actor's
  /// line (the next line we'll play via TTS), or null if there is none.
  ScriptLine? _nextOtherLine(
    List<ScriptLine> dialogueLines,
    int currentIdx,
    String? myCharacter,
    RehearsalMode mode,
  ) {
    for (var i = currentIdx + 1; i < dialogueLines.length; i++) {
      final l = dialogueLines[i];
      final isMine =
          mode != RehearsalMode.readthrough &&
          myCharacter != null &&
          l.isForCharacter(myCharacter);
      if (!isMine) return l;
    }
    return null;
  }

  /// Best-effort prefetch: synthesize [line]'s Kokoro audio in the background
  /// so the eventual [_playOtherLine] call can start playback instantly.
  /// No-op unless the line will actually be voiced by Kokoro TTS (no primary
  /// or understudy recording) and hasn't already been prefetched.
  Future<void> _prefetchLineAudio(ScriptLine? line) async {
    if (!mounted || line == null) return;

    // Skip if this is the actor's line — those aren't played via TTS.
    final mode = ref.read(rehearsalModeProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final isMine =
        mode != RehearsalMode.readthrough &&
        myCharacter != null &&
        line.isForCharacter(myCharacter);
    if (isMine) return;

    // If a real recording exists (primary, or understudy fallback), it's played
    // directly rather than via TTS — so warm the loudness cache instead so
    // volume normalization adds no latency when the line plays.
    final rec =
        ref.read(recordingsProvider)[line.id] ??
        (ref.read(understudyFallbackProvider)
            ? ref.read(understudyRecordingsProvider)[line.id]
            : null);
    if (rec != null) {
      AudioLevelService.instance.prefetch(rec.localPath);
      return;
    }

    // Already prefetched or in flight — never start a duplicate synthesis.
    if (_ttsPrefetch.containsKey(line.id)) return;

    // Same voice resolution as _playOtherLine.
    final voiceCharacter = line.multiCharacters.isNotEmpty
        ? line.multiCharacters.first
        : line.character;
    // Synthesize at the SAME speed _playOtherLine will use — Kokoro bakes speed
    // into the audio, so a mismatch would play the prefetched line at the wrong
    // speed (e.g. the first time a character speaks at a non-default speed).
    final fastMode = ref.read(fastModeEnabledProvider);
    final speed = fastMode
        ? ref.read(fastModeSpeedProvider)
        : ref.read(playbackSpeedProvider);
    _tts.setPlaybackSpeed(voiceCharacter, speed);
    // Per-chunk futures, in the map BEFORE any synthesis completes, so
    // playback consumes in-flight work chunk by chunk. speak() handles a
    // chunk future resolving null (failed/cancelled prefetch) by
    // re-synthesizing that chunk on demand.
    final chunkFutures = _tts.prepareKokoro(
      line.text,
      character: voiceCharacter,
    );
    if (chunkFutures != null) _ttsPrefetch[line.id] = chunkFutures;
  }

  /// Play another character's line.
  ///
  /// Audio priority chain:
  ///   1. Real recording by primary actor
  ///   2. Real recording by understudy (if understudy fallback enabled)
  ///   3. Voice-cloned audio (if voice cloning enabled)
  ///   4. Kokoro TTS (default fallback — never uses system TTS)
  bool _orphanWarningChecked = false;

  /// Surface — never silently swallow — the case where shared recordings exist
  /// but none of their line IDs are in the current script (e.g. the script was
  /// re-imported or pushed with regenerated IDs, orphaning every recording).
  /// Without this, rehearsal just plays TTS and the actor never learns their
  /// castmates' recordings are present-but-mismatched.
  void _maybeWarnOrphanedRecordings() {
    if (_orphanWarningChecked) return;
    final script = ref.read(currentScriptProvider);
    if (script == null) return;
    final recIds = <String>{
      ...ref.read(recordingsProvider).keys,
      ...ref.read(understudyRecordingsProvider).keys,
    };
    if (recIds.isEmpty)
      return; // nothing synced yet — re-check on the next line
    _orphanWarningChecked = true;

    final scriptIds = script.lines.map((l) => l.id).toSet();
    final orphaned = recIds.where((id) => !scriptIds.contains(id)).length;
    if (orphaned == 0) return;

    _dlog.logError(
      LogCategory.rehearsal,
      'Orphaned recordings: $orphaned/${recIds.length} shared recordings have '
      'line IDs not in this script — they will NOT play (script version mismatch)',
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          margin: _toastMargin,
          duration: const Duration(seconds: 6),
          content: Text(
            "$orphaned shared recording(s) don't match this script version — "
            "you'll hear computer voices for them. Re-sync the script so the "
            "whole cast shares the same lines.",
          ),
        ),
      );
    }
  }

  /// Drop the live transcript and the match bar between lines. No setState:
  /// the notifiers repaint their own two widgets, and every caller has
  /// already moved a provider that rebuilds the rest of the screen.
  void _clearMatchFeedback() {
    _showMatchFeedback.value = false;
    _recognizedText.value = '';
  }

  /// Session-start pre-roll: queue synthesis for the first few TTS lines and
  /// WAIT (with visible progress) until they're ready before playback starts.
  /// Fresh material synthesizes at ~realtime on Android, so starting blind
  /// meant several seconds of unexplained dead air on the first line and no
  /// pipeline lead. Cache hits resolve instantly, so a re-run skips the wait
  /// (the banner only appears if readiness takes >300 ms).
  Future<void> _preRollVoices(ScriptLine firstLine) async {
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final mode = ref.read(rehearsalModeProvider);
    if (script == null || scene == null) return;
    final dialogueLines = _getRehearsalLines(script, scene, myCharacter);

    // QUEUE the first line plus the next two TTS lines (primes the engine),
    // but only WAIT for the first line plus the opening chunk of the second:
    // that guarantees a gapless first transition without holding the start
    // hostage to three full lines of ~realtime synthesis (field: "1 of 5"
    // took noticeably longer than just starting used to).
    _prefetchLineAudio(firstLine);
    var idx = dialogueLines.indexOf(firstLine);
    ScriptLine? secondLine;
    for (var n = 0; n < 2 && idx >= 0; n++) {
      final next = _nextOtherLine(dialogueLines, idx, myCharacter, mode);
      if (next == null) break;
      _prefetchLineAudio(next);
      secondLine ??= next;
      idx = dialogueLines.indexOf(next);
    }

    final futures = <Future<String?>>[
      ...?_ttsPrefetch[firstLine.id],
      if (secondLine != null &&
          (_ttsPrefetch[secondLine.id]?.isNotEmpty ?? false))
        _ttsPrefetch[secondLine.id]!.first,
    ];
    if (futures.isEmpty) return;

    final total = futures.length;
    var done = 0;
    var finished = false;
    // Only surface the banner if readiness actually takes a moment.
    final showTimer = Timer(const Duration(milliseconds: 300), () {
      if (!finished && mounted) _preparingVoices.value = (done, total);
    });
    for (final f in futures) {
      f.whenComplete(() {
        done++;
        if (!finished && mounted && _preparingVoices.value != null) {
          _preparingVoices.value = (done, total);
        }
      }).ignore();
    }
    try {
      await Future.wait(
        futures.map(
          (future) => future.catchError((error, stack) {
            _dlog.logError(
              LogCategory.tts,
              'Voice pre-roll item failed',
              error,
              stack,
            );
            return null;
          }),
        ),
      ).timeout(const Duration(seconds: 30));
    } on TimeoutException catch (error, stack) {
      _dlog.logError(LogCategory.tts, 'Voice pre-roll timed out', error, stack);
    }
    finished = true;
    showTimer.cancel();
    if (mounted) _preparingVoices.value = null;
  }

  /// Plays [recording] and returns once it has finished or been stopped.
  /// Does nothing if the line changed while it was being loaded.
  Future<void> _playRecording(
    Recording recording,
    double speed,
    int generation,
  ) async {
    // The actor's own line was just captured under the .record category;
    // force a playback session or the castmate's recording plays silently.
    await PlaybackSession.ensurePlayback();
    if (!_isCurrentLineSession(generation)) return;
    await _player.setFilePath(recording.localPath);
    if (!_isCurrentLineSession(generation)) return;
    await _player.setSpeed(speed);
    // Normalize loudness so castmates' recordings don't jump in volume.
    final volume = await AudioLevelService.instance.volumeFor(
      recording.localPath,
    );
    if (!_isCurrentLineSession(generation)) return;
    await _player.setVolume(volume);
    if (!_isCurrentLineSession(generation)) return;
    // play() returns when the recording ends, so this is the moment to get
    // the voices for the following lines ready, as speak() does.
    _prefetchUpcomingOtherLines();
    _recordingPlays = true;
    await _player.play();
  }

  Future<void> _playOtherLine(ScriptLine line) async {
    final generation = _lineGeneration;
    ref.read(rehearsalStateProvider.notifier).state =
        RehearsalState.playingOther;
    _clearMatchFeedback();

    // Every await below can outlive this line: the actor may skip, jump or
    // pause meanwhile, and the next line may be another one to play. The
    // state alone cannot tell the two apart.
    if (!_didPreRoll) {
      _didPreRoll = true;
      await _preRollVoices(line);
      if (!_isCurrentLineSession(generation)) return;
    }
    _linesHeard.add(line.id);

    _maybeWarnOrphanedRecordings();

    _dlog.log(
      LogCategory.rehearsal,
      'Other line playback started textLength=${line.text.length}',
    );

    final fastMode = ref.read(fastModeEnabledProvider);
    final speed = fastMode
        ? ref.read(fastModeSpeedProvider)
        : ref.read(playbackSpeedProvider);

    // 1. Check for a primary actor recording first
    final recordings = ref.read(recordingsProvider);
    final recording = recordings[line.id];

    if (recording != null) {
      try {
        await _playRecording(recording, speed, generation);
        return;
      } catch (e) {
        // Stopping the player for the next line also lands here.
        if (!_isCurrentLineSession(generation)) return;
        // Fall through to understudy — but leave a trace: a corrupt file or
        // session error here is why an actor hears TTS instead of their
        // castmate, and it was undiagnosable without a log.
        _dlog.logError(
          LogCategory.rehearsal,
          'Recording playback failed for ${line.id}, falling back',
          e,
        );
      }
    }

    // 2. Understudy fallback — use understudy recording if primary is missing
    final understudyFallback = ref.read(understudyFallbackProvider);
    if (understudyFallback) {
      final understudyRecordings = ref.read(understudyRecordingsProvider);
      final understudyRecording = understudyRecordings[line.id];
      if (understudyRecording != null) {
        try {
          await _playRecording(understudyRecording, speed, generation);
          return;
        } catch (e) {
          if (!_isCurrentLineSession(generation)) return;
          // Fall through to TTS (logged for the same reason as above).
          _dlog.logError(
            LogCategory.rehearsal,
            'Understudy playback failed for ${line.id}, falling back',
            e,
          );
        }
      }
    }

    // 3. Kokoro TTS fallback (never uses system TTS)
    // For multi-character lines, use the first individual character's voice
    final voiceCharacter = line.multiCharacters.isNotEmpty
        ? line.multiCharacters.first
        : line.character;
    _tts.setPlaybackSpeed(voiceCharacter, speed);
    _dlog.log(
      LogCategory.tts,
      'Fast mode: ${ref.read(fastModeEnabledProvider)}, speed=$speed',
    );
    // Prefetched (possibly still in flight) — hand the chunk futures to
    // speak(), which starts playback on the first resolved chunk and
    // re-synthesizes any chunk whose prefetch failed or was cancelled.
    final prefetched = _ttsPrefetch.remove(line.id);
    if (prefetched != null) {
      _dlog.log(LogCategory.tts, 'Kokoro: playing prefetched audio');
      await _tts.speak(
        line.text,
        character: voiceCharacter,
        precomputedChunks: prefetched,
      );
    } else {
      await _tts.speak(line.text, character: voiceCharacter);
    }
    if (!_isCurrentLineSession(generation)) return;
    // Safety net only — the real prefetch trigger is onPlaybackStarted
    // (speak() returns after playback COMPLETES, far too late to overlap).
    _prefetchUpcomingOtherLines();
    // Completion handled by TTS completion handler
  }

  /// Queue synthesis for the next TWO other-character lines. Called from
  /// [TtsService.onPlaybackStarted] — the moment a line's audio starts — so
  /// their synthesis genuinely overlaps this line's playback. That anchor is
  /// what makes playthrough flow on Android, where synthesis is ~real-time
  /// (RTF 0.9): hooked "after speak returned" it fired at playback END and
  /// back-to-back TTS lines each sat silent for 6-10 s despite "prefetching".
  /// Two deep because one-deep only breaks even at real-time synthesis; the
  /// future-map dedupe makes repeat calls free.
  void _prefetchUpcomingOtherLines() {
    if (!mounted) return;
    final state = ref.read(rehearsalStateProvider);
    if (state != RehearsalState.playingOther &&
        state != RehearsalState.listeningForMe) {
      return;
    }
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final mode = ref.read(rehearsalModeProvider);
    if (script == null || scene == null) return;
    final dialogueLines = _getRehearsalLines(script, scene, myCharacter);
    final currentIdx = ref.read(currentLineIndexProvider);
    _upcomingOtherLines(
      dialogueLines,
      currentIdx,
      myCharacter,
      mode,
    ).forEach(_prefetchLineAudio);
  }

  /// The lines worth having ready while [currentIdx] plays.
  List<ScriptLine> _upcomingOtherLines(
    List<ScriptLine> dialogueLines,
    int currentIdx,
    String? myCharacter,
    RehearsalMode mode,
  ) {
    // Read-through is wall-to-wall TTS and on-device synthesis runs near
    // realtime (RTF ~0.9 on Android), so the pipe needs more lookahead to
    // build a lead during long lines; with user lines interleaved a deep
    // queue would mostly get cancelled, so keep it shallow there.
    final depth = mode == RehearsalMode.readthrough ? 4 : 2;
    final upcoming = <ScriptLine>[];
    var idx = currentIdx;
    while (upcoming.length < depth) {
      final next = _nextOtherLine(dialogueLines, idx, myCharacter, mode);
      if (next == null) break;
      upcoming.add(next);
      idx = dialogueLines.indexOf(next, idx + 1);
    }
    return upcoming;
  }

  /// Let go of audio prepared for lines a jump left behind. Each holds a file
  /// (and on iPhone its samples) that nothing would play or free.
  void _releaseSkippedPrefetches(
    List<ScriptLine> dialogueLines,
    int currentIdx,
  ) {
    if (_ttsPrefetch.isEmpty) return;
    final wanted = {
      dialogueLines[currentIdx].id,
      for (final line in _upcomingOtherLines(
        dialogueLines,
        currentIdx,
        ref.read(rehearsalCharacterProvider),
        ref.read(rehearsalModeProvider),
      ))
        line.id,
    };
    _ttsPrefetch.removeWhere((lineId, chunks) {
      if (wanted.contains(lineId)) return false;
      unawaited(_tts.releasePreparedKokoro(chunks));
      return true;
    });
  }

  /// Called when another character's line finishes playing.
  void _onOtherLineFinished() {
    if (!mounted) return;
    final rehearsalState = ref.read(rehearsalStateProvider);
    if (rehearsalState == RehearsalState.prompting) {
      _listenAgain();
      return;
    }
    // Only advance if we were actually playing another character's line.
    // This prevents double-advance when _tts.stop() is called explicitly
    // (e.g., during skip/advance) from triggering this handler.
    if (rehearsalState != RehearsalState.playingOther) {
      _dlog.log(
        LogCategory.rehearsal,
        'onOtherLineFinished ignored (state=${rehearsalState.name})',
      );
      return;
    }
    _invalidateLineSession();
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _dlog.log(LogCategory.rehearsal, 'Other line finished, advancing');

    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    if (script == null || scene == null) return;

    final dialogueLines = _getRehearsalLines(script, scene, myCharacter);
    final currentIdx = ref.read(currentLineIndexProvider);

    if (currentIdx + 1 >= dialogueLines.length) {
      ref.read(currentLineIndexProvider.notifier).state = currentIdx + 1;
      _completeScene(dialogueLines);
      _scrollToCurrentLine();
      return;
    }

    // Advance and process next
    _resetLineHelp();
    ref.read(currentLineIndexProvider.notifier).state = currentIdx + 1;
    _scrollToCurrentLine();

    // Check if next line is the actor's — if so, start listening immediately
    // so there's no awkward pause. Only add pacing delay between other lines.
    final nextLine = dialogueLines[currentIdx + 1];
    final mode = ref.read(rehearsalModeProvider);
    final isNextMine =
        mode != RehearsalMode.readthrough &&
        myCharacter != null &&
        nextLine.isForCharacter(myCharacter);

    if (isNextMine) {
      // Actor's turn — start listening right away
      if (mounted) _processCurrentLine();
    } else {
      // Another character's line — pacing delay for natural feel
      final fastMode = ref.read(fastModeEnabledProvider);
      final delayMs = fastMode
          ? ref.read(fastModeLineDelayProvider)
          : ref.read(lineDelayProvider);
      final generation = _lineGeneration;
      Future.delayed(Duration(milliseconds: delayMs), () {
        if (_isCurrentLineSession(generation)) _processCurrentLine();
      });
    }
  }

  /// Forget everything the previous attempt heard. Runs before the first
  /// await of a new one: a score or "ending heard" left over from the line
  /// before would otherwise count for this one until recognition starts.
  void _beginAttempt() {
    _currentAttemptCount++;
    _matchConfirmed = false;
    _lineEndingHeard = false;
    _loggedFirstResultForLine = false;
    _lastRecognizedRaw = '';
    _quietStreak = 0;
    _heardVoice = false;
    _quietPromptShown = false;
    _liveMatchingActive = false;
    _listeningStartedAt = DateTime.now();
    _matchScore.value = 0.0;
    _micLevel.value = 0.0;
    _clearMatchFeedback();
  }

  /// Android can't run SpeechRecognizer and the audio recorder on the mic at
  /// the same time, so there the app records and does its own matching.
  bool get _usesRecordOnlyCapture =>
      RehearsalScreen.debugRecordOnlyCapture ?? Platform.isAndroid;

  /// Whether anything is comparing what the actor says with the script.
  bool get _wordsAreChecked => !_usesRecordOnlyCapture || _liveMatchingActive;

  /// Nothing can listen to this line. Leave the actor in charge: they say it
  /// and tap Next line.
  void _waitForManualAdvance(RehearsalNotice notice) {
    _manualAdvance.value = true;
    _notice.value = notice;
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
  }

  RehearsalNotice get _cannotHearNotice => RehearsalNotice(
    "Can't hear you. Say your line, then tap Next line.",
    actionLabel: 'Fix in Settings',
    onAction: _openSystemSettings,
  );

  /// Start STT listening for the actor's line.
  Future<void> _startListeningForMyLine(ScriptLine line) async {
    final generation = _lineGeneration;
    _beginAttempt();
    ref.read(rehearsalStateProvider.notifier).state =
        RehearsalState.listeningForMe;

    // Release TTS audio session so STT can acquire the microphone.
    // Without this, the audioPlayer holds the session in playback mode
    // and STT silently fails to start recording.
    await _tts.releaseAudioSession();
    if (!_isCurrentLineSession(generation)) return;

    // Haptic feedback: it's your turn
    HapticFeedback.mediumImpact();

    // Rehearsal always captures the actor's lines (to share with castmates),
    // so on Android we record the line and match it ourselves.
    if (_usesRecordOnlyCapture) {
      await _startRecordOnlyCapture(line, generation);
      return;
    }

    // If STT isn't ready yet (deferred init still running), wait for it —
    // but not when init already FAILED: polling a dead recognizer just
    // freezes every actor line for 5 seconds.
    if (!_stt.isAvailable && !_sttInitFailed) {
      _dlog.log(LogCategory.rehearsal, 'Waiting for STT init...');
      // Poll briefly — STT init typically takes 1-3 seconds
      for (
        var i = 0;
        i < 50 &&
            !_stt.isAvailable &&
            !_sttInitFailed &&
            _isCurrentLineSession(generation);
        i++
      ) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_isCurrentLineSession(generation)) return;
    }

    final available = _stt.isAvailable;
    if (!available) {
      _dlog.log(LogCategory.rehearsal, 'STT not available, manual advance');
      _waitForManualAdvance(_cannotHearNotice);
      return;
    }

    final threshold = ref.read(matchThresholdProvider) / 100.0;

    _listeningStartedAt = DateTime.now();

    // Build vocabulary hints: the expected line as a phrase + its individual
    // words. Keep hints focused — flooding with script-wide vocabulary
    // (character names, etc.) dilutes the signal and confuses the recognizer.
    final cleanLine = line.text.replaceAll(RegExp("[^\\w\\s']"), '');
    final wordHints = cleanLine
        .split(RegExp(r'\s+'))
        .where((w) => w.length > 1)
        .toSet()
        .toList();
    // Full expected phrase + its individual words only
    final vocabHints = <String>[cleanLine, ...wordHints];

    // Start silence timer — if no new results for a while, auto-advance.
    // Also stamp the listening ceiling for this line (see _listenStartedAt).
    _listenStartedAt = DateTime.now();
    _listenMaxWait = _maxListenFor(line);
    _resetSilenceTimer(line, generation);

    // Live mic level for the listening indicator (smoothed in SttService).
    // ValueNotifier, not setState: only the mic chip repaints per event.
    // While the actor is audibly speaking, push the hard silence timer back —
    // it is otherwise only reset by NEW recognition results, and a recognizer
    // producing sparse partials (field case: one partial then nothing) let it
    // fire mid-read and cut the actor off at 22-57% scores.
    _stt.onLevel = (level) {
      if (!_isCurrentLineSession(generation)) return;
      if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
        return;
      }
      _micLevel.value = level;
      if (_stt.hearsVoice) {
        _heardVoice = true;
        _resetSilenceTimer(line, generation);
      }
    };

    // Energy-based endpointing: once the match threshold is crossed,
    // advance as soon as the actor's audio goes quiet for the tunable
    // pause window instead of waiting the full 1.2s no-new-results debounce.
    // The debounce timer below stays as a fallback (e.g. if level events stop).
    _stt.onSilence = (silence) {
      if (!_isCurrentLineSession(generation)) return;
      if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
        return;
      }
      if (_matchScore.value >= threshold &&
          silence >= _requiredAdvanceSilence(line)) {
        _confirmLineMatch(line);
      }
    };

    await _stt.listen(
      continuous: true,
      onResult: (recognized) =>
          _handleRecognizedForLine(line, recognized, generation),
      onDone: () {
        if (!_isCurrentLineSession(generation)) return;
        if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
          return;
        }
        if (_matchScore.value >= threshold) {
          _confirmLineMatch(line);
          return;
        }
        // Listening ended without a match. A failed start or restart must not
        // leave a recording running, or let the pending listen() continuation
        // start one after recognition ended.
        _onStoppedListening();
      },
      vocabularyHints: vocabHints,
    );
    if (!_isCurrentLineSession(generation)) return;

    // Start audio capture AFTER listen() — the audio engine must be running
    await _startCaptureForLine(line, generation);
  }

  void _onStoppedListening() {
    _invalidateLineSession();
    _closeCapture(matched: false);
    unawaited(_stt.stop(discard: true));
    _waitForManualAdvance(
      RehearsalNotice(
        'Stopped listening. Say your line, then tap Next line.',
        actionLabel: 'Listen again',
        onAction: _listenAgain,
      ),
    );
  }

  /// Shared per-result matching pipeline: vocabulary correction → score →
  /// UI notifiers → threshold/confirm-timer advance. Fed by the platform
  /// recognizer on iOS/macOS ([SttService.listen]) and by the on-device
  /// streaming recognizer on Android ([LiveAsrService.onPartial]) — both
  /// deliver cumulative transcripts of the current utterance.
  void _handleRecognizedForLine(
    ScriptLine line,
    String recognized,
    int generation,
  ) {
    if (!_isCurrentLineSession(generation)) return;
    if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
      return;
    }
    final threshold = ref.read(matchThresholdProvider) / 100.0;
    final production = ref.read(currentProductionProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);

    // Reset silence timer on each new result
    _resetSilenceTimer(line, generation);
    _lastRecognizedRaw = recognized;

    // Apply vocabulary correction before scoring
    final corrected = production != null
        ? _sttVocab.correct(
            recognized: recognized,
            expectedText: line.text,
            productionId: production.id,
            actorId: myCharacter,
          )
        : recognized;

    final score = SttService.matchScore(line.text, corrected);
    // Without this the debug log shows only "line started / line stopped",
    // so a run where recognition silently produced nothing is
    // indistinguishable from one where it produced the wrong words. Log
    // the first result per line (proves the recognizer is alive) and then
    // only meaningful score changes, to stay readable.
    if (!_loggedFirstResultForLine) {
      _loggedFirstResultForLine = true;
      _dlog.log(
        LogCategory.stt,
        'first result: heardLength=${corrected.length} '
        'score=${(score * 100).toStringAsFixed(0)}% '
        'threshold=${(threshold * 100).toStringAsFixed(0)}%',
      );
    }
    // Notifiers, not setState: partial results arrive several times a
    // second and setState here rebuilt the whole screen — including the
    // ~145 offscreen list items cacheExtent: 10000 keeps alive — for what
    // is really a two-widget update.
    _recognizedText.value = corrected;
    _matchScore.value = score;
    _showMatchFeedback.value = corrected.isNotEmpty;

    if (score > _currentBestScore) _currentBestScore = score;

    // Auto-advance once the match exceeds threshold, after the actor stops.
    // A confirmation timer fires only if no new STT results arrive for a
    // window after the score crosses the threshold. When coverage is
    // near-complete the actor has clearly finished the whole line, so use a
    // short window for a fast response; a partial-but-over-threshold score
    // (still mid long line) keeps the longer 1.2s window so we don't cut a
    // multi-sentence line short. (Energy endpointing also advances on
    // mic-silence.)
    // Latch on every partial: the ending is only briefly the transcript's
    // tail before trailing noise words displace it.
    if (!_lineEndingHeard && SttService.heardLineEnding(line.text, corrected)) {
      _lineEndingHeard = true;
    }

    if (score >= threshold) {
      _matchConfirmTimer?.cancel();
      final confirmMs = score >= _fullLineMatchThreshold
          ? _fastConfirmMs
          : 1200;
      _quietStreak = 0; // fresh evidence of speech — restart the quiet count
      _matchConfirmTimer = Timer(Duration(milliseconds: confirmMs), () {
        _confirmIfActorQuiet(line, generation);
      });
      // Arm once per line; new partials must NOT reset it (that would be
      // the same starvation again). Fires only when completion is proven.
      _strongMatchDeadline ??= Timer(const Duration(milliseconds: 1500), () {
        _confirmDespiteNoise(line, generation);
      });
    } else {
      // Score dropped below threshold (e.g., new words recognized that
      // don't match) — cancel pending advance
      _matchConfirmTimer?.cancel();
      _strongMatchDeadline?.cancel();
      _strongMatchDeadline = null;
    }
  }

  /// The noise-proof confirm: fires on a deadline no amount of continued
  /// input can push back. Confirms only when the line is demonstrably
  /// complete — score over threshold, the ENDING heard (latched), and
  /// enough elapsed time to have physically read the words. Otherwise it
  /// re-polls; a paraphrased ending never satisfies it and falls back to
  /// the quiet/silence paths as before.
  void _confirmDespiteNoise(ScriptLine line, int generation) {
    _strongMatchDeadline = null;
    if (!_isCurrentLineSession(generation) || _matchConfirmed) return;
    if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
      return;
    }
    final threshold = ref.read(matchThresholdProvider) / 100.0;
    if (_matchScore.value < threshold) return; // below-threshold arm cancels

    final spokenText = TtsService.stripStageDirections(line.text);
    final wordCount = spokenText.isEmpty
        ? 0
        : spokenText.split(RegExp(r'\s+')).length;
    final plausible =
        DateTime.now().difference(_listeningStartedAt) >=
        Duration(milliseconds: 200 * wordCount);
    final tailHeard =
        _lineEndingHeard ||
        SttService.heardLineEnding(line.text, _recognizedText.value);

    if (tailHeard && plausible) {
      _dlog.log(
        LogCategory.stt,
        'confirming despite continued input (noisy room): '
        'score=${(_matchScore.value * 100).toStringAsFixed(0)}%',
      );
      _confirmLineMatch(line);
      return;
    }
    // Over threshold but not provably finished (mid-line crossing, or a
    // paraphrased ending) — keep watching until it is.
    _strongMatchDeadline = Timer(const Duration(milliseconds: 800), () {
      _confirmDespiteNoise(line, generation);
    });
  }

  /// How long the actor must be quiet before an over-threshold score may
  /// advance the line.
  ///
  /// The score alone cannot distinguish "finished (some words misheard)"
  /// from "70-80% of the way through and pausing for effect" — and with a
  /// healthy recognizer, scores routinely cross the threshold MID-line, so
  /// the bare tunable window (default 500 ms) turned every acting pause
  /// into an exit (field: advanced at 70% and 76% "every time"). The
  /// discriminator is whether the transcript shows the actor REACHED THE
  /// LINE'S ENDING:
  ///   - ending heard → the normal snappy window;
  ///   - ending not heard → they are mid-line until proven otherwise:
  ///     require a long deliberate pause (they may have paraphrased the
  ///     ending, so never wait forever).
  Duration _requiredAdvanceSilence(ScriptLine line) {
    final base = ref.read(rehearsalAdvanceSilenceMsProvider);
    final tailHeard =
        _lineEndingHeard ||
        SttService.heardLineEnding(line.text, _recognizedText.value);
    return Duration(milliseconds: tailHeard ? base : (base + 2000));
  }

  /// Confirm the match only once the actor has actually stopped talking.
  ///
  /// The confirm timer fires after N ms of no NEW recognition results — but
  /// "no new results" is not "done speaking": when the actor hits words the
  /// recognizer can't transcribe (OCR-garbled text, mumbled names) partials
  /// stop changing while speech continues, and the timer used to cut the
  /// actor off mid-line. Worse, the recognizer can predictively complete the
  /// whole line from its contextual hint — 100% score mid-read (field case:
  /// 1.3 s after the first partial, 3.8 s into a longer line) — and a single
  /// mic sample can land in a comma-breath.
  ///
  /// The tiebreaker is TIME PLAUSIBILITY: a real read of an N-word line
  /// cannot finish faster than a fast reader speaks (~200 ms/word). When the
  /// elapsed time makes the match physically possible, confirm on the first
  /// quiet sample — the snappy path, which is nearly every line. Only a
  /// too-fast "match" (necessarily hint completion) pays for sustained quiet
  /// (~450 ms), so a breath can't end a line the actor can't have finished.
  int _quietStreak = 0;

  void _confirmIfActorQuiet(ScriptLine line, int generation) {
    if (!_isCurrentLineSession(generation) || _matchConfirmed) return;
    if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
      return;
    }
    if (_stt.hearsVoice) {
      _quietStreak = 0;
      _matchConfirmTimer?.cancel();
      _matchConfirmTimer = Timer(const Duration(milliseconds: 300), () {
        _confirmIfActorQuiet(line, generation);
      });
      return;
    }

    // Stage directions aren't spoken (matchScore already excludes them), so
    // they mustn't inflate the reading-time floor either — "(crossing to the
    // window, softly)" would otherwise make a short line look under-read.
    final spokenText = TtsService.stripStageDirections(line.text);
    final wordCount = spokenText.isEmpty
        ? 0
        : spokenText.split(RegExp(r'\s+')).length;
    final minPlausible = Duration(milliseconds: 200 * wordCount);
    final plausible =
        DateTime.now().difference(_listeningStartedAt) >= minPlausible;
    final tailHeard =
        _lineEndingHeard ||
        SttService.heardLineEnding(line.text, _recognizedText.value);

    // Quiet needed before confirming, in ~150 ms samples:
    //   ending heard + plausible timing → first quiet sample (snappy);
    //   ending heard but impossibly fast → hint completion, ~450 ms;
    //   ending NOT heard → actor is likely mid-line, ~1.5 s.
    final needed = tailHeard ? (plausible ? 1 : 3) : 10;

    _quietStreak++;
    if (_quietStreak < needed) {
      _matchConfirmTimer?.cancel();
      _matchConfirmTimer = Timer(const Duration(milliseconds: 150), () {
        _confirmIfActorQuiet(line, generation);
      });
      return;
    }
    _confirmLineMatch(line);
  }

  /// Log how a line actually ended. "advanced with no recognition at all" is
  /// the signature of a dead recognizer (Apple returning error 216 / "No
  /// speech detected"), which reads to the actor as "it just sat there".
  void _logLineOutcome(String how) {
    _dlog.log(
      LogCategory.stt,
      'line ended ($how): '
      '${_loggedFirstResultForLine ? 'score=${(_matchScore.value * 100).toStringAsFixed(0)}%' : 'NO recognition results at all'}',
    );
  }

  /// The actor finished their line and the match held — stop listening,
  /// learn from the attempt, and advance. Called from both the energy
  /// endpointing (mic silence) and the no-new-results confirm timer;
  /// [_matchConfirmed] makes the two triggers race-safe.
  void _confirmLineMatch(ScriptLine line) {
    if (!mounted || _matchConfirmed) return;
    if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
      return;
    }
    _matchConfirmed = true;
    _logLineOutcome('matched');

    _matchConfirmTimer?.cancel();
    _strongMatchDeadline?.cancel();
    _strongMatchDeadline = null;
    _silenceTimer?.cancel();
    // Without live matching the line ends on silence alone, so the words
    // were never compared with the script.
    final checked = _wordsAreChecked;
    _closeCapture(matched: checked);
    unawaited(_stt.stop());
    HapticFeedback.lightImpact();

    // Learn from this successful attempt
    final production = ref.read(currentProductionProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    if (production != null &&
        myCharacter != null &&
        _lastRecognizedRaw.isNotEmpty) {
      _sttVocab.learnFromAttempt(
        productionId: production.id,
        actorId: myCharacter,
        recognized: _lastRecognizedRaw,
        expected: line.text,
      );
    }

    // Record the attempt
    _recordAttempt(line, skipped: false, scored: checked);

    // Advance
    final s = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    if (s == null || scene == null) return;
    final dialogueLines = _getRehearsalLines(s, scene, myCharacter);
    _advanceLine(dialogueLines.length);
  }

  /// Reset the silence timer. When no new STT results arrive for a while,
  /// do what the actor chose for "If I go quiet".
  void _resetSilenceTimer(ScriptLine line, int generation) {
    if (!_isCurrentLineSession(generation)) return;
    _silenceTimer?.cancel();
    final wait = _quietPromptShown ? _promptedSilenceTimeout : _silenceTimeout;
    _silenceTimer = Timer(wait, () {
      if (!_isCurrentLineSession(generation)) return;
      final state = ref.read(rehearsalStateProvider);
      if (state != RehearsalState.listeningForMe) return;

      // Never time out an actor who is audibly mid-line — if level events
      // stalled but the mic still hears speech, come back shortly instead.
      // But only up to the per-line ceiling: steady background noise sits
      // above the threshold too, and an unbounded re-arm loop left the
      // actor stranded with no fallback at all.
      final noisy = _stt.hearsVoice;
      final started = _listenStartedAt;
      final pastCeiling =
          started != null &&
          DateTime.now().difference(started) > _listenMaxWait;
      if (!pastCeiling && noisy) {
        _silenceTimer = Timer(const Duration(milliseconds: 500), () {
          if (_isCurrentLineSession(generation)) {
            _resetSilenceTimer(line, generation);
          }
        });
        return;
      }

      final threshold = ref.read(matchThresholdProvider) / 100.0;
      final matched = _wordsAreChecked && _matchScore.value >= threshold;
      if (!matched && !_lineEndingHeard) {
        // They have not said it yet. Forgetting a line is what rehearsal is
        // for, so by default help before moving on.
        switch (ref.read(quietBehaviorProvider)) {
          case QuietBehavior.waitForMe:
            return; // still listening; speech starts this timer again
          case QuietBehavior.promptMe when !_quietPromptShown && !noisy:
            _offerPrompt(line);
            _resetSilenceTimer(line, generation);
            return;
          case QuietBehavior.promptMe:
          case QuietBehavior.moveOn:
            break;
        }
      }

      if (pastCeiling && noisy) {
        // Make the rescue visible — a silent advance after a long noisy
        // wait reads as random. (never-silently-fail)
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              "Couldn't make out your line, so we moved on. If this keeps "
              'happening, try somewhere quieter.',
            ),
            behavior: SnackBarBehavior.floating,
            margin: _toastMargin,
            duration: Duration(seconds: 5),
          ),
        );
      }
      _logLineOutcome(pastCeiling ? 'noise-capped timeout' : 'silence timeout');
      _closeCapture(matched: matched);
      unawaited(_stt.stop());

      // Record the attempt with whatever score was achieved
      _recordAttempt(line, skipped: !matched, scored: _wordsAreChecked);

      // Advance to next line
      final script = ref.read(currentScriptProvider);
      final scene = ref.read(selectedSceneProvider);
      final mc = ref.read(rehearsalCharacterProvider);
      if (script == null || scene == null) return;
      final dialogueLines = _getRehearsalLines(script, scene, mc);
      _advanceLine(dialogueLines.length);
    });
  }

  // ── Help with a line ──────────────────────────────────

  /// The actor has gone quiet without saying the line.
  void _offerPrompt(ScriptLine line) {
    _quietPromptShown = true;
    if (ref.read(hideMyLinesProvider) && _lineHelp.value == _LineHelp.none) {
      _showOpening();
      return;
    }
    _notice.value = const RehearsalNotice(
      'Need a prompt? Tap Line? to hear your line.',
    );
  }

  void _showOpening() {
    _linePrompted = true;
    _quietPromptShown = true;
    _lineHelp.value = _LineHelp.opening;
    _notice.value = const RehearsalNotice(
      "That's how it starts. Tap Line? to hear all of it.",
    );
  }

  /// "Line?": first how it starts, then all of it, read aloud. When the line
  /// is on screen anyway there is nothing to reveal, so it is read at once.
  void _askForLine() {
    final line = _myCurrentLine;
    if (line == null) return;
    final state = ref.read(rehearsalStateProvider);
    final listening = state == RehearsalState.listeningForMe;
    if (!listening && !_manualAdvance.value) return;
    HapticFeedback.selectionClick();
    if (ref.read(hideMyLinesProvider) && _lineHelp.value == _LineHelp.none) {
      _showOpening();
      if (listening) _resetSilenceTimer(line, _lineGeneration);
      return;
    }
    unawaited(_readLineAloud(line));
  }

  Future<void> _readLineAloud(ScriptLine line) async {
    _invalidateLineSession();
    final generation = _lineGeneration;
    _linePrompted = true;
    _lineHelp.value = _LineHelp.whole;
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.prompting;
    _clearMatchFeedback();
    _abandonCapture();
    // The microphone has to be let go before the voice can be heard.
    await _stt.stop(discard: true);
    if (!_isCurrentLineSession(generation)) return;
    final voice = line.multiCharacters.isNotEmpty
        ? line.multiCharacters.first
        : line.character;
    _tts.setPlaybackSpeed(
      voice,
      ref.read(fastModeEnabledProvider)
          ? ref.read(fastModeSpeedProvider)
          : ref.read(playbackSpeedProvider),
    );
    await _tts.speak(line.text, character: voice);
    // The completion handler goes back to listening.
  }

  /// Have the actor say the line they are on (again).
  void _listenAgain() {
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _processCurrentLine(sameLine: true);
  }

  /// The first words of [line], as a prompter would give them.
  static String _openingWords(ScriptLine line) {
    final spoken = TtsService.stripStageDirections(line.text);
    final words = spoken.split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    return words.length <= 3 ? words.join(' ') : '${words.take(3).join(' ')}…';
  }

  void _advanceLine(int totalLines) {
    if (_sceneIsComplete) return; // e.g. a headset button on the summary
    _invalidateLineSession();
    _stopAudio('advanceLine');
    _resetLineHelp();

    final current = ref.read(currentLineIndexProvider);
    if (current + 1 >= totalLines) {
      ref.read(currentLineIndexProvider.notifier).state = current + 1;
      // The scene's last line being the actor's lands here — it must record
      // the session in history exactly like the other completion paths.
      final script = ref.read(currentScriptProvider);
      final scene = ref.read(selectedSceneProvider);
      final myCharacter = ref.read(rehearsalCharacterProvider);
      _completeScene(
        script != null && scene != null
            ? _getRehearsalLines(script, scene, myCharacter)
            : const [],
      );
      _scrollToCurrentLine();
      return;
    }

    ref.read(currentLineIndexProvider.notifier).state = current + 1;
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _scrollToCurrentLine();

    _clearMatchFeedback();

    // Auto-play next line after minimal delay
    if (_autoPlay) {
      final generation = _lineGeneration;
      Future.delayed(const Duration(milliseconds: 100), () {
        if (_isCurrentLineSession(generation)) _processCurrentLine();
      });
    }
  }

  void _jumpBack(int jumpCount, int totalLines) {
    if (totalLines <= 0 || _saveDialogOpen) return;
    if (_sceneIsComplete) {
      // Back into the scene from its end: keep the screen on again.
      WakelockPlus.enable();
      _sessionEndedAt = null;
    }
    _invalidateLineSession();
    _stopAudio('jumpBack');
    _resetLineHelp();

    final current = ref.read(currentLineIndexProvider);
    final newIdx = (current - jumpCount).clamp(0, totalLines - 1);
    ref.read(currentLineIndexProvider.notifier).state = newIdx;
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    _scrollToCurrentLine();

    _clearMatchFeedback();

    // Haptic on jump back
    HapticFeedback.heavyImpact();

    if (_autoPlay) {
      final generation = _lineGeneration;
      Future.delayed(const Duration(milliseconds: 300), () {
        if (_isCurrentLineSession(generation)) _processCurrentLine();
      });
    }
  }

  /// Go back to the top. With [undoable] the actor gets a few seconds to
  /// change their mind, since this clears where they were and their scores.
  void _restartScene({bool undoable = false}) {
    _undoTimer?.cancel();
    _undoRestart.value = undoable
        ? (
            lineIndex: ref.read(currentLineIndexProvider),
            sessionId: _sessionId,
            startedAt: _sessionStartedAt,
            attempts: List.of(_lineAttempts),
            linesHeard: Set.of(_linesHeard),
          )
        : null;
    if (undoable) {
      _undoTimer = Timer(const Duration(seconds: 8), () {
        _undoRestart.value = null;
      });
    }

    _clearProgressCheckpoint(); // starting over — drop any saved position
    // Reset session tracking
    _sessionId = const Uuid().v4();
    _sessionStartedAt = DateTime.now();
    _lineAttempts.clear();
    _linesHeard.clear();
    _playFrom(0);
  }

  void _undoLastRestart() {
    final before = _undoRestart.value;
    if (before == null) return;
    _undoTimer?.cancel();
    _undoRestart.value = null;
    _sessionId = before.sessionId;
    _sessionStartedAt = before.startedAt;
    _lineAttempts
      ..clear()
      ..addAll(before.attempts);
    _linesHeard
      ..clear()
      ..addAll(before.linesHeard);
    _playFrom(before.lineIndex);
  }

  void _playFrom(int lineIndex) {
    _invalidateLineSession();
    _stopAudio('playFrom');
    _resetLineHelp();
    _sessionEndedAt = null;

    ref.read(currentLineIndexProvider.notifier).state = lineIndex;
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
    // Scene completion released the wakelock — "Run Again" needs it back or
    // the screen sleeps (and iOS suspends the mic) mid-rehearsal.
    WakelockPlus.enable();
    _clearMatchFeedback();
    _scrollToCurrentLine();

    if (_autoPlay) {
      final generation = _lineGeneration;
      Future.delayed(const Duration(milliseconds: 400), () {
        if (_isCurrentLineSession(generation)) _processCurrentLine();
      });
    }
  }

  /// From "listen" to rehearsing the same scene.
  void _rehearseNow() {
    ref.read(rehearsalModeProvider.notifier).state =
        RehearsalMode.sceneReadthrough;
    _startSpeechRecognition();
    _restartScene();
  }

  /// Pause the rehearsal because the OS took the audio away (interruption or
  /// route loss), or another page covers it. Mirrors _togglePause's pause branch, plus tells the actor
  /// why — a rehearsal that just stops with no explanation reads as a hang.
  void _pauseForInterruption(String reason) {
    if (!_isOnTop) return;
    final state = ref.read(rehearsalStateProvider);
    if (state != RehearsalState.playingOther &&
        state != RehearsalState.listeningForMe &&
        state != RehearsalState.prompting &&
        state != RehearsalState.ready) {
      return; // not mid-rehearsal (complete/paused) — nothing to pause
    }
    _invalidateLineSession();
    // Stopped, not paused: on Android just_audio starts a paused player again
    // by itself when the call ends, while the screen still says Paused.
    _stopAudio('audioInterruption');
    ref.read(rehearsalStateProvider.notifier).state = RehearsalState.paused;
    _dlog.log(LogCategory.rehearsal, 'Rehearsal paused: $reason');
    // A strip rather than a SnackBar, which would cover the Resume button.
    _notice.value = RehearsalNotice('$reason. Tap Resume to carry on.');
  }

  void _togglePause() {
    final current = ref.read(rehearsalStateProvider);
    if (current == RehearsalState.sceneComplete) return;
    _invalidateLineSession();
    if (current == RehearsalState.paused) {
      // A call takes audio focus away for good on Android; without it the
      // next interruption would go unnoticed.
      if (Platform.isAndroid) unawaited(PlaybackSession.ensurePlayback());
      ref.read(rehearsalStateProvider.notifier).state = RehearsalState.ready;
      if (_autoPlay) _processCurrentLine(sameLine: true);
    } else {
      _stopAudio('pause');
      ref.read(rehearsalStateProvider.notifier).state = RehearsalState.paused;
    }
  }

  // ── Remote media control handlers (AirPods / lock screen) ──

  /// The scene must not run on behind the question about takes, or once the
  /// actor has decided to leave.
  bool get _ignoresRemote => !mounted || _saveDialogOpen || _leaving;

  void _handleRemoteJumpBack() {
    if (_ignoresRemote || _jumpBackInProgress) return;
    _jumpBackInProgress = true;
    // Release the lock after a short delay so rapid taps are coalesced
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) _jumpBackInProgress = false;
    });
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final mc = ref.read(rehearsalCharacterProvider);
    if (script == null || scene == null) return;
    final dialogueLines = _getRehearsalLines(script, scene, mc);
    final mode = ref.read(rehearsalModeProvider);

    if (mc != null &&
        mode != RehearsalMode.readthrough &&
        dialogueLines.length > 1) {
      // Find the actor's PREVIOUS cue line (not the one they're
      // currently on, but the one before that), then go 2 lines
      // before it so they hear the full cue leading in.
      final current = ref.read(currentLineIndexProvider);
      final maxIdx = dialogueLines.length - 1;

      // Step 1: Walk back to find the actor's current/most recent line
      var myLine = current.clamp(0, maxIdx);
      while (myLine > 0 && !dialogueLines[myLine].isForCharacter(mc)) {
        myLine--;
      }

      // Step 2: Walk back past it to find the PREVIOUS actor line
      var prevMyLine = (myLine - 1).clamp(0, maxIdx);
      while (prevMyLine > 0 && !dialogueLines[prevMyLine].isForCharacter(mc)) {
        prevMyLine--;
      }
      // If we couldn't find a previous line, use the current one
      if (!dialogueLines[prevMyLine].isForCharacter(mc)) {
        prevMyLine = myLine;
      }

      // Step 3: Go 2 lines before that previous cue
      var target = (prevMyLine - 2).clamp(0, maxIdx);

      // NEVER land on the actor's own line — always land on a cue line
      // so TTS plays and the actor hears the setup
      while (target < maxIdx && dialogueLines[target].isForCharacter(mc)) {
        target = (target - 1).clamp(0, maxIdx);
        if (target == 0) break; // can't go further back
      }

      if (current == 0) return; // first line — nothing to jump back to
      final jumpCount = (current - target).clamp(1, current);

      _dlog.log(
        LogCategory.rehearsal,
        'Jump back: current=$current, myLine=$myLine, '
        'prevMyLine=$prevMyLine, target=$target, jump=$jumpCount',
      );

      _jumpBack(jumpCount, dialogueLines.length);
    } else {
      // Listen/readthrough mode — use configured jump count
      final jumpCount = ref.read(jumpBackLinesProvider);
      _jumpBack(jumpCount, dialogueLines.length);
    }
  }

  void _handleRemoteSkip() {
    if (_ignoresRemote) return;
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    final mc = ref.read(rehearsalCharacterProvider);
    if (script == null || scene == null) return;
    final dialogueLines = _getRehearsalLines(script, scene, mc);
    _advanceLine(dialogueLines.length);
  }

  void _handleRemotePlayPause() {
    if (_ignoresRemote) return;
    _togglePause();
  }

  /// Record an attempt for the given line.
  void _recordAttempt(
    ScriptLine line, {
    required bool skipped,
    required bool scored,
  }) {
    _lineAttempts.add(
      LineAttempt(
        lineId: line.id,
        lineText: line.text.length > 80
            ? '${line.text.substring(0, 77)}...'
            : line.text,
        attemptCount: _currentAttemptCount,
        bestScore: _currentBestScore,
        skipped: skipped,
        prompted: _linePrompted,
        scored: scored,
      ),
    );
  }

  /// Record what came of the actor's line when they move on by hand.
  void _recordCurrentLineAttempt() {
    final line = _myCurrentLine;
    if (line == null) return;
    final threshold = ref.read(matchThresholdProvider) / 100.0;
    final wasListening =
        ref.read(rehearsalStateProvider) == RehearsalState.listeningForMe;
    _recordAttempt(
      line,
      skipped: _currentBestScore < threshold,
      // Moving on by hand because nothing was listening says nothing about
      // how well they knew it. Skipping a line while it was heard does.
      scored: _currentBestScore > 0 || (wasListening && _wordsAreChecked),
    );
  }

  // ── Rehearsal Audio Capture ──────────────────────────

  /// Android path for the actor's line (see [_startListeningForMyLine]).
  ///
  /// The app owns the mic (the platform recognizer won't share it): one native
  /// AudioRecord captures the line to .m4a AND streams PCM up here, where the
  /// on-device recognizer ([LiveAsrService]) produces partial transcripts for
  /// the same live word-matching iOS gets. When the ASR model isn't
  /// downloaded, degrades to the old record-only behavior: advance once the
  /// actor has spoken and gone quiet.
  Future<void> _startRecordOnlyCapture(ScriptLine line, int generation) async {
    if (!_isCurrentLineSession(generation)) return;

    // Instant when already running (warmed at rehearsal start). When it's
    // still loading — e.g. resuming straight into the actor's line — do NOT
    // hold the mic hostage: start capturing after a short grace and attach
    // matching mid-line when the recognizer arrives (words spoken before then
    // aren't matched, but the recording is complete and the silence timers
    // still advance). Blocking here cost 8.7 s of dead mic in the field.
    final liveAsr = LiveAsrService.instance;
    bool? asrStarted; // null = still loading
    final asrFuture = liveAsr.ensureStarted().then((ok) => asrStarted = ok);
    if (!liveAsr.isRunning) {
      await Future.any([
        asrFuture,
        Future.delayed(const Duration(milliseconds: 250)),
      ]);
    } else {
      asrStarted = true;
    }
    if (!_isCurrentLineSession(generation)) return;
    final liveMatching = asrStarted == true;
    _liveMatchingActive = liveMatching;

    // Say once per rehearsal why lines don't match live — and how to get it.
    // Only when the engine reported it CAN'T start (model missing) — not
    // while it's merely still loading.
    if (asrStarted == false && !_liveAsrNoticeShown) {
      _liveAsrNoticeShown = true;
      _notice.value = RehearsalNotice(
        'Download "Live Line Matching" and rehearsal will follow your words.',
        actionLabel: 'Download',
        onAction: () => context.push('/ai-models'),
      );
    }

    // Mic level for the listening indicator. While the actor is audibly
    // speaking, push the hard-cap silence timer back so a long line isn't cut
    // off even when recognition produces nothing.
    _stt.onLevel = (level) {
      if (!_isCurrentLineSession(generation)) return;
      if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
        return;
      }
      _micLevel.value = level;
      if (_stt.hearsVoice) {
        _heardVoice = true;
        _resetSilenceTimer(line, generation);
      }
    };

    // Endpoint on silence. With live matching this mirrors iOS: advance only
    // once the match score has crossed the threshold AND the actor has gone
    // quiet. Without it (model not downloaded), speech-then-quiet is all the
    // signal there is.
    final threshold = ref.read(matchThresholdProvider) / 100.0;
    _stt.onSilence = (silence) {
      if (!_isCurrentLineSession(generation)) return;
      if (ref.read(rehearsalStateProvider) != RehearsalState.listeningForMe) {
        return;
      }
      if (_liveMatchingActive) {
        if (_matchScore.value < threshold) return;
        if (silence >= _requiredAdvanceSilence(line)) {
          _confirmLineMatch(line);
        }
        return;
      }
      if (silence >=
          Duration(milliseconds: ref.read(rehearsalAdvanceSilenceMsProvider))) {
        _confirmLineMatch(line);
      }
    };

    void attachMatching() {
      liveAsr.onPartial = (text) =>
          _handleRecognizedForLine(line, text, generation);
      SttChannel.instance.onPcm = liveAsr.feedPcm;
      liveAsr.startUtterance();
    }

    if (liveMatching) {
      attachMatching();
    } else if (asrStarted == null) {
      // Still loading — upgrade this line to live matching when it's ready,
      // if the actor is still on it and the mic is still capturing.
      unawaited(
        asrFuture.then((_) {
          if (asrStarted != true ||
              !_isCurrentLineSession(generation) ||
              _capture == null) {
            return;
          }
          if (ref.read(rehearsalStateProvider) !=
              RehearsalState.listeningForMe) {
            return;
          }
          _dlog.log(LogCategory.stt, 'LiveASR: attached mid-line');
          _liveMatchingActive = true;
          attachMatching();
        }),
      );
    }

    final dir = await getTemporaryDirectory();
    if (!_isCurrentLineSession(generation)) return;
    _dlog.log(
      LogCategory.rehearsal,
      'Capture(Android): starting for ${line.id} '
      '(live matching: $liveMatching)',
    );
    final capture = _openCapture(line, dir);
    final started = await _stt.startLineCapture(capture.path);
    if (_captureWasOvertaken(capture, generation, started: started)) return;
    if (started) {
      // Hard fallback so a silent/never-ending mic still advances.
      // Stamp the ceiling here too — this is Android's listen start, and a
      // stale stamp from the previous line would trip pastCeiling instantly.
      _listenStartedAt = DateTime.now();
      _listenMaxWait = _maxListenFor(line);
      _resetSilenceTimer(line, generation);
    } else {
      _dlog.logError(
        LogCategory.error,
        'Capture(Android): recording failed to start',
      );
      _abandonCapture();
      _waitForManualAdvance(_cannotHearNotice);
    }
  }

  Future<void> _startCaptureForLine(ScriptLine line, int generation) async {
    var started = false;
    try {
      final dir = await getTemporaryDirectory();
      if (!_isCurrentLineSession(generation)) return;
      final capture = _openCapture(line, dir);
      started = await _stt.startRecording(capture.path);
      if (_captureWasOvertaken(capture, generation, started: started)) return;
    } catch (e) {
      _dlog.logError(LogCategory.error, 'Capture: start exception', e);
      if (!_isCurrentLineSession(generation)) return;
    }
    _dlog.log(LogCategory.rehearsal, 'Capture: started=$started');
    if (started) return;
    // Never silent: the actor isn't being recorded — say so instead of
    // carrying on as if they are. Matching still works.
    _capture = null;
    _notice.value = _notRecordedNotice;
  }

  static const _notRecordedNotice = RehearsalNotice(
    "This line isn't being recorded. Rehearsal still follows your words.",
  );

  /// The phone dropped the open recording. On an iPhone listening has carried
  /// on, so the actor can finish the line; only its take is lost. On Android
  /// the recording was all that listened.
  void _onRecordingLost() {
    if (!mounted || _capture == null) return;
    if (_usesRecordOnlyCapture) {
      _abandonCapture();
      _onStoppedListening();
      return;
    }
    _capture = null;
    _notice.value = _notRecordedNotice;
  }

  _OpenCapture _openCapture(ScriptLine line, Directory directory) =>
      _capture = _OpenCapture(
        line.id,
        p.join(directory.path, RehearsalTake.temporaryFileName(line.id)),
        ++_captureSequence,
      );

  /// True when the actor moved on while [capture] was starting. Whoever moved
  /// on has closed it, but if the start was still on its way at that moment
  /// it opened afterwards, so close it again unless a newer one is open.
  bool _captureWasOvertaken(
    _OpenCapture capture,
    int generation, {
    required bool started,
  }) {
    if (identical(_capture, capture)) {
      if (_isCurrentLineSession(generation)) return false;
      _abandonCapture();
    } else if (started && _capture == null) {
      unawaited(_stt.discardRecording());
    }
    return true;
  }

  /// Hands over the open capture, if any, for the caller to close.
  _OpenCapture? _detachCapture() {
    // Not on behalf of a newer screen, which may be listening by now.
    if (_usesRecordOnlyCapture &&
        (_capture != null || identical(_onTop, this))) {
      // Stop feeding the recognizer and flush the utterance. Any final words
      // it emits are dropped by the generation guard: harmless.
      SttChannel.instance.onPcm = null;
      LiveAsrService.instance.endUtterance();
    }
    final capture = _capture;
    _capture = null;
    return capture;
  }

  /// End the capture and throw it away.
  void _abandonCapture() {
    if (_detachCapture() == null) return;
    unawaited(_stt.discardRecording());
  }

  /// End the capture and keep what the actor said. [matched] is whether it
  /// matched the script.
  void _closeCapture({required bool matched}) {
    // Only where the system recognizer listened along and heard nothing
    // either. A low level alone may be a quiet speaker: that take is kept,
    // and offered as one that could not be checked.
    if (!_usesRecordOnlyCapture &&
        !_heardVoice &&
        _recognizedText.value.isEmpty) {
      _abandonCapture();
      return;
    }
    final capture = _detachCapture();
    if (capture == null) return;
    late final Future<void> finalizing;
    finalizing = _keepCapture(
      capture,
      matched: matched,
      voiceHeard: _heardVoice || _recognizedText.value.isNotEmpty,
    ).whenComplete(() => _finalizing.remove(finalizing));
    _finalizing.add(finalizing);
  }

  Future<void> _keepCapture(
    _OpenCapture capture, {
    required bool matched,
    required bool voiceHeard,
  }) async {
    final result = await _stt.stopRecording();
    final path = result?['path'] as String?;
    final durationMs = result?['durationMs'] as int? ?? 0;
    final file = path == null ? null : File(path);
    final size = file != null && file.existsSync() ? file.lengthSync() : 0;
    _dlog.log(
      LogCategory.rehearsal,
      'Capture: stopped for ${capture.lineId}: ${durationMs}ms, ${size}B',
    );
    if (path == null || durationMs <= 500 || size <= 100) {
      await RehearsalTake.deleteTemporaryFile(path ?? capture.path);
      if (voiceHeard && (path == null || durationMs > 500)) _sayTakeIsLost();
      return;
    }
    final take = RehearsalTake(
      lineId: capture.lineId,
      path: path,
      durationMs: durationMs,
      matched: matched,
      sequence: capture.sequence,
      voiceHeard: voiceHeard,
    );
    if (!mounted) {
      await take.deleteFile(); // the actor left without keeping any
      return;
    }
    final existing = _takes[take.lineId];
    if (existing != null && !take.isBetterThan(existing)) {
      await take.deleteFile();
      return;
    }
    _takes[take.lineId] = take;
    _takeCount.value = _takes.length;
    await existing?.deleteFile();
  }

  /// A toast, because the next line, or the end of the scene, is up already.
  void _sayTakeIsLost() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showAutoToast(
      const SnackBar(
        content: Text(
          "Your last line couldn't be recorded. Go back to redo it.",
        ),
        behavior: SnackBarBehavior.floating,
        margin: _toastMargin,
        duration: Duration(seconds: 5),
      ),
    );
  }

  // ── Keeping takes ─────────────────────────────────────

  /// Wait for captures still being written, so none is missing from the list.
  Future<void> _settleTakes() async {
    if (_finalizing.isEmpty) return;
    await Future.wait(
      _finalizing.toList(),
    ).timeout(const Duration(seconds: 3), onTimeout: () => const []);
  }

  Future<void> _offerToSaveAtEnd() async {
    if (_offeredToSave) return; // the summary has a button for it
    await _settleTakes();
    if (!mounted || !_sceneIsComplete || _takes.isEmpty) return;
    _offeredToSave = true;
    await _offerToSaveTakes();
  }

  /// Asks what to do with the takes, and does it. Returns false if the actor
  /// closed the question without answering; the takes are then still there.
  Future<bool> _offerToSaveTakes({bool leaving = false}) async {
    if (_takes.isEmpty) return true;
    if (_saveDialogOpen) return false;
    final production = ref.read(currentProductionProvider);
    final character = ref.read(rehearsalCharacterProvider) ?? '';
    if (production == null || character.isEmpty) {
      // Without a character the cloud storage path would be malformed
      // ({prod}//{line}.m4a) and other devices couldn't resolve it.
      _dlog.log(LogCategory.rehearsal, 'No production or part to save into');
      return true;
    }

    // Everything the save needs is read now. It carries on after the actor
    // has left this screen, or even opened another production.
    final container = ProviderScope.containerOf(context, listen: false);
    final repository = ref.read(productionRepositoryProvider);
    final messenger = ScaffoldMessenger.of(context);
    final router = GoRouter.maybeOf(context);
    bool stillOpen() =>
        container.read(currentProductionProvider)?.id == production.id;
    final saver = RehearsalTakeSaver(
      character: character,
      previousRecording: (lineId) =>
          stillOpen() ? container.read(recordingsProvider)[lineId] : null,
      saveRow: (recording) async {
        await repository.saveRecording(production.id, recording);
        if (!stillOpen()) return;
        container.read(recordingsProvider.notifier).loadFromMap({
          recording.scriptLineId: recording,
        });
      },
      enqueueUpload: (recording) => SyncQueue.instance.enqueue(
        productionId: production.id,
        characterName: character,
        lineId: recording.scriptLineId,
        recordingId: recording.id,
        localPath: recording.localPath,
        durationMs: recording.durationMs,
        recordedAt: recording.recordedAt,
      ),
      isFileInUse: (path) =>
          [
            ...SyncQueue.instance.pending,
            ...SyncQueue.instance.failed,
          ].any((job) => job.localPath == path) ||
          container
              .read(understudyRecordingsProvider)
              .values
              .any((recording) => recording.localPath == path),
    );

    _saveDialogOpen = true;
    final SaveTakesDecision? decision;
    try {
      decision = await SaveTakesDialog.show(
        context,
        leaving: leaving,
        plan: SaveTakesPlan(
          _takes.values,
          hasRecording: ref.read(recordingsProvider).containsKey,
        ),
      );
    } finally {
      _saveDialogOpen = false;
    }
    switch (decision) {
      case null:
        return false;
      case DiscardTakes():
        _deleteTakes();
      case SaveTakes(:final takes):
        // From here the saver owns these files; closing the screen must not
        // delete them.
        takes.forEach(_forgetTake);
        _deleteTakes();
        unawaited(_saveTakes(saver, takes, messenger, router));
    }
    return true;
  }

  Future<void> _saveTakes(
    RehearsalTakeSaver saver,
    List<RehearsalTake> takes,
    ScaffoldMessengerState messenger,
    GoRouter? router,
  ) async {
    final failed = await saver.save(takes);
    final saved = takes.length - failed.length;
    _dlog.log(
      LogCategory.rehearsal,
      'Saved $saved rehearsal recordings, ${failed.length} failed',
    );
    // Once the screen is gone there is no button left to try again with.
    final canRetry = mounted;
    if (canRetry) {
      for (final take in failed) {
        _takes.putIfAbsent(take.lineId, () => take);
      }
      _takeCount.value = _takes.length;
    }
    String count(int n) => n == 1 ? '1 recording' : '$n recordings';
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          failed.isEmpty
              ? 'Saved ${count(saved)}'
              : "Couldn't save ${count(failed.length)}. Check your device has "
                    'free space, then '
                    '${canRetry ? 'try again' : 'record them again'}.',
        ),
        action: saved == 0 || router == null
            ? null
            : SnackBarAction(
                label: 'Review',
                onPressed: () => router.push('/recordings'),
              ),
        duration: Duration(seconds: failed.isEmpty ? 3 : 6),
      ),
    );
  }

  void _forgetTake(RehearsalTake take) => _takes.remove(take.lineId);

  void _deleteTakes() {
    for (final take in _takes.values) {
      unawaited(take.deleteFile());
    }
    _takes.clear();
    _takeCount.value = 0;
  }

  /// Leave, after asking about takes that would otherwise be lost.
  Future<void> _leave() async {
    if (_leaving) return;
    _leaving = true;
    var staying = true;
    try {
      final wasComplete = _sceneIsComplete;
      _invalidateLineSession();
      _stopAudio('leave');
      if (!wasComplete) {
        ref.read(rehearsalStateProvider.notifier).state = RehearsalState.paused;
      }
      await _settleTakes();
      if (!mounted) return;
      final decided = await _offerToSaveTakes(leaving: true);
      if (!mounted || !decided) return;
      staying = false; // still on screen while it slides away
      context.pop();
    } finally {
      if (staying) _leaving = false;
    }
  }

  /// Leaving mid-scene still counts as practice.
  void _savePartialSession() {
    if (_sceneIsComplete || _lineAttempts.isEmpty) return;
    final script = ref.read(currentScriptProvider);
    final scene = ref.read(selectedSceneProvider);
    if (script == null || scene == null) return;
    final lines = _getRehearsalLines(
      script,
      scene,
      ref.read(rehearsalCharacterProvider),
    );
    final index = ref.read(currentLineIndexProvider);
    if (index < lines.length) _saveSession(lines, stoppedAtLine: index + 1);
  }

  /// Save the rehearsal session to history.
  void _saveSession(List<ScriptLine> dialogueLines, {int? stoppedAtLine}) {
    final scene = ref.read(selectedSceneProvider);
    final myCharacter = ref.read(rehearsalCharacterProvider);
    final production = ref.read(currentProductionProvider);
    final mode = ref.read(rehearsalModeProvider);
    if (scene == null || myCharacter == null) return;

    final myLines = dialogueLines
        .where((l) => l.isForCharacter(myCharacter))
        .length;
    final score = RehearsalScore.of(_lineAttempts, ownLines: myLines);

    final session = RehearsalSession(
      id: _sessionId,
      productionId: production?.id ?? '',
      sceneId: scene.sceneName,
      sceneName: scene.displayLabel,
      character: myCharacter,
      startedAt: _sessionStartedAt,
      endedAt: DateTime.now(),
      totalLines: myLines,
      completedLines: score.matched,
      averageMatchScore: score.average ?? 0.0,
      lineAttempts: List.from(_lineAttempts),
      rehearsalMode: mode.name,
      stoppedAtLine: stoppedAtLine,
      sceneLineCount: stoppedAtLine == null ? null : dialogueLines.length,
    );

    ref.read(rehearsalHistoryProvider.notifier).add(session);
  }

  void _scrollToCurrentLine() {
    // Wait for the current frame to complete layout so the widget tree
    // has been rebuilt with the new currentLineIndexProvider value.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;

      // With cacheExtent: 10000 the target widget should be built.
      // Use ensureVisible on the GlobalKey for pixel-perfect scroll.
      final ctx = _currentLineKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.3, // position current line ~30% from top
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      } else {
        // Fallback: estimate scroll position if widget not yet built
        final currentIdx = ref.read(currentLineIndexProvider);
        const estimatedItemHeight = 140.0;
        final targetOffset = currentIdx * estimatedItemHeight;
        final maxScroll = _scrollController.position.maxScrollExtent;
        _scrollController.animateTo(
          targetOffset.clamp(0.0, maxScroll),
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }
}
