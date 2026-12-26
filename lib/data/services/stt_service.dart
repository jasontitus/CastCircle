import 'dart:async';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'line_transcript.dart';
import 'speaker_level.dart';
import 'stt_channel.dart';
import 'debug_log_service.dart';
import 'voice_level_detector.dart';

/// Speech-to-text service.
///
/// Primary engine: Apple SFSpeechRecognizer via custom platform channel
/// with contextualStrings for vocabulary hinting. Provides real-time
/// streaming results — words appear as you speak.
class SttService {
  SttService._();
  static final instance = SttService._();

  final SttChannel _sttChannel = SttChannel.instance;

  bool _isListening = false;

  /// Bumped on every listen()/stop() so delayed continuous-mode restarts can
  /// tell whether they belong to the current session.
  int _sessionGen = 0;
  int _nativeSessionId = 0;
  int? _currentLevelSessionId;
  int? _recordingLevelSessionId;

  String _locale = 'en-US';

  bool get isListening => _isListening;
  bool get isAvailable => _sttChannel.isInitialized;

  /// Open this app's page in the system settings (permissions).
  Future<bool> openAppSettings() => _sttChannel.openAppSettings();

  /// Whether the microphone may be used, without asking for it. Null when the
  /// platform cannot say.
  Future<bool?> microphoneAllowed() => _sttChannel.microphoneAllowed();
  String get locale => _locale;

  /// Initialize the STT engine.
  ///
  /// [locale] — BCP-47 locale (e.g. "en-US", "en-GB"). Use "en-GB" for
  /// British/classical/Shakespearean scripts to improve recognition of
  /// British vocabulary and speech patterns.
  ///
  /// [microphone] asks for the microphone too; without it this then fails.
  Future<bool> init({String locale = 'en-US', bool microphone = false}) async {
    _locale = locale;

    // Screenshot mode: skip native STT init so we don't trigger the iOS
    // speech recognition permission dialog, which blocks the screenshot run.
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('screenshot_mode') == true) {
        DebugLogService.instance.log(
          LogCategory.stt,
          'Screenshot mode: skipping STT init',
        );
        return false;
      }
    } catch (_) {}

    // Apple SFSpeechRecognizer — real-time streaming with vocabulary hints
    final appleOk = await _sttChannel.initialize(
      locale: locale,
      microphone: microphone,
    );
    if (appleOk) {
      DebugLogService.instance.log(
        LogCategory.stt,
        'STT ready (locale=$locale, contextualStrings)',
      );
      return true;
    }

    DebugLogService.instance.logError(
      LogCategory.stt,
      'No STT engine available',
    );
    return false;
  }

  // Stored callbacks for continuous mode restarts
  void Function(String)? _onResult;
  void Function()? _onDone;
  bool _continuous = false;
  List<String>? _vocabHints;

  // ── Carried transcript (mcpzim-style) ─────────────────
  //
  // Apple's recognizer auto-finalizes after ~0.6s of intra-utterance
  // silence, and can also start its text over inside a session. Without
  // carrying, a dramatic pause mid-line wipes the transcript (and the
  // match score with it). [LineTranscript] keeps what was heard and
  // emits the merged transcript so the line accumulates across both.
  final LineTranscript _transcript = LineTranscript();
  int _loggedRestarts = 0;
  int _resultCount = 0;

  /// Recognizer results received for the line being listened to, and the
  /// words heard so far. For the log: a line that fails with one result is a
  /// recognizer that stopped talking, not a line that was misheard.
  int get resultCount => _resultCount;
  int get heardWordCount {
    final text = _transcript.text.trim();
    return text.isEmpty ? 0 : text.split(_wsRe).length;
  }

  /// Recognition sessions in a row that failed, or were over at once, without
  /// hearing a word.
  int _failures = 0;
  static const _maxFailures = 3;

  /// More patience without an error: that is an audio input that changed, and
  /// headphones may need a few moments to settle.
  static const _maxQuickEnds = 5;

  /// A session that runs this long before it fails did listen. Phones also
  /// end one with an error when nobody has said anything yet, and an actor who
  /// is thinking must not be cut off.
  static const _quickFailure = Duration(seconds: 1);

  // ── Input level / endpointing ──────────────────────────
  //
  // The native tap reports mic energy ~12×/s, smoothed for the UI and to tell
  // speech from quiet; here we track how long it has been quiet for
  // end-of-utterance detection. Two detectors, because the two microphones
  // differ: iPhone levels are boosted, so quiet is judged against a fixed level
  // until the recognizer has heard this actor and then against their own peak
  // ([SpeakerLevel]). Android's are not, so there the bar follows the room
  // ([VoiceLevelDetector]).
  final SpeakerLevel _level = SpeakerLevel();
  final VoiceLevelDetector _voice = VoiceLevelDetector();
  bool _adaptive = false;
  bool _heardVoice = false;

  /// Start judging a new line. [adaptive] on Android.
  void _startLevels({required bool adaptive}) {
    _adaptive = adaptive;
    _heardVoice = false;
    _level.reset();
    _voice.startLine(adaptive: adaptive);
  }

  bool _recordOnlyCapture = false;

  DateTime? _silenceStart;

  /// Whether the microphone hears someone speaking right now.
  bool get hearsVoice => _adaptive ? _voice.hearsVoice : !_level.isQuiet;

  /// Whether someone has spoken since the line started.
  bool get _hasHeardVoice => _adaptive ? _voice.heardVoice : _heardVoice;

  /// Called with the smoothed input level (0..1) on every level event.
  void Function(double level)? onLevel;

  /// OS audio interruption (phone call, Siri, alarm) — pass-through from the
  /// native channel. Set/cleared by the rehearsal screen.
  set onAudioInterruption(
    void Function(bool began, bool shouldResume)? callback,
  ) => _sttChannel.onAudioInterruption = callback;

  /// The phone dropped the recording of the current line, for example because
  /// a headset with another audio format was connected. Listening goes on.
  set onRecordingLost(void Function()? callback) =>
      _sttChannel.onRecordingLost = callback == null
      ? null
      : (sessionId) {
          if (sessionId != _recordingLevelSessionId) return; // an older line
          callback();
        };

  /// Input route lost (headphones unplugged) — pass-through.
  set onAudioRouteLost(void Function()? callback) =>
      _sttChannel.onAudioRouteLost = callback;

  /// Called with the current silence duration on every level event while
  /// listening. [Duration.zero] while the actor is speaking. Only fires
  /// after some speech has been heard in this utterance, so leading
  /// silence (thinking before the line) never triggers endpointing.
  void Function(Duration silence)? onSilence;

  void _handleLevel(double level) {
    _voice.add(level);
    onLevel?.call(_level.add(level));
    if (hearsVoice) _heardVoice = true;

    if (!_isListening) return;

    if (hearsVoice) {
      _silenceStart = null;
      onSilence?.call(Duration.zero);
    } else if (_hasHeardVoice) {
      _silenceStart ??= DateTime.now();
      onSilence?.call(DateTime.now().difference(_silenceStart!));
    } else {
      _silenceStart = null;
    }
  }

  /// Start listening for speech. Calls [onResult] with recognized words
  /// in real-time as they are spoken.
  ///
  /// The text passed to [onResult] is cumulative across the recognizer's
  /// automatic finalizations — pauses mid-line don't reset it.
  ///
  /// [vocabularyHints] — words/phrases to boost in recognition. Pass
  /// character names, script-specific terms, or the expected line's words
  /// to improve accuracy.
  ///
  /// When [continuous] is true, listening automatically restarts after
  /// each recognition session until [stop] is called.
  Future<void> listen({
    required void Function(String recognizedWords) onResult,
    void Function()? onDone,
    bool continuous = false,
    Duration listenFor = const Duration(seconds: 30),
    List<String>? vocabularyHints,
  }) async {
    // Auto-init if needed (with the locale the caller configured, not the
    // en-US default — a deferred-init race must not downgrade en-GB).
    if (!_sttChannel.isInitialized) {
      final ok = await init(locale: _locale);
      if (!ok) {
        onDone?.call();
        return;
      }
    }

    _sessionGen++;
    _isListening = true;
    _continuous = continuous;
    _onResult = onResult;
    _onDone = onDone;
    _vocabHints = vocabularyHints;
    _transcript.reset();
    _loggedRestarts = 0;
    _resultCount = 0;
    _failures = 0;
    _silenceStart = null;
    _startLevels(adaptive: false);
    _sttChannel.onLevel = _handleLevel;

    await _startAppleSession();
  }

  Future<void> _startAppleSession() async {
    if (!_isListening) return;
    final gen = _sessionGen;

    final nativeSessionId = ++_nativeSessionId;
    _currentLevelSessionId = nativeSessionId;
    final startedAt = Stopwatch()..start();
    var failed = false;
    var heardWords = false; // in this session
    final ok = await _sttChannel.listen(
      sessionId: nativeSessionId,
      onDevice: true,
      contextualStrings: _vocabHints,
      onResult: (text, isFinal) {
        if (gen != _sessionGen) return;
        _resultCount++;
        final merged = _transcript.update(text);
        if (_transcript.restartsInSession > _loggedRestarts) {
          // Counts only — the words are the actor's script.
          _loggedRestarts = _transcript.restartsInSession;
          DebugLogService.instance.log(
            LogCategory.stt,
            'recognizer started its text over mid-session '
            '(final=$isFinal): kept ${_transcript.closedWordCount} words',
          );
        }
        if (text.trim().isNotEmpty) {
          heardWords = true;
          _level.speechRecognized();
        }
        _onResult?.call(merged);
      },
      onError: () {
        if (startedAt.elapsed < _quickFailure || _hasHeardVoice) {
          failed = true;
        }
      },
      onDone: () {
        if (gen != _sessionGen) return;
        final useless = failed || startedAt.elapsed < _quickFailure;
        _failures = useless && !heardWords ? _failures + 1 : 0;
        final limit = failed ? _maxFailures : _maxQuickEnds;
        if (_continuous && _isListening && _failures < limit) {
          // The recognizer auto-finalized (intra-utterance pause).
          // Carry the finalized text forward and restart so the
          // transcript keeps accumulating.
          _transcript.endSession();
          _loggedRestarts = _transcript.restartsInSession;
          DebugLogService.instance.log(
            LogCategory.stt,
            'recognizer session ended mid-line: carrying '
            '${_transcript.closedWordCount} words into the next',
          );
          // Auto-restart after brief pause. Guard on the session generation:
          // if a NEW listen() started during the 200ms (next actor line),
          // this stale restart would tear down and recreate its native
          // session, eating the first words the actor speaks.
          // Longer after a failure, which may be over in a moment (headphones
          // being connected).
          Future.delayed(Duration(milliseconds: 200 << _failures), () {
            if (_isListening && gen == _sessionGen) {
              _startAppleSession();
            }
          });
        } else {
          _isListening = false;
          _onDone?.call();
          _onResult = null;
          _onDone = null;
        }
      },
    );
    if (gen != _sessionGen) return;

    if (!ok) {
      _isListening = false;
      _onDone?.call();
      _onResult = null;
      _onDone = null;
    }
  }

  /// Stop listening.
  ///
  /// [discard] parameter kept for API compatibility but not needed
  /// for Apple engine (no pending transcription to discard).
  Future<void> stop({bool discard = false}) async {
    _sessionGen++;
    _isListening = false;
    _recordOnlyCapture = false;
    _currentLevelSessionId = null;
    _recordingLevelSessionId = null;
    _continuous = false;
    _onResult = null;
    _onDone = null;
    _vocabHints = null;
    _transcript.reset();
    _loggedRestarts = 0;
    _silenceStart = null;
    _startLevels(adaptive: false);
    onSilence = null;
    onLevel = null;
    _sttChannel.onLevel = null;
    await _sttChannel.stop();
  }

  // ── Match Score ───────────────────────────────────────

  /// Match score using Longest Common Subsequence (LCS) of words.
  ///
  /// Unlike simple set overlap, this respects word order — the user
  /// must say the words in roughly the right sequence to score well.
  /// Handles insertions, deletions, and STT adding extra words gracefully.
  /// Strip stage directions the same way [matchScore] does.
  // Compiled once: these run per partial STT result (several times/second
  // while the actor speaks), and RegExp() compiles on construction.
  static final _parenRe = RegExp(r'\([^)]*\)');
  static final _bracketRe = RegExp(r'\[[^\]]*\]');
  static final _unclosedRe = RegExp(r'[(\[][^)\]]*$');
  static final _wsRe = RegExp(r'\s+');
  static final _nonWordSpaceRe = RegExp(r'[^\w\s]');

  static String _dialogueOnly(String expected) => expected
      .replaceAll(_parenRe, ' ')
      .replaceAll(_bracketRe, ' ')
      .replaceAll(_unclosedRe, ' '); // unclosed (OCR-dropped close)

  /// Whether the transcript shows the actor actually REACHED THE END of the
  /// line: at least two of its last three dialogue words appear near the end
  /// of what was heard (one suffices for one/two-word lines).
  ///
  /// This is the discriminator between "score is high because the actor is
  /// most of the way through" and "score is high because they finished":
  /// a 70%+ score mid-line plus a breath used to advance the line out from
  /// under a slow, deliberate reader. Not reliable at 100%-via-hint-completion
  /// (the recognizer writes the ending into the transcript unheard) — callers
  /// combine this with the reading-time plausibility check for that case.
  static bool heardLineEnding(String expected, String spoken) {
    // Hyphens become spaces BEFORE normalizing: _normalize deletes them,
    // gluing "good-humoured" into one token the recognizer (which emits
    // "good humoured") could never produce.
    final exp = _scoredWords(
      _normalize(
        _dialogueOnly(expected).replaceAll('-', ' '),
      ).split(_wsRe).where((w) => w.isNotEmpty).toList(),
    );
    if (exp.isEmpty) return true;
    final spo = _asWritten(
      exp,
      _normalize(
        spoken.replaceAll('-', ' '),
      ).split(_wsRe).where((w) => w.isNotEmpty).toList(),
    );
    if (spo.isEmpty) return false;
    // Anchor: the transcript must actually END at the line's ending — one
    // of the line's last two words must be among the last two heard words.
    // Without this, lines ending in common words ("...as I sit by the
    // fire") matched mid-sentence: "by"/"the" appear everywhere, so the
    // 2-of-3-anywhere-in-the-window test below fired while the actor was
    // still talking (field: cut off on the final line of a scene). If the
    // recognizer never emits the final words, callers fall back to the
    // long-silence path — a slower advance, never a cut-off.
    final lastExp = exp.length <= 2 ? exp : exp.sublist(exp.length - 2);
    final lastSpo = spo.length <= 2 ? spo : spo.sublist(spo.length - 2);
    if (!lastSpo.any(lastExp.contains)) return false;

    final tail = exp.length <= 3 ? exp : exp.sublist(exp.length - 3);
    final window = spo.length <= 8 ? spo : spo.sublist(spo.length - 8);
    var hits = 0;
    var windowIndex = 0;
    for (final word in tail) {
      final match = window.indexOf(word, windowIndex);
      if (match < 0) continue;
      hits++;
      windowIndex = match + 1;
    }
    return hits >= (tail.length <= 2 ? 1 : 2);
  }

  /// [spoken] with its word boundaries put where the script has them.
  ///
  /// The recognizer decides for itself whether a sound is one word or two
  /// ("cannot" as "can not", "today" as "to day"), and compared word for
  /// word each such difference costs the line a word or two. Only joins and
  /// splits that produce the script's own words are made; everything else is
  /// left as heard.
  static List<String> _asWritten(List<String> expected, List<String> spoken) {
    if (spoken.length < 2 && expected.length < 2) return spoken;
    final words = expected.toSet();
    final pairs = <String, int>{};
    for (var i = 0; i + 1 < expected.length; i++) {
      pairs.putIfAbsent(expected[i] + expected[i + 1], () => i);
    }
    final out = <String>[];
    for (var i = 0; i < spoken.length; i++) {
      final word = spoken[i];
      if (words.contains(word)) {
        out.add(word);
        continue;
      }
      final pair = pairs[word];
      if (pair != null) {
        out
          ..add(expected[pair])
          ..add(expected[pair + 1]);
        continue;
      }
      if (i + 1 < spoken.length &&
          !words.contains(spoken[i + 1]) &&
          words.contains(word + spoken[i + 1])) {
        out.add(word + spoken[i + 1]);
        i++;
        continue;
      }
      out.add(word);
    }
    return out;
  }

  /// Laughter and hesitation, as a script spells them. The recognizer does
  /// not write these down: for "Ha, ha! Are you honest?" it returned "Are you
  /// honest" (the take replayed through SFSpeechRecognizer, 2026-10-10), so
  /// the line scored 3 of 5 — under the threshold on every attempt, and a
  /// line said perfectly waited out the timeout (field, builds 169 and 170).
  static const _unwrittenSounds = {
    'ha', 'hah', 'haha', 'heh', 'hee', 'hm', 'hmm', 'mm', 'mhm', 'uh', 'um', //
    'er', 'erm',
  };

  /// The words of a line an actor can be held to: everything but
  /// [_unwrittenSounds], unless the line is nothing else.
  static List<String> _scoredWords(List<String> expected) {
    final words = expected
        .where((word) => !_unwrittenSounds.contains(word))
        .toList();
    return words.isEmpty ? expected : words;
  }

  static double matchScore(String expected, String spoken) {
    // Stage directions in parentheses/brackets aren't spoken by the actor, so
    // don't count them as expected words (otherwise "(crossing)" would make
    // "crossing" a word the actor is penalized for not saying).
    final dialogueExpected = _dialogueOnly(expected).replaceAll('-', ' ');
    final normalizedExpected = _normalize(dialogueExpected);
    if (normalizedExpected.isEmpty) return 1.0;

    final expectedWords = _scoredWords(normalizedExpected.split(_wsRe));
    final spokenWords = _asWritten(
      expectedWords,
      _normalize(spoken.replaceAll('-', ' ')).split(_wsRe),
    );

    if (spokenWords.isEmpty ||
        (spokenWords.length == 1 && spokenWords[0].isEmpty)) {
      return 0.0;
    }

    // LCS with fuzzy word matching (edit distance ≤ 1 counts as match).
    // Two rows, not a full (m+1)x(n+1) matrix: this runs on the MAIN isolate
    // for every recognition partial — several times a second while the actor
    // speaks — and the full-matrix version allocated a list-of-lists each
    // call.
    final m = expectedWords.length;
    final n = spokenWords.length;
    var prev = List<int>.filled(n + 1, 0);
    var cur = List<int>.filled(n + 1, 0);

    for (var i = 1; i <= m; i++) {
      for (var j = 1; j <= n; j++) {
        if (_wordsMatch(expectedWords[i - 1], spokenWords[j - 1])) {
          cur[j] = prev[j - 1] + 1;
        } else {
          cur[j] = prev[j] > cur[j - 1] ? prev[j] : cur[j - 1];
        }
      }
      final t = prev;
      prev = cur;
      cur = t..fillRange(0, n + 1, 0);
    }

    return prev[n] / m;
  }

  /// Check if two words match — exact or within edit distance 1.
  static bool _wordsMatch(String a, String b) {
    if (a == b) return true;
    if ((a.length - b.length).abs() > 1) return false;

    // Quick single-char edit distance check
    int diffs = 0;
    if (a.length == b.length) {
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) diffs++;
        if (diffs > 1) return false;
      }
      return true;
    }

    // Handle insertion/deletion (lengths differ by 1)
    final shorter = a.length < b.length ? a : b;
    final longer = a.length < b.length ? b : a;
    var si = 0;
    for (var li = 0; li < longer.length && si < shorter.length; li++) {
      if (shorter[si] == longer[li]) {
        si++;
      } else {
        diffs++;
        if (diffs > 1) return false;
      }
    }
    return true;
  }

  static String _normalize(String text) {
    return text.toLowerCase().replaceAll(_nonWordSpaceRe, '').trim();
  }

  // ── Concurrent Recording ─────────────────────────────

  /// Start a **record-only** capture (no speech recognizer).
  ///
  /// Used on Android, where `SpeechRecognizer` and the recorder can't share the
  /// mic. Wires mic-level events through [_handleLevel] so the caller's
  /// [onLevel]/[onSilence] fire (mic indicator + silence endpointing) even
  /// though no recognition is running. Returns false if recording can't start —
  /// the caller MUST surface that (never silently treat it as recording).
  Future<bool> startLineCapture(String path) async {
    _sessionGen++;
    _recordOnlyCapture = true;
    _currentLevelSessionId = ++_nativeSessionId;
    _continuous = false;
    _onResult = null;
    _onDone = null;
    _vocabHints = null;
    _transcript.reset();
    _loggedRestarts = 0;
    _isListening = true;
    _silenceStart = null;
    // Android's microphone is not boosted for us; see [VoiceLevelDetector].
    _startLevels(adaptive: true);
    _sttChannel.onLevel = _handleLevel;

    final ok = await startRecording(path);
    if (!ok) {
      _isListening = false;
      _recordOnlyCapture = false;
      _currentLevelSessionId = null;
      _sttChannel.onLevel = null;
      DebugLogService.instance.logError(
        LogCategory.stt,
        'startLineCapture: recorder refused to start ($path)',
      );
    }
    return ok;
  }

  /// Start recording audio alongside STT (same mic tap).
  /// The audio file will be saved to [path] as .m4a.
  Future<bool> startRecording(String path) async {
    final sessionId = _currentLevelSessionId ?? ++_nativeSessionId;
    _currentLevelSessionId ??= sessionId;
    _recordingLevelSessionId = sessionId;
    DebugLogService.instance.log(
      LogCategory.rehearsal,
      'STT.startRecording: $path',
    );
    final ok = await _sttChannel.startRecording(path, sessionId: sessionId);
    if (!ok && !_isListening && _currentLevelSessionId == sessionId) {
      _currentLevelSessionId = null;
      _recordingLevelSessionId = null;
    }
    DebugLogService.instance.log(
      LogCategory.rehearsal,
      'STT.startRecording → $ok',
    );
    return ok;
  }

  /// Stop recording and finalize the file.
  /// Returns {path, durationMs} or null.
  Future<Map<String, dynamic>?> stopRecording() async {
    if (_recordOnlyCapture) {
      _sessionGen++;
      _recordOnlyCapture = false;
      _continuous = false;
      _onResult = null;
      _onDone = null;
      _vocabHints = null;
      _transcript.reset();
      _loggedRestarts = 0;
      _isListening = false;
      _currentLevelSessionId = null;
      _silenceStart = null;
      _startLevels(adaptive: false);
      onSilence = null;
      onLevel = null;
      _sttChannel.onLevel = null;
    }
    DebugLogService.instance.log(
      LogCategory.rehearsal,
      'STT.stopRecording: calling...',
    );
    // Cleared before the await: finalizing takes a moment, and the next line's
    // recording may have set its own id by the time it returns.
    final recordingSessionId = _recordingLevelSessionId;
    _recordingLevelSessionId = null;
    final result = await _sttChannel.stopRecording();
    if (!_isListening && _currentLevelSessionId == recordingSessionId) {
      _currentLevelSessionId = null;
    }
    if (result != null) {
      DebugLogService.instance.log(
        LogCategory.rehearsal,
        'STT.stopRecording → path=${result['path']}, duration=${result['durationMs']}ms',
      );
    } else {
      DebugLogService.instance.log(
        LogCategory.rehearsal,
        'STT.stopRecording → null (not recording?)',
      );
    }
    return result;
  }

  /// End an open recording and delete what it captured. The native side has
  /// one recording at a time and keeps it open across [stop], so every path
  /// that leaves a line unfinished must call this (or [stopRecording]) first.
  Future<void> discardRecording() async {
    final result = await stopRecording();
    final path = result?['path'] as String?;
    if (path == null) return;
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  // ── Helpers ───────────────────────────────────────────

  void dispose() {
    _sttChannel.dispose();
  }
}
