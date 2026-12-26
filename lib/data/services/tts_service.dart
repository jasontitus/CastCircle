import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:firebase_performance/firebase_performance.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'debug_log_service.dart';
import 'kokoro_onnx_service.dart' show KokoroOnnxService;
import 'perf_service.dart';
import 'playback_session.dart';
import 'wav_silence.dart';

/// TTS engine type.
enum TtsEngine {
  /// Kokoro on-device neural TTS via MLX (iOS, highest quality).
  kokoroMlx,

  /// Kokoro on-device neural TTS via sherpa-onnx (Android — fp16 pack,
  /// synthesized in a background isolate; see KokoroOnnxService).
  kokoroOnnx,

  /// System TTS (fallback when Kokoro model not loaded).
  system,
}

/// Text-to-speech service using Kokoro via MLX.
///
/// Priority chain for playing other characters' lines:
///   1. Real recording by primary actor
///   2. Real recording by understudy (if fallback enabled)
///   3. Voice-cloned audio (if voice cloning enabled)
///   4. Kokoro MLX on-device TTS (default fallback)
///   5. System TTS (last resort — only if Kokoro unavailable)
class TtsService {
  TtsService._();
  static final instance = TtsService._();

  static const _channel = MethodChannel('com.lineguide/kokoro_mlx');

  final FlutterTts _systemTts = FlutterTts();
  final AudioPlayer _audioPlayer = AudioPlayer();

  /// When audio last played. Used to decide whether the output is cold — see
  /// the padding in the Kokoro play path.
  DateTime? _lastPlaybackAt;

  /// The output is treated as asleep when nothing has played for a few
  /// seconds. Mid-rehearsal, lines follow each other closely and stay warm.
  bool get _outputIsCold {
    final last = _lastPlaybackAt;
    return last == null ||
        DateTime.now().difference(last) > const Duration(seconds: 3);
  }

  String? _tempDirPath;
  Future<String> _tempDir() async =>
      _tempDirPath ??= (await getTemporaryDirectory()).path;
  StreamSubscription? _playerStateSub;
  bool _initialized = false;
  TtsEngine _activeEngine = TtsEngine.kokoroMlx;

  // Map character names to Kokoro voice IDs (set by voice config or fallback)
  final Map<String, String> _characterVoices = {};

  // Per-character speed overrides (from voice config)
  final Map<String, double> _characterSpeeds = {};

  // System TTS voices (fallback)
  final Map<String, Map<String, String>> _characterSystemVoices = {};
  final Map<String, double> _characterPitches = {}; // gender-based pitch
  List<dynamic> _availableSystemVoices = [];
  String _systemLocale = 'en-US';

  // Kokoro MLX state
  bool _kokoroLoaded = false;

  void _setKokoroLoaded(bool loaded) {
    _kokoroLoaded = loaded;
    _kokoroLoadedNotifier.value = loaded;
  }

  /// Unload in progress. A load waits for it: the native side would otherwise
  /// answer "already loaded" for an engine that is about to be dropped.
  Future<void>? _unloading;

  /// True after the model was unloaded only to free memory. It is still on
  /// disk, so the next [init] or [speak] loads it again. Stays true until
  /// that has worked.
  bool _reloadOnDemand = false;

  /// First start in progress, shared by everyone who asks for it.
  Future<void>? _initializing;

  /// Load in progress, shared by everyone who needs the voices.
  Future<bool>? _loading;
  DateTime _loadStartedAt = DateTime(0);

  /// Nobody waits longer than this for a load; lines then use the system
  /// voice, and Kokoro once it is there.
  static const _longestLoadWait = Duration(seconds: 30);

  /// After a failed load, lines go on with the system voice for a while, and
  /// after a few failures until the next [init]. Each attempt can hold a line
  /// up for seconds.
  static const _retryAfter = Duration(minutes: 1);
  static const _maxFailedLoads = 3;
  int _failedLoads = 0;
  DateTime _loadFailedAt = DateTime(0);

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Listenable mirror of [_kokoroLoaded] for screens that rebuild when the
  /// on-device model becomes (or stops being) ready.
  final ValueNotifier<bool> _kokoroLoadedNotifier = ValueNotifier<bool>(false);
  ValueListenable<bool> get kokoroLoadedListenable => _kokoroLoadedNotifier;
  var _nextSynthesisGroup = 0;
  final Set<String> _ownedMlxDeliveries = {};
  final Set<String> _prefetchedMlxDeliveries = {};
  var _deliveryEpoch = 0;

  /// Fired the moment a line's FIRST audio actually starts playing.
  ///
  /// This — not speak()'s return — is the pipelining anchor: speak() only
  /// returns after playback COMPLETES, so a prefetch kicked "after speak"
  /// starts exactly when the next line already needs its audio (measured on
  /// Android playthrough: 6-10 s of silence between consecutive TTS lines
  /// despite "prefetching"). The rehearsal screen prefetches upcoming lines
  /// from here so their synthesis genuinely overlaps this line's playback.
  void Function()? onPlaybackStarted;

  // Completion callback — guarded by generation counter to fire exactly once per speak()
  Function? _completionHandler;
  bool _isSpeaking = false;
  Trace? _currentTrace; // Firebase Performance trace for current speak()
  int _speakGen = 0; // incremented each speak(), prevents stale completions
  int _activeGen =
      0; // gen at time of current speak(), used by system TTS completion
  bool _usingSystemTts =
      false; // true only when system TTS is actively speaking

  @visibleForTesting
  Function? get completionHandler => _completionHandler;

  TtsEngine get activeEngine => _activeEngine;
  bool get isKokoroLoaded => _kokoroLoaded;
  bool get isInitialized => _initialized;

  /// Set the system TTS language to match the production locale.
  /// Also refreshes and logs the filtered voice pool for diagnostics.
  Future<void> setLocale(String locale) async {
    _systemLocale = locale;
    await _systemTts.setLanguage(locale);
    _availableSystemVoices = await _systemTts.getVoices as List<dynamic>;
    // Log available voices for the locale so we can debug accent/gender issues
    final matching = _availableSystemVoices.where((v) {
      if (v is! Map) return false;
      final vLocale =
          v['locale']?.toString().replaceAll('_', '-').toLowerCase() ?? '';
      return vLocale == locale.replaceAll('_', '-').toLowerCase();
    }).toList();
    final names = matching.map((v) => (v as Map)['name'] ?? '?').toList();
    DebugLogService.instance.log(
      LogCategory.tts,
      'System TTS locale=$locale, ${matching.length} exact voices: $names',
    );
    // Log full metadata of first 3 voices to discover available fields
    for (var i = 0; i < matching.length && i < 3; i++) {
      DebugLogService.instance.log(
        LogCategory.tts,
        'Voice[$i] full data: ${matching[i]}',
      );
    }
  }

  /// Try to load Kokoro after model files are downloaded.
  /// Call this when the model download completes post-init.
  Future<bool> tryLoadKokoro() {
    final running = _loading;
    if (running != null) return running;
    if (_kokoroLoaded) return Future.value(true);
    _loadStartedAt = now();
    late final Future<bool> loading;
    loading = _loadKokoro().whenComplete(() {
      if (identical(_loading, loading)) _loading = null;
    });
    return _loading = loading;
  }

  Future<bool> _loadKokoro() async {
    var loaded = false;
    try {
      loaded = await _loadAnyKokoro();
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro load failed',
        e,
        stack,
      );
    }
    if (loaded) {
      _reloadOnDemand = false;
      _failedLoads = 0;
    } else {
      _failedLoads++;
      _loadFailedAt = now();
    }
    return loaded;
  }

  /// Bring back voices that were unloaded to free memory. [persistent] tries
  /// even after repeated failures.
  Future<void> _reloadKokoro({required bool persistent}) async {
    if (_kokoroLoaded || !_reloadOnDemand) return;
    if (_loading == null && !persistent) {
      if (_failedLoads >= _maxFailedLoads) return;
      if (_failedLoads > 0 && now().difference(_loadFailedAt) < _retryAfter) {
        return;
      }
    }
    final loading = tryLoadKokoro();
    final wait = _longestLoadWait - now().difference(_loadStartedAt);
    if (wait <= Duration.zero) return;
    await loading.timeout(
      wait,
      onTimeout: () {
        DebugLogService.instance.logError(
          LogCategory.tts,
          'Kokoro is still loading; not waiting for it any longer',
        );
        return false;
      },
    );
  }

  Future<bool> _loadAnyKokoro() async {
    await _unloading;
    if (_kokoroLoaded) return true;
    final dlog = DebugLogService.instance;
    dlog.log(LogCategory.tts, 'tryLoadKokoro: attempting post-download load');

    // Try MLX first (iOS)
    _setKokoroLoaded(await _initKokoroMlx());
    if (_kokoroLoaded) {
      _activeEngine = TtsEngine.kokoroMlx;
      dlog.log(
        LogCategory.tts,
        'Kokoro MLX loaded successfully (post-download)',
      );
      return true;
    }

    // Android: sherpa-onnx engine
    if (Platform.isAndroid &&
        await KokoroOnnxService.instance.ensureStarted()) {
      _setKokoroLoaded(true);
      _activeEngine = TtsEngine.kokoroOnnx;
      dlog.log(
        LogCategory.tts,
        'Kokoro ONNX loaded successfully (post-download)',
      );
      return true;
    }

    dlog.log(LogCategory.tts, 'Kokoro still not available after download');
    return false;
  }

  /// Available Kokoro voices for character assignment.
  static const List<String> kokoroVoices = [
    'af_heart',
    'af_bella',
    'af_jessica',
    'af_nova',
    'af_sarah',
    'am_adam',
    'am_eric',
    'am_michael',
    'am_onyx',
    'bf_alice',
    'bf_emma',
    'bf_lily',
    'bm_daniel',
    'bm_george',
    'bm_lewis',
  ];

  /// Get ready to speak. Called again later (a rehearsal opens), it brings
  /// back voices that were unloaded to free memory.
  Future<void> init() {
    if (_initialized) return _reloadKokoro(persistent: true);
    return _initializing ??= _initialize().whenComplete(
      () => _initializing = null,
    );
  }

  Future<void> _initialize() async {
    // Try to load Kokoro on device: MLX on Apple platforms, sherpa-onnx on
    // Android.
    final dlog = DebugLogService.instance;
    _setKokoroLoaded(await _initKokoroMlx());
    if (_kokoroLoaded) {
      _activeEngine = TtsEngine.kokoroMlx;
      dlog.log(LogCategory.tts, 'Kokoro MLX loaded successfully');
    } else if (Platform.isAndroid &&
        await KokoroOnnxService.instance.ensureStarted()) {
      _setKokoroLoaded(true);
      _activeEngine = TtsEngine.kokoroOnnx;
      dlog.log(LogCategory.tts, 'Kokoro ONNX loaded successfully');
    } else {
      _activeEngine = TtsEngine.system;
      dlog.log(LogCategory.tts, 'Kokoro not available — system TTS fallback');
    }

    // Initialize system TTS as fallback (language updated per-session in setLocale)
    await _systemTts.setLanguage('en-US');
    await _systemTts.setSpeechRate(0.5);
    await _systemTts.setVolume(1.0);
    await _systemTts.setPitch(1.0);
    _availableSystemVoices = await _systemTts.getVoices as List<dynamic>;

    _systemTts.setStartHandler(() {
      DebugLogService.instance.log(
        LogCategory.tts,
        'System TTS started speaking (gen=$_activeGen)',
      );
    });

    _systemTts.setErrorHandler((msg) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'System TTS error: $msg (gen=$_activeGen)',
      );
      // Fire completion on error so rehearsal doesn't stall
      if (_usingSystemTts && _speakGen == _activeGen) {
        _usingSystemTts = false;
        _fireCompletion('systemTtsError');
      }
    });

    _systemTts.setCompletionHandler(() {
      // Only fire if system TTS is actually the active engine for this speak() call.
      // _systemTts.stop() can trigger stale completions during Kokoro playback,
      // which would prematurely advance the rehearsal and cut off audio.
      if (_usingSystemTts && _speakGen == _activeGen) {
        _usingSystemTts = false;
        _fireCompletion('systemTts');
      } else {
        DebugLogService.instance.log(
          LogCategory.tts,
          'System TTS completion ignored (usingSystem=$_usingSystemTts, gen=$_activeGen, current=$_speakGen)',
        );
      }
    });

    // DO NOT use playerStateStream for completion detection — it re-emits stale
    // 'completed' events during the next line's Kokoro synthesis, causing lines
    // to be skipped. Instead, completion is fired from _speakWithKokoroMlx after
    // play() returns, guarded by a generation counter.
    _playerStateSub = _audioPlayer.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        DebugLogService.instance.log(
          LogCategory.tts,
          'audioPlayer stream completed (gen=$_speakGen, speaking=$_isSpeaking) — ignored, using gen counter',
        );
      }
    });

    _initialized = true;
  }

  /// Initialize on-device Kokoro MLX model.
  /// Returns true if the model is loaded and ready for inference.
  Future<bool> _initKokoroMlx() async {
    final dlog = DebugLogService.instance;
    try {
      // Check if model files exist first (via getModelStatus)
      try {
        final status = await _channel.invokeMapMethod<String, dynamic>(
          'getModelStatus',
        );
        dlog.log(
          LogCategory.tts,
          'Kokoro model status: downloaded=${status?['downloaded']}, loaded=${status?['loaded']}',
        );
      } catch (_) {
        // getModelStatus not critical — continue to loadModel
      }

      dlog.log(LogCategory.tts, 'Kokoro: calling loadModel...');
      final result = await _channel.invokeMethod<bool>('loadModel');
      dlog.log(LogCategory.tts, 'Kokoro: loadModel returned $result');
      return result ?? false;
    } on PlatformException catch (e) {
      dlog.logError(
        LogCategory.tts,
        'Kokoro MLX load failed: ${e.code} — ${e.message}',
        e,
      );
      return false;
    } on MissingPluginException {
      dlog.logError(
        LogCategory.tts,
        'Kokoro MLX: platform channel not registered',
      );
      return false;
    } catch (e) {
      dlog.logError(
        LogCategory.tts,
        'Kokoro MLX: unexpected error during load',
        e,
      );
      return false;
    }
  }

  /// Check if the Kokoro MLX model is downloaded but not yet loaded.
  Future<bool> isModelDownloaded() async {
    try {
      final status = await _channel.invokeMapMethod<String, dynamic>(
        'getModelStatus',
      );
      return status?['downloaded'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Assign a specific Kokoro voice and speed to a character.
  ///
  /// Called by rehearsal screen after resolving voice config (preset + overrides).
  /// [locale] filters system TTS voices to matching language (e.g. "en-GB").
  /// [isMale] selects male/female system TTS voices by name heuristic.
  bool assignVoice(
    String character,
    int characterIndex, {
    String? voiceId,
    double? speed,
    String? locale,
    bool? isMale,
  }) {
    final assignedVoice =
        voiceId ?? kokoroVoices[characterIndex % kokoroVoices.length];
    final validVoice =
        KokoroOnnxService.speakerIdForVoice(assignedVoice) != null;
    if (validVoice) {
      _characterVoices[character] = assignedVoice;
      DebugLogService.instance.log(
        LogCategory.tts,
        'Voice assignment updated (idx=$characterIndex, speed=${speed ?? _currentSpeed})',
      );
    } else {
      // A stale/corrupt persisted override must not quietly speak as another
      // actor. Removing any prior assignment makes the product's explicit
      // default path apply, and the caller can surface the false result.
      _characterVoices.remove(character);
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Voice assignment rejected: unknown voice ID '
        '(length=${assignedVoice.length})',
      );
    }

    if (speed != null) {
      _characterSpeeds[character] = speed;
    }

    // Also assign a system TTS voice as fallback, filtered by locale and gender
    if (_availableSystemVoices.isNotEmpty) {
      final targetLocale = locale ?? 'en-US';
      final pool = _systemVoicesFor(targetLocale);

      // Filter by gender using Google TTS voice name conventions.
      // On-device voices use pattern: en-{cc}-x-{prefix}{letter}-{local|network}
      // The letter maps to Cloud TTS gender (cloud.google.com/text-to-speech/docs/voices).
      List<dynamic> genderPool = pool;
      if (isMale != null && pool.length > 1) {
        final filtered = pool.where((v) {
          if (v is! Map) return false;
          final name = (v['name']?.toString() ?? '').toLowerCase();
          final voiceGender = _googleTtsVoiceGender(name);
          if (voiceGender == null) return true; // unknown → include in both
          return isMale ? voiceGender == 'male' : voiceGender == 'female';
        }).toList();
        if (filtered.isNotEmpty) genderPool = filtered;
      }

      final sysIdx = characterIndex % genderPool.length;
      final voice = genderPool[sysIdx];
      if (voice is Map) {
        _characterSystemVoices[character] = Map<String, String>.from(voice);
        // Subtle pitch reinforcement for gender
        _characterPitches[character] = (isMale == true) ? 0.9 : 1.05;
        DebugLogService.instance.log(
          LogCategory.tts,
          'System fallback voice assigned '
          '(isMale=$isMale, pitch=${_characterPitches[character]})',
        );
      }
    }
    return validVoice;
  }

  /// The system voices to choose from for [locale]: that very locale if there
  /// are any, else the same language, else all. A voice on the device goes
  /// before the right accent, because the others send the line to a server.
  List<dynamic> _systemVoicesFor(String locale) {
    String localeOf(dynamic voice) => voice is Map
        ? (voice['locale']?.toString() ?? '').replaceAll('_', '-').toLowerCase()
        : '';
    final target = locale.replaceAll('_', '-').toLowerCase();
    final language = target.split('-').first;
    final sameLanguage = _availableSystemVoices
        .where((v) => localeOf(v).split('-').first == language)
        .toList();
    final voices = _onDevice(
      sameLanguage.isEmpty ? _availableSystemVoices : sameLanguage,
    );
    final exact = voices.where((v) => localeOf(v) == target).toList();
    return exact.isEmpty ? voices : exact;
  }

  /// Without the voices that need the network, and without those that still
  /// have to be downloaded, as long as others are left.
  static List<dynamic> _onDevice(List<dynamic> voices) {
    final local = voices.where((v) => !_needsNetwork(v)).toList();
    final installed = local
        .where((v) => !'${(v as Map)['features']}'.contains('notInstalled'))
        .toList();
    if (installed.isNotEmpty) return installed;
    return local.isNotEmpty ? local : voices;
  }

  /// Only Android has such voices, and says so for each. Google also puts it
  /// in the name.
  static bool _needsNetwork(dynamic voice) =>
      voice is! Map ||
      voice['network_required']?.toString() == '1' ||
      '${voice['name']}'.toLowerCase().endsWith('-network');

  /// For a character without a voice of its own. Null leaves the choice to the
  /// phone, which is fine where all voices are on the device.
  Map<String, String>? get _defaultSystemVoice {
    if (!_availableSystemVoices.any(_needsNetwork)) return null;
    final voice = _systemVoicesFor(_systemLocale).first;
    return voice is Map ? Map<String, String>.from(voice) : null;
  }

  /// Determine gender of a Google TTS on-device voice from its name.
  /// Maps voice name suffixes to Cloud TTS documented genders.
  /// Returns 'male', 'female', or null if unknown.
  static String? _googleTtsVoiceGender(String voiceName) {
    // Known male voices by full prefix (e.g. "rjs" is always male)
    if (voiceName.contains('-rjs-')) return 'male';

    // en-GB voices: en-gb-x-gb{letter} → Cloud en-GB-Standard-{letter}
    // A=F, B=M, C=F, D=M, F=F, G=F, N=F, O=M
    final gbMatch = RegExp(r'en-gb-x-gb([a-z])').firstMatch(voiceName);
    if (gbMatch != null) {
      return _cloudTtsGender('gb', gbMatch.group(1)!);
    }

    // en-US voices: en-us-x-{prefix}{letter}
    // A=M, B=M, C=F, D=M, E=F, F=F, G=F, H=F, I=M, J=M
    final usMatch = RegExp(r'en-us-x-\w\w([a-z])').firstMatch(voiceName);
    if (usMatch != null) {
      return _cloudTtsGender('us', usMatch.group(1)!);
    }

    return null;
  }

  /// Cloud TTS gender by locale and voice letter.
  static String? _cloudTtsGender(String locale, String letter) {
    const genderMap = {
      'gb': {
        'a': 'female',
        'b': 'male',
        'c': 'female',
        'd': 'male',
        'f': 'female',
        'g': 'female',
        'n': 'female',
        'o': 'male',
      },
      'us': {
        'a': 'male',
        'b': 'male',
        'c': 'female',
        'd': 'male',
        'e': 'female',
        'f': 'female',
        'g': 'female',
        'h': 'female',
        'i': 'male',
        'j': 'male',
      },
    };
    return genderMap[locale]?[letter];
  }

  /// Override the playback speed for a specific character.
  /// Used by fast mode to temporarily speed up/slow down TTS.
  void setCharacterSpeed(String character, double speed) {
    _characterSpeeds[character] = speed;
  }

  /// Speak text for a character using Kokoro MLX on-device TTS.
  ///
  /// Falls back to system TTS only if Kokoro is not available on this device.
  ///
  /// [precomputedChunks] — optional per-chunk synthesis futures (one per
  /// chunk, from [prepareKokoro]). When provided and the chunk count matches,
  /// playback starts as soon as the FIRST chunk resolves, while the rest
  /// keep synthesizing in the background.
  Future<void> speak(
    String text, {
    String? character,
    List<Future<String?>>? precomputedChunks,
  }) async {
    if (!_initialized) {
      final gen = _speakGen;
      await init();
      if (gen != _speakGen) return; // stopped before the voice was ready
    }
    // Stage directions in parentheses/brackets are never spoken — strip them so
    // the TTS reads only the dialogue. Abbreviations expand ("Mr." → "Mister")
    // so their periods can't read as sentence ends — see expandAbbreviations.
    text = expandAbbreviations(stripStageDirections(text));
    _currentTrace?.stop();
    _currentTrace = PerfService.instance.startTrace('tts_speak');
    _currentTrace?.putAttribute('engine', _kokoroLoaded ? 'kokoro' : 'system');
    final dlog = DebugLogService.instance;

    // Increment generation — any stale completion from previous speak() is ignored
    _speakGen++;
    _activeGen = _speakGen;
    _isSpeaking = true;
    _usingSystemTts =
        false; // Reset — only set true if we actually use system TTS

    // The whole line was a stage direction — nothing to speak. Fire completion
    // so the rehearsal flow still advances — but NEVER synchronously: every
    // other completion arrives from an async platform callback, and firing
    // inside the caller's stack re-entered the rehearsal advance path while
    // processCurrentLine was still on it (field: rehearsal hung dead on an
    // all-direction line).
    if (text.isEmpty) {
      final gen = _speakGen;
      Future.microtask(() {
        if (gen == _speakGen) _fireCompletion('emptyAfterStripDirections');
      });
      return;
    }

    if (!_kokoroLoaded && _reloadOnDemand) {
      final gen = _speakGen;
      await _reloadKokoro(persistent: false);
      if (gen != _speakGen) {
        if (precomputedChunks != null) {
          unawaited(releasePreparedKokoro(precomputedChunks));
        }
        return;
      }
    }

    // Try Kokoro MLX first (iOS only)
    if (_kokoroLoaded) {
      final gen = _speakGen;
      dlog.log(
        LogCategory.tts,
        'Kokoro ${_activeEngine == TtsEngine.kokoroOnnx ? 'ONNX' : 'MLX'} '
        'speak requested (chars=${text.length}, gen=$gen)',
      );
      final spoke = await _speakWithKokoroMlx(
        text,
        character: character,
        precomputedChunks: precomputedChunks,
      );
      if (spoke) return;
      // If a newer speak() was requested while we were waiting, don't fall back
      if (gen != _speakGen) return;
      dlog.log(
        LogCategory.tts,
        'Kokoro MLX failed, falling back to system TTS',
      );
    } else if (precomputedChunks != null) {
      unawaited(releasePreparedKokoro(precomputedChunks));
    }

    // Fall back to system TTS.
    // Release just_audio's audio session first — on Android, it holds exclusive
    // audio focus and flutter_tts silently fails to acquire it, producing no audio
    // and no completion callback, which stalls rehearsal.
    //
    // Pause, Next or leaving can come during any of these waits. The voice
    // would then speak over whatever follows, so look again before it starts.
    final gen = _speakGen;
    await _audioPlayer.stop();
    if (gen != _speakGen) return;
    _usingSystemTts = true;
    // Same .record-session hazard as the Kokoro path: make sure the shared
    // session is playback-capable before speaking. iOS only — on Android,
    // activating the session grabs audio focus, which is exactly what makes
    // flutter_tts fail silently (hence the player stop() above).
    if (Platform.isIOS) {
      await PlaybackSession.ensurePlayback();
    }
    dlog.log(LogCategory.tts, 'System TTS requested (chars=${text.length})');
    final voice = _characterSystemVoices[character] ?? _defaultSystemVoice;
    if (voice != null) await _systemTts.setVoice(voice);
    // Apply gender-based pitch (male=0.8 deeper, female=1.15 higher)
    final pitch =
        (character != null && _characterPitches.containsKey(character))
        ? _characterPitches[character]!
        : 1.0;
    await _systemTts.setPitch(pitch);
    if (gen != _speakGen) return;
    await _systemTts.speak(text);
  }

  /// Remove parenthetical / bracketed stage directions so the TTS speaks only
  /// the dialogue. In play scripts, "(…)" and "[…]" are delivery/stage
  /// directions ("(softly)", "(crossing to the window)", "[aside]"), never the
  /// spoken words — so they should never be read aloud. Collapses the leftover
  /// whitespace. Exposed for reuse (e.g. line-matching) and testing.
  // Compiled once: stripStageDirections runs per speak() AND per rehearsal
  // quiet-sample plausibility check.
  static final _parenRe = RegExp(r'\([^)]*\)');
  static final _bracketRe = RegExp(r'\[[^\]]*\]');
  static final _unclosedRe = RegExp(r'[(\[][^)\]]*$');
  static final _wsRe = RegExp(r'\s+');
  // Not ';'. Every clip carries ~0.3 s of silence before the voice and
  // ~0.7 s after it, so a chunk boundary is heard as a pause of a second or
  // more. A semicolon inside a clip is ~0.4 s. Splitting there made
  // "…more rich; their perfume lost" stop for three times that (field,
  // build 170; measured from the clips generated on the phone). An over-long
  // chunk is still split at ,;: further down.
  static final _sentenceSplitRe = RegExp(r'(?<=[.!?])\s+');

  static String stripStageDirections(String text) {
    var t = text.replaceAll(_parenRe, ' '); // (closed)
    t = t.replaceAll(_bracketRe, ' '); // [closed]
    // Unclosed direction running to end of the line — OCR'd scripts routinely
    // drop the closing ')' / ']' (the direction wraps to the next line), e.g.
    // "Nothing would delight me more. (MRS. GARDINER and ELIZABETH turn to…".
    t = t.replaceAll(_unclosedRe, ' ');
    return t.replaceAll(_wsRe, ' ').trim();
  }

  /// Split text into chunks at sentence boundaries for Kokoro's 510 token limit.
  /// Each chunk should be under ~300 characters to stay safely within the limit.
  /// Expand spoken abbreviations before any sentence handling.
  ///
  /// "Mr. Bennet" carries a period that BOTH sentence splitters — ours below
  /// and Kokoro's internal one — read as end-of-sentence, producing an
  /// audible pause after every "Mr."/"Mrs." (and our splitter even peeled
  /// "Mr." off as its own one-word chunk, multiplying per-chunk playback
  /// gaps: the "slow playthrough" complaint). Expanding to the full word
  /// removes the false boundary at every layer and pins the pronunciation.
  static final _abbrevRe = RegExp(
    r'\b(Mr|Mrs|Ms|Dr|Prof|Rev|Capt|Col|Lt|Sgt|Jr|Sr|St)\.',
  );

  static String expandAbbreviations(String text) {
    const expansions = {
      'Mr': 'Mister',
      'Mrs': 'Missus',
      'Ms': 'Miz',
      'Dr': 'Doctor',
      'Prof': 'Professor',
      'Rev': 'Reverend',
      'Capt': 'Captain',
      'Col': 'Colonel',
      'Lt': 'Lieutenant',
      'Sgt': 'Sergeant',
      'Jr': 'Junior',
      'Sr': 'Senior',
      'St':
          'Saint', // dialogue "St. James" — street addresses are rare in scripts
    };
    return text.replaceAllMapped(
      // Word-boundary + period, case as written (titles are capitalized in
      // scripts; leave lowercase "st." etc alone rather than guess).
      // Compiled once — this runs per speak().
      _abbrevRe,
      (m) => expansions[m[1]]!,
    );
  }

  /// Test hook: the chunking test used to verify a hand-copied replica of
  /// this algorithm, which caught nothing when the real one changed.
  @visibleForTesting
  static List<String> splitTextForKokoroTest(String text) =>
      _splitTextForKokoro(text);

  static List<String> _splitTextForKokoro(String text) {
    // Synthesis is ~real-time on Android phones, so time-to-first-audio is
    // set by the FIRST chunk's length: peel off the opening sentence of any
    // multi-sentence line so playback starts after ~one sentence of synthesis
    // while the rest generates during playback. (Cross-sentence prosody loss
    // is negligible — sherpa synthesizes per sentence internally anyway.)
    final sentences = text.split(_sentenceSplitRe);
    if (text.length <= 120 || sentences.length < 2) {
      if (text.length <= 300) return [text];
    }

    final chunks = <String>[];
    var current = '';

    for (final sentence in sentences) {
      if (current.isEmpty) {
        current = sentence;
      } else if (chunks.isEmpty && text.length > 120) {
        // First chunk = first sentence alone (fast start).
        chunks.add(current);
        current = sentence;
      } else if (current.length + sentence.length + 1 <= 300) {
        current = '$current $sentence';
      } else {
        chunks.add(current);
        current = sentence;
      }
    }
    if (current.isNotEmpty) chunks.add(current);

    // If any chunk is still too long, split at comma/clause boundaries
    final result = <String>[];
    for (final chunk in chunks) {
      if (chunk.length <= 300) {
        result.add(chunk);
      } else {
        final parts = chunk.split(RegExp(r'(?<=[,;:])\s+'));
        var sub = '';
        for (final part in parts) {
          if (sub.isEmpty) {
            sub = part;
          } else if (sub.length + part.length + 1 <= 300) {
            sub = '$sub $part';
          } else {
            result.add(sub);
            sub = part;
          }
        }
        if (sub.isNotEmpty) result.add(sub);
      }
    }

    // Final safety: force-split any chunk still over 300 chars at word boundaries.
    // This catches text with no punctuation at all (monologues, run-on sentences).
    final safe = <String>[];
    for (final chunk in result) {
      if (chunk.length <= 300) {
        safe.add(chunk);
      } else {
        final words = chunk.split(' ');
        var sub = '';
        for (final word in words) {
          if (sub.isEmpty) {
            sub = word;
          } else if (sub.length + word.length + 1 <= 300) {
            sub = '$sub $word';
          } else {
            if (sub.isNotEmpty) safe.add(sub);
            sub = word;
          }
        }
        if (sub.isNotEmpty) safe.add(sub);
      }
    }
    return safe.isEmpty ? [text] : safe;
  }

  /// Synthesize and play audio using on-device Kokoro MLX.
  /// Returns true if successful. Splits long text into chunks automatically.
  /// Synthesize one chunk with whichever Kokoro engine is loaded, returning
  /// the audio file path (null on failure). The single seam between the
  /// platform engines — playback, chunking, and prefetch above are shared.
  ///
  /// [urgent] marks audio the actor is waiting on right now (live speak, not
  /// prefetch): on the ONNX engine it cancels stale queued lines and aborts a
  /// superseded generation mid-synthesis.
  Future<String?> _synthesizeChunk(
    String text, {
    required String voice,
    required double speed,
    required String requestGroup,
    bool urgent = false,
    bool callerOwned = false,
  }) {
    if (KokoroOnnxService.speakerIdForVoice(voice) == null) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro: unknown voice ID rejected',
      );
      return Future<String?>.value(null);
    }
    if (_activeEngine == TtsEngine.kokoroOnnx) {
      return KokoroOnnxService.instance.synthesize(
        text,
        voice: voice,
        speed: speed,
        urgent: urgent,
      );
    }
    final deliveryEpoch = _deliveryEpoch;
    return _trackMlxDelivery(
      _channel.invokeMethod<String>('synthesize', {
        'text': text,
        'voice': voice,
        'speed': speed,
        'requestGroup': requestGroup,
        'urgent': urgent,
      }),
      deliveryEpoch,
      callerOwned: callerOwned,
    );
  }

  Future<String?> _trackMlxDelivery(
    Future<String?> synthesis,
    int deliveryEpoch, {
    bool callerOwned = false,
  }) async {
    final path = await synthesis;
    if (path == null || path.isEmpty) return path;
    if (callerOwned) {
      // Prefetched for a LATER line: stop() must not reclaim it. Released by
      // speak() after playback or by releasePreparedKokoro().
      _prefetchedMlxDeliveries.add(path);
      return path;
    }
    if (deliveryEpoch != _deliveryEpoch) {
      _ownedMlxDeliveries.add(path);
      await _releaseSynthesizedPath(path);
      return null;
    }
    _ownedMlxDeliveries.add(path);
    return path;
  }

  Future<bool> _releaseNativeDelivery(String path) async {
    try {
      await _channel.invokeMethod<bool>('releaseSynthesis', {'path': path});
      return true;
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro delivery release failed',
        e,
      );
      return false;
    }
  }

  Future<void> _releaseSynthesizedPath(String? path) async {
    if (path == null ||
        !(_ownedMlxDeliveries.contains(path) ||
            _prefetchedMlxDeliveries.contains(path))) {
      return;
    }
    if (await _releaseNativeDelivery(path)) {
      _ownedMlxDeliveries.remove(path);
      _prefetchedMlxDeliveries.remove(path);
    }
  }

  Future<void> _releaseAllMlxDeliveries() async {
    final paths = _ownedMlxDeliveries.toList(growable: false);
    await Future.wait(paths.map(_releaseSynthesizedPath));
  }

  /// Release prefetched MLX deliveries that a caller evicted without playing.
  ///
  /// In-flight futures are not cancelled: their delivery is released as soon
  /// as it arrives. ONNX paths are ignored because they are service-owned.
  Future<void> releasePreparedKokoro(
    List<Future<String?>> preparedChunks,
  ) async {
    await Future.wait(
      preparedChunks.map((future) async {
        try {
          await _releaseSynthesizedPath(await future);
        } catch (e) {
          DebugLogService.instance.logError(
            LogCategory.tts,
            'Kokoro prefetched delivery release failed',
            e,
          );
        }
      }),
    );
  }

  Future<bool> _speakWithKokoroMlx(
    String text, {
    String? character,
    List<Future<String?>>? precomputedChunks,
  }) async {
    final gen = _speakGen; // capture for stale-check after async gaps
    final requestGroup = 'speak-$gen';
    final voice = (character != null && _characterVoices.containsKey(character))
        ? _characterVoices[character]!
        : 'af_heart';

    // Use per-character speed if set, otherwise global speed
    final speed = (character != null && _characterSpeeds.containsKey(character))
        ? _characterSpeeds[character]!
        : _currentSpeed;

    final chunks = _splitTextForKokoro(text);
    if (chunks.length > 1) {
      DebugLogService.instance.log(
        LogCategory.tts,
        'Kokoro: splitting into ${chunks.length} chunks (text=${text.length} chars)',
      );
    }

    // Use prefetched chunk futures only when they line up with the split.
    final usePrecomputed =
        precomputedChunks != null && precomputedChunks.length == chunks.length;
    if (usePrecomputed) {
      DebugLogService.instance.log(
        LogCategory.tts,
        'Kokoro: using ${chunks.length} prefetched chunk future(s)',
      );
    } else if (precomputedChunks != null) {
      unawaited(releasePreparedKokoro(precomputedChunks));
    }

    String? activeDelivery;
    Future<String?>? nextOnDemand;
    var consumedPrecomputed = 0;
    try {
      // Streaming: chunk i+1 synthesizes while chunk i plays. For prefetched
      // lines the futures are already in the engine queue; for on-demand
      // lines we kick the next chunk before starting playback of this one.
      for (var i = 0; i < chunks.length; i++) {
        // Bail out if a newer speak() was called
        if (gen != _speakGen) {
          DebugLogService.instance.log(
            LogCategory.tts,
            'Kokoro chunk $i: gen stale ($gen != $_speakGen), discarding',
          );
          return true;
        }

        String? audioPath;
        if (usePrecomputed) {
          consumedPrecomputed = i + 1;
          audioPath = await precomputedChunks[i];
        } else {
          audioPath =
              await (nextOnDemand ??
                  _synthesizeChunk(
                    chunks[i],
                    voice: voice,
                    speed: speed,
                    requestGroup: requestGroup,
                    urgent: true,
                  ));
        }
        nextOnDemand = null;
        if ((audioPath == null || audioPath.isEmpty) && usePrecomputed) {
          // The prefetch of this chunk failed or was cancelled (urgent flush)
          // — synthesize it on demand rather than dropping the line.
          if (gen != _speakGen) return true;
          audioPath = await _synthesizeChunk(
            chunks[i],
            voice: voice,
            speed: speed,
            requestGroup: requestGroup,
            urgent: true,
          );
        }

        if (audioPath == null || audioPath.isEmpty) {
          DebugLogService.instance.logError(
            LogCategory.tts,
            'Kokoro returned null/empty audio path for chunk $i',
          );
          return false;
        }
        activeDelivery = audioPath;

        // Bail out if a newer speak() was called during synthesis
        if (gen != _speakGen) {
          DebugLogService.instance.log(
            LogCategory.tts,
            'Kokoro synthesis done but gen stale ($gen != $_speakGen), discarding chunk $i',
          );
          return true;
        }

        // Overlap: queue the next chunk's synthesis before this one plays.
        if (!usePrecomputed && i + 1 < chunks.length) {
          nextOnDemand = _synthesizeChunk(
            chunks[i + 1],
            voice: voice,
            speed: speed,
            requestGroup: requestGroup,
            urgent: true,
          );
        }

        if (i == 0 && Platform.isAndroid && _outputIsCold) {
          // The audio output is asleep: focus is requested and the route
          // opened microseconds before the first samples, and the hardware
          // swallows the start — the opening syllable of the first line went
          // missing. Give it silence to eat instead. Only on a cold start;
          // mid-rehearsal the output is already awake and this would just add
          // a pause before every line.
          final padded = await WavSilence.prepend(
            audioPath,
            p.join(await _tempDir(), 'tts_warmup.wav'),
          );
          if (padded != audioPath) {
            DebugLogService.instance.log(
              LogCategory.tts,
              'Kokoro: padded the first line with silence (cold output)',
            );
            audioPath = padded;
          }
        }

        if (chunks.length > 1) {
          // Each clip's own leading and trailing quiet would otherwise add
          // up to a second-long pause at every join inside a line.
          final last = i == chunks.length - 1;
          final pause = WavSilence.pauseAfter(chunks[i]);
          audioPath = await WavSilence.trimQuiet(
            audioPath,
            // One file per clip: the player may still hold the previous one.
            p.join(await _tempDir(), 'tts_join_$i.wav'),
            lead: i == 0 ? null : WavSilence.joinLead,
            trail: last ? null : pause - WavSilence.joinLead,
          );
        }

        // Stopped meanwhile? The file and the audio session then belong to
        // whatever came next.
        if (gen != _speakGen) return true;
        await _audioPlayer.stop();
        if (gen != _speakGen) return true;
        await _audioPlayer.setFilePath(audioPath);
        if (gen != _speakGen) return true;
        if (i == 0) {
          // STT leaves the shared iOS session in .record, in which just_audio
          // plays silently. Native synthesis no longer flips the session (it
          // used to, which broke live STT when rehearsal prefetched the next
          // line) — so the flip to .playback must happen here, at play time.
          await PlaybackSession.ensurePlayback();
          if (gen != _speakGen) return true;
          DebugLogService.instance.log(
            LogCategory.tts,
            'Kokoro playing audio (chunks=${chunks.length})',
          );
          // The pipelining anchor: this line's audio is about to play, so
          // upcoming lines can start synthesizing NOW (see onPlaybackStarted).
          onPlaybackStarted?.call();
        }

        // Set up completion listener BEFORE play() to avoid race condition.
        // play() returns when playback STARTS, not when it finishes.
        // Without this wait, multi-chunk lines overlap or fire completion
        // while audio is still playing, causing crashes.
        // A same-generation idle is the normal stop between chunks and must
        // not complete playback. Once superseded, idle means the newer speak
        // or stop has released the player, so finish this stale owner now.
        final chunkDone = _audioPlayer.processingStateStream.firstWhere(
          (s) =>
              s == ProcessingState.completed ||
              (s == ProcessingState.idle && gen != _speakGen),
        );

        await _audioPlayer.play();

        _lastPlaybackAt = DateTime.now();

        // Wait for this chunk to actually finish playing
        try {
          await chunkDone.timeout(const Duration(seconds: 60));
        } catch (e) {
          // A timed-out player may still hold the delivery. Stop it before
          // releasing native ownership; the generation check below decides
          // whether the caller was externally stopped.
          await _audioPlayer.stop();
          DebugLogService.instance.logError(
            LogCategory.tts,
            'Kokoro chunk playback timed out',
            e,
          );
        }

        await _releaseSynthesizedPath(activeDelivery);
        activeDelivery = null;

        // Check gen again after playback
        if (gen != _speakGen) {
          DebugLogService.instance.log(
            LogCategory.tts,
            'Kokoro chunk $i finished but gen stale, bailing',
          );
          return true;
        }
      }

      // All chunks played and finished — fire completion only if still active
      if (gen == _speakGen) {
        _fireCompletion('kokoroPlay');
      } else {
        DebugLogService.instance.log(
          LogCategory.tts,
          'Kokoro play done but gen stale ($gen != $_speakGen), completion skipped',
        );
      }
      return true;
    } on PlatformException catch (e) {
      // If the error is a cancellation (newer request superseded), don't fall
      // back to system TTS — the line was already skipped.
      if (e.message != null && e.message!.contains('cancelled')) {
        DebugLogService.instance.log(
          LogCategory.tts,
          'Kokoro synthesis cancelled (gen=$gen, current=$_speakGen)',
        );
        return true;
      }
      if (e.message != null && e.message!.contains('backgrounded')) {
        // Expected while the app is in the background: GPU synthesis would be
        // killed by iOS, so this line uses the system voice instead. Kokoro
        // resumes automatically once the app is foregrounded.
        DebugLogService.instance.log(
          LogCategory.tts,
          'Kokoro unavailable in background — using system voice for this line',
        );
        return false;
      }
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro synthesis failed',
        e,
      );
      return false;
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro playback failed',
        e,
      );
      return false;
    } finally {
      await _releaseSynthesizedPath(activeDelivery);
      final queued = nextOnDemand;
      if (queued != null) {
        unawaited(releasePreparedKokoro([queued]));
      }
      if (usePrecomputed && consumedPrecomputed < precomputedChunks.length) {
        unawaited(
          releasePreparedKokoro(precomputedChunks.sublist(consumedPrecomputed)),
        );
      }
    }
  }

  /// Pre-synthesize Kokoro audio for [text] WITHOUT playing it, so a later
  /// [speak] call (passed the returned futures via `precomputedChunks`)
  /// starts as soon as the FIRST chunk is ready — long lines used to wait for
  /// every chunk before any audio played (measured: 15 s of silence on a
  /// 416-char line). Mirrors [_speakWithKokoroMlx]'s voice/speed/chunking
  /// logic but does NOT touch _speakGen / _isSpeaking / completion.
  /// Best-effort: null if Kokoro isn't loaded; individual futures resolve
  /// null when a chunk fails or its synthesis was cancelled.
  List<Future<String?>>? prepareKokoro(String text, {String? character}) {
    if (!_kokoroLoaded) return null;
    // Strip + expand identically to [speak] so the chunk counts (and thus
    // the precomputedChunks) line up.
    text = expandAbbreviations(stripStageDirections(text));
    if (text.isEmpty) return null;

    final voice = (character != null && _characterVoices.containsKey(character))
        ? _characterVoices[character]!
        : 'af_heart';
    final speed = (character != null && _characterSpeeds.containsKey(character))
        ? _characterSpeeds[character]!
        : _currentSpeed;

    final chunks = _splitTextForKokoro(text);
    final requestGroup = 'prefetch-${_nextSynthesisGroup++}';
    final futures = [
      for (final chunk in chunks)
        _synthesizeChunk(
          chunk,
          voice: voice,
          speed: speed,
          requestGroup: requestGroup,
          callerOwned: true,
        ).catchError((Object e) {
          DebugLogService.instance.logError(
            LogCategory.tts,
            'Kokoro prefetch chunk failed',
            e,
          );
          return null;
        }),
    ];
    unawaited(
      Future.wait(futures).then((paths) {
        if (paths.every((p) => p != null)) {
          DebugLogService.instance.log(
            LogCategory.tts,
            'Kokoro prefetch ready (${paths.length} chunk(s))',
          );
        }
      }),
    );
    return futures;
  }

  double _currentSpeed = 1.0;

  /// Fire the completion handler exactly once per speak() call.
  /// Prevents stale/duplicate completion events from advancing the rehearsal.
  void _fireCompletion(String source) {
    if (_isSpeaking) {
      _isSpeaking = false;
      _currentTrace?.stop();
      _currentTrace = null;
      DebugLogService.instance.log(
        LogCategory.tts,
        'Completion fired (source=$source)',
      );
      _completionHandler?.call();
    } else {
      DebugLogService.instance.log(
        LogCategory.tts,
        'Completion IGNORED (source=$source, not speaking)',
      );
    }
  }

  /// Stop current speech. Does NOT fire the completion handler.
  /// [reason] logged for diagnostics (e.g. 'advanceLine', 'dispose').
  Future<void> stop({String reason = 'unknown'}) async {
    _speakGen++; // Invalidate any in-flight speak() call
    _deliveryEpoch++; // Late native results release themselves instead of escaping.
    DebugLogService.instance.log(
      LogCategory.tts,
      'stop() called (gen=$_speakGen, wasSpeaking=$_isSpeaking, reason=$reason)',
    );
    _isSpeaking = false; // Prevent stop() from triggering completion
    _usingSystemTts = false; // Prevent stale system TTS completion
    await _audioPlayer.stop();
    await _systemTts.stop();
    await _releaseAllMlxDeliveries();
  }

  /// Release audio resources so STT can acquire the microphone.
  /// Does NOT affect the gen counter or fire completions.
  /// Call this before starting STT after TTS playback.
  Future<void> releaseAudioSession() async {
    await _audioPlayer.stop();
  }

  /// Set playback speed (0.0 to 1.0, where 0.5 is normal for system TTS).
  Future<void> setRate(double rate) async {
    // For Kokoro MLX, speed is 0.5–2.0 where 1.0 is normal.
    // The caller passes rate as system-TTS scale (0.0–1.0, 0.5 = normal).
    // Convert: system 0.5 → Kokoro 1.0
    _currentSpeed = (rate / 0.5).clamp(0.5, 2.0);
    await _systemTts.setSpeechRate(rate);
  }

  /// Listen for TTS completion events.
  void setCompletionHandler(Function handler) {
    _completionHandler = handler;
    // Don't override system TTS handler — init() already routes it through
    // _fireCompletion which provides the _isSpeaking guard.
  }

  /// Stop calling back a screen that is closing. A newer screen may have put
  /// its own handlers here already; those stay.
  void removeHandlers({
    required Function completion,
    required void Function() playbackStarted,
  }) {
    if (_completionHandler == completion) _completionHandler = null;
    if (onPlaybackStarted == playbackStarted) onPlaybackStarted = null;
  }

  /// Unload the Kokoro model from memory (keeps the files on disk). Falls back
  /// to system TTS until [tryLoadKokoro] loads it again.
  ///
  /// [reloadOnDemand] is for freeing memory while the voice is still wanted:
  /// the next [init] or [speak] loads it again.
  Future<void> unloadKokoro({bool reloadOnDemand = false}) async {
    if (!reloadOnDemand) {
      _reloadOnDemand = false;
      // Its files are about to go: do not let a load finish after this.
      await _loading;
    }
    final running = _unloading;
    if (running != null) return running;
    if (!_kokoroLoaded) return;
    final engine = _activeEngine;
    // Before the await, so nothing new is sent to an engine on its way out.
    _setKokoroLoaded(false);
    _activeEngine = TtsEngine.system;
    _reloadOnDemand = reloadOnDemand;
    final unloading = _unloadEngine(engine);
    _unloading = unloading;
    try {
      await unloading;
    } finally {
      _unloading = null;
    }
  }

  Future<void> _unloadEngine(TtsEngine engine) async {
    try {
      if (engine == TtsEngine.kokoroOnnx) {
        await KokoroOnnxService.instance.stop();
      } else {
        await _channel.invokeMethod('unloadModel');
      }
      DebugLogService.instance.log(LogCategory.tts, 'Kokoro unloaded');
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.tts,
        'Kokoro unload failed',
        e,
      );
    }
  }

  /// Delete the on-device Kokoro model to free storage.
  Future<void> deleteModel() async {
    try {
      _reloadOnDemand = false;
      _setKokoroLoaded(false);
      _activeEngine = TtsEngine.system;
    } catch (e) {
      debugPrint('Kokoro MLX: delete failed: $e');
    }
  }

  /// Debug info for diagnostics screen.
  Future<Map<String, String>> getDebugInfo() async {
    return {
      'initialized': _initialized.toString(),
      'activeEngine': _activeEngine.name,
      'kokoroLoaded': _kokoroLoaded.toString(),
    };
  }

  /// Clean up resources.
  void dispose() {
    _playerStateSub?.cancel();
    _audioPlayer.dispose();
  }
}
