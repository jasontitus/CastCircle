import 'dart:math';

/// Decides from microphone levels (RMS, 0..1) whether someone is speaking.
///
/// iPhone levels come from a boosted signal, so one threshold fits all. The
/// Android capture has no automatic gain: a quiet speaker can stay below that
/// threshold for a whole line. There the threshold follows how loud the room
/// is, from low in a quiet room up to the iPhone one in a noisy room.
class VoiceLevelDetector {
  /// Fixed threshold, and the highest the adaptive one goes.
  static const highestThreshold = 0.02;

  // Tuned on simulated levels only. These five need checking on real phones.
  static const _lowestThreshold = 0.006;

  /// Speech is at least this many times louder than the room.
  static const _aboveRoom = 3.0;

  /// How far a line has to rise above the threshold, at its loudest, to count
  /// as spoken. Without it a hum right at the threshold is "speech" one moment
  /// and "finished" the next.
  static const _spokenMargin = 1.5;

  /// Below this share of the line's loudest moment, the actor has stopped.
  static const _belowPeak = 0.25;

  /// How fast the estimate of the room rises, per level event (100 ms). It
  /// doubles in about 3 s: long enough to survive a run of words, since every
  /// gap between them brings it straight back down.
  static const _roomRise = 1.0246;

  static const _quietestRoom = _lowestThreshold / _aboveRoom;

  bool _adaptive = false;
  double _level = 0;
  double _peak = 0;

  /// Kept from line to line; the room does not change with the script.
  double _room = _quietestRoom;

  /// The level, smoothed for display and for telling speech from clicks.
  double get level => _level;

  double get _threshold => _adaptive
      ? min(highestThreshold, max(_room * _aboveRoom, _peak * _belowPeak))
      : highestThreshold;

  /// Someone is speaking now.
  bool get hearsVoice => _level >= _threshold;

  /// Someone has spoken since [startLine]. Judged by what is known about the
  /// room by now, so a hum that started out looking like speech is not.
  bool get heardVoice =>
      _peak >=
      (_adaptive
          ? min(highestThreshold, _room * _aboveRoom * _spokenMargin)
          : highestThreshold);

  void startLine({required bool adaptive}) {
    _adaptive = adaptive;
    _level = 0;
    _peak = 0;
  }

  void add(double level) {
    _level = 0.7 * _level + 0.3 * level;
    _peak = max(_peak, _level);
    _room = min(level, _room * _roomRise).clamp(_quietestRoom, 1);
  }
}
