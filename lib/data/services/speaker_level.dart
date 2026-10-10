/// Decides whether the microphone is hearing the actor or a pause, relative
/// to how loudly THIS actor is speaking.
///
/// The level was compared with a fixed 0.02 (about -34 dBFS). An actor who
/// speaks quietly, or holds the phone at arm's length, talks AT that level:
/// in a field recording (build 169, 2026-10-10) only 38% of a 25-second
/// speech registered above it, a 2.8-second stretch of continuous speech
/// read as "silent", and the line was advanced out from under the actor
/// mid-word. So once the recognizer has proved there is speech, "quiet"
/// means well below this utterance's own peak.
///
/// It only ever LOWERS the bar, and never below [floor]: a speaker loud
/// enough for the fixed level behaves exactly as before, and before any
/// recognition result the fixed level still applies (a breath or room noise
/// must not count as the start of speech).
class SpeakerLevel {
  /// The fixed level, and the most "quiet" can ever mean.
  static const double ceiling = 0.02;

  /// The least "quiet" can mean: below this is the room, not a voice.
  static const double floor = 0.006;

  /// A pause is this fraction of the utterance's peak level, or less.
  static const double ratio = 0.35;

  double _smoothed = 0;
  double _peak = 0;
  bool _speechProven = false;

  /// Smoothed input level (0..1).
  double get smoothed => _smoothed;

  /// Start a new utterance.
  void reset() {
    _smoothed = 0;
    _peak = 0;
    _speechProven = false;
  }

  /// Feed one raw level sample; returns the smoothed level.
  double add(double level) {
    // 1-pole low-pass: responsive but non-strobing for UI.
    _smoothed = 0.7 * _smoothed + 0.3 * level;
    if (_smoothed > _peak) _peak = _smoothed;
    return _smoothed;
  }

  /// The recognizer produced words for this utterance: what the mic has been
  /// hearing is speech, so its peak is a fair measure of this speaker.
  void speechRecognized() => _speechProven = true;

  /// The level below which the mic counts as silent right now.
  double get silenceLevel =>
      _speechProven ? (_peak * ratio).clamp(floor, ceiling) : ceiling;

  bool get isQuiet => _smoothed < silenceLevel;
}
