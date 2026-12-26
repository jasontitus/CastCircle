import 'package:castcircle/data/services/speaker_level.dart';
import 'package:flutter_test/flutter_test.dart';

/// Mic level (RMS per 100 ms) of a real rehearsal take: build 169,
/// 2026-10-10, a 509-character speech read continuously at a quiet level.
/// The app advanced the line 25.6 s in, mid-word, at a 74% match.
const _quietSpeechCutOff = <double>[
  0.0129,
  0.0025,
  0.0022,
  0.0022,
  0.0161,
  0.0142,
  0.0271,
  0.0257,
  0.0229,
  0.0318,
  0.0237,
  0.0156,
  0.0108,
  0.0095,
  0.0038,
  0.0025,
  0.0024,
  0.0027,
  0.0027,
  0.0026,
  0.0026,
  0.0023,
  0.0262,
  0.0359,
  0.0299,
  0.0257,
  0.0119,
  0.0307,
  0.0406,
  0.0254,
  0.0217,
  0.0113,
  0.0502,
  0.0320,
  0.0233,
  0.0152,
  0.0303,
  0.0133,
  0.0089,
  0.0082,
  0.0081,
  0.0040,
  0.0027,
  0.0028,
  0.0031,
  0.0027,
  0.0212,
  0.0299,
  0.0263,
  0.0337,
  0.0291,
  0.0259,
  0.0326,
  0.0124,
  0.0187,
  0.0124,
  0.0173,
  0.0104,
  0.0090,
  0.0144,
  0.0080,
  0.0118,
  0.0132,
  0.0036,
  0.0029,
  0.0026,
  0.0030,
  0.0028,
  0.0027,
  0.0027,
  0.0232,
  0.0142,
  0.0324,
  0.0223,
  0.0274,
  0.0099,
  0.0118,
  0.0121,
  0.0081,
  0.0154,
  0.0311,
  0.0255,
  0.0370,
  0.0281,
  0.0328,
  0.0223,
  0.0214,
  0.0314,
  0.0088,
  0.0167,
  0.0290,
  0.0315,
  0.0254,
  0.0157,
  0.0257,
  0.0181,
  0.0318,
  0.0161,
  0.0250,
  0.0219,
  0.0306,
  0.0359,
  0.0373,
  0.0299,
  0.0272,
  0.0202,
  0.0197,
  0.0125,
  0.0135,
  0.0228,
  0.0094,
  0.0063,
  0.0039,
  0.0028,
  0.0026,
  0.0027,
  0.0026,
  0.0028,
  0.0029,
  0.0158,
  0.0235,
  0.0279,
  0.0096,
  0.0189,
  0.0234,
  0.0191,
  0.0125,
  0.0133,
  0.0146,
  0.0197,
  0.0140,
  0.0105,
  0.0228,
  0.0321,
  0.0191,
  0.0154,
  0.0194,
  0.0146,
  0.0120,
  0.0079,
  0.0073,
  0.0219,
  0.0412,
  0.0273,
  0.0217,
  0.0194,
  0.0187,
  0.0209,
  0.0189,
  0.0279,
  0.0197,
  0.0208,
  0.0070,
  0.0190,
  0.0149,
  0.0033,
  0.0177,
  0.0250,
  0.0201,
  0.0053,
  0.0204,
  0.0216,
  0.0089,
  0.0108,
  0.0161,
  0.0269,
  0.0159,
  0.0184,
  0.0139,
  0.0092,
  0.0035,
  0.0085,
  0.0084,
  0.0035,
  0.0027,
  0.0029,
  0.0030,
  0.0172,
  0.0345,
  0.0163,
  0.0314,
  0.0426,
  0.0227,
  0.0148,
  0.0271,
  0.0209,
  0.0276,
  0.0205,
  0.0332,
  0.0230,
  0.0215,
  0.0267,
  0.0307,
  0.0112,
  0.0181,
  0.0100,
  0.0193,
  0.0366,
  0.0327,
  0.0131,
  0.0131,
  0.0109,
  0.0029,
  0.0107,
  0.0120,
  0.0087,
  0.0046,
  0.0029,
  0.0029,
  0.0036,
  0.0033,
  0.0054,
  0.0035,
  0.0351,
  0.0253,
  0.0200,
  0.0157,
  0.0298,
  0.0219,
  0.0201,
  0.0177,
  0.0475,
  0.0454,
  0.0216,
  0.0261,
  0.0136,
  0.0169,
  0.0150,
  0.0119,
  0.0311,
  0.0109,
  0.0119,
  0.0252,
  0.0158,
  0.0108,
  0.0126,
  0.0205,
  0.0064,
  0.0073,
  0.0199,
  0.0052,
  0.0170,
  0.0077,
  0.0147,
  0.0079,
  0.0075,
  0.0034,
  0.0030,
  0.0038,
  0.0031,
  0.0028,
  0.0296,
  0.0251,
  0.0226,
  0.0172,
];

/// The same actor, same session: two words, then seven seconds of saying
/// nothing. A real pause, which must still read as one.
const _wordsThenSilence = <double>[
  0.0124,
  0.0026,
  0.0023,
  0.0022,
  0.0024,
  0.0022,
  0.0025,
  0.0021,
  0.0022,
  0.0023,
  0.0025,
  0.0068,
  0.0079,
  0.0048,
  0.0268,
  0.0083,
  0.0257,
  0.0212,
  0.0033,
  0.0037,
  0.0039,
  0.0029,
  0.0197,
  0.0297,
  0.0417,
  0.0327,
  0.0282,
  0.0201,
  0.0163,
  0.0069,
  0.0027,
  0.0028,
  0.0031,
  0.0030,
  0.0028,
  0.0027,
  0.0029,
  0.0033,
  0.0035,
  0.0055,
  0.0051,
  0.0032,
  0.0048,
  0.0038,
  0.0033,
  0.0029,
  0.0039,
  0.0031,
  0.0030,
  0.0029,
  0.0027,
  0.0032,
  0.0026,
  0.0027,
  0.0027,
  0.0026,
  0.0025,
  0.0033,
  0.0030,
  0.0027,
  0.0028,
  0.0026,
  0.0056,
  0.0030,
  0.0026,
  0.0025,
  0.0026,
  0.0037,
  0.0028,
  0.0028,
  0.0027,
  0.0027,
  0.0038,
  0.0028,
  0.0028,
  0.0046,
  0.0031,
  0.0034,
  0.0044,
  0.0028,
  0.0025,
  0.0035,
  0.0027,
  0.0028,
  0.0035,
  0.0031,
  0.0029,
  0.0029,
  0.0027,
  0.0028,
  0.0043,
  0.0030,
  0.0028,
  0.0026,
  0.0025,
  0.0030,
  0.0027,
  0.0030,
  0.0041,
  0.0031,
  0.0031,
];

/// Longest run of consecutive "quiet" samples, in seconds, ignoring the
/// first second (the actor has not started yet).
double _longestQuiet(
  List<double> levels, {
  required bool Function(SpeakerLevel level) quiet,
  double speechProvenAfterSeconds = 1.5,
}) {
  final tracker = SpeakerLevel();
  var longest = 0;
  var run = 0;
  for (var i = 0; i < levels.length; i++) {
    tracker.add(levels[i]);
    if (i / 10 >= speechProvenAfterSeconds) tracker.speechRecognized();
    if (i < 10) continue;
    run = quiet(tracker) ? run + 1 : 0;
    if (run > longest) longest = run;
  }
  return longest / 10;
}

void main() {
  // Once the match passes 70%, the line advances after 2.5 s of "quiet" when
  // its ending has not been heard (rehearsalAdvanceSilenceMs + 2000).
  const cutOffAfter = 2.5;

  test('the fixed level heard 2.5 s of silence inside continuous speech: '
      'the cut-off', () {
    final quietRun = _longestQuiet(
      _quietSpeechCutOff,
      quiet: (level) => level.smoothed < SpeakerLevel.ceiling,
    );
    expect(quietRun, greaterThanOrEqualTo(cutOffAfter));
  });

  test('judged against the speaker, the same speech never goes quiet for '
      'long enough to end the line', () {
    final quietRun = _longestQuiet(
      _quietSpeechCutOff,
      quiet: (level) => level.isQuiet,
    );
    expect(quietRun, lessThan(1.5));
  });

  test('a real pause is still a pause', () {
    final quietRun = _longestQuiet(
      _wordsThenSilence,
      quiet: (level) => level.isQuiet,
    );
    expect(quietRun, greaterThan(5));
  });

  test('before the recognizer has heard anything, the fixed level applies', () {
    final level = SpeakerLevel();
    for (var i = 0; i < 20; i++) {
      level.add(0.012); // a breath, or the room
    }
    expect(level.silenceLevel, SpeakerLevel.ceiling);
    expect(level.isQuiet, isTrue);
  });

  test('a normally loud speaker is judged exactly as before', () {
    final level = SpeakerLevel()..speechRecognized();
    for (var i = 0; i < 20; i++) {
      level.add(0.15);
    }
    expect(level.silenceLevel, SpeakerLevel.ceiling);
    for (var i = 0; i < 20; i++) {
      level.add(0.015); // trailing off, under the fixed level
    }
    expect(level.isQuiet, isTrue);
  });

  test('the bar never drops into room noise', () {
    final level = SpeakerLevel()..speechRecognized();
    for (var i = 0; i < 20; i++) {
      level.add(0.008); // barely audible
    }
    expect(level.silenceLevel, SpeakerLevel.floor);
  });

  test('reset starts a new utterance from the fixed level', () {
    final level = SpeakerLevel()..speechRecognized();
    level.add(0.04);
    level.reset();
    expect(level.smoothed, 0);
    expect(level.silenceLevel, SpeakerLevel.ceiling);
  });
}
