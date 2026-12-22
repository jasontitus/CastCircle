import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'debug_log_service.dart';
import 'live_asr_service.dart';
import 'tts_service.dart';

/// Gives memory back when the system asks for it.
///
/// The page-reading models always go. The voice and speech models go too,
/// unless a rehearsal is on screen, and come back by themselves the next time
/// they are needed (see [TtsService.unloadKokoro]).
class MemoryPressureService with WidgetsBindingObserver {
  MemoryPressureService._() : _isAndroid = Platform.isAndroid;
  static final instance = MemoryPressureService._();

  @visibleForTesting
  MemoryPressureService.forTesting({required bool isAndroid})
    : _isAndroid = isAndroid;

  /// How long an Android app must stay in the background before its speech
  /// models are unloaded.
  static const backgroundGrace = Duration(minutes: 2);

  static const _ocrChannel = MethodChannel('com.lineguide/paddle_ocr');

  final bool _isAndroid;

  /// Rehearsal screens alive now. A set, because the next one starts before
  /// the previous one is disposed.
  final Set<Object> _rehearsals = {};
  Timer? _backgroundTimer;

  void install() => WidgetsBinding.instance.addObserver(this);

  void rehearsalStarted(Object owner) => _rehearsals.add(owner);
  void rehearsalEnded(Object owner) => _rehearsals.remove(owner);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _backgroundTimer?.cancel();
      _backgroundTimer = null;
    }
  }

  @override
  void didHaveMemoryPressure() {
    DebugLogService.instance.log(LogCategory.memory, 'Memory pressure');
    unawaited(_releaseOcrModels());

    // Android reports pressure every time the app leaves the screen, however
    // much memory is free. Unloading then would cost several seconds after
    // each glance at another app, so there it has to stay away for a while.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final inBackground =
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.paused;
    if (_isAndroid && inBackground) {
      _backgroundTimer ??= Timer(backgroundGrace, () {
        _backgroundTimer = null;
        _releaseSpeechModels();
      });
      return;
    }
    _releaseSpeechModels();
  }

  void _releaseSpeechModels() {
    if (_rehearsals.isNotEmpty) return;
    unawaited(TtsService.instance.unloadKokoro(reloadOnDemand: true));
    unawaited(LiveAsrService.instance.stop());
  }

  Future<void> _releaseOcrModels() async {
    try {
      await _ocrChannel.invokeMethod<void>('releaseModels');
    } on MissingPluginException {
      // No page-reading plugin on this platform.
    } on PlatformException catch (e) {
      DebugLogService.instance.logError(
        LogCategory.memory,
        'Could not release the page-reading models',
        e,
      );
    }
  }
}
