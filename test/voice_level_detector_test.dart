// What counts as the actor speaking. Levels are RMS per 100 ms, as Android
// sends them.
import 'dart:math';

import 'package:castcircle/data/services/voice_level_detector.dart';
import 'package:flutter_test/flutter_test.dart';

/// Speech: syllables around [loudness], with a dip to the room between words.
Iterable<double> speech(double loudness, double room, {int tenths = 40}) sync* {
  final random = Random(1);
  for (var i = 0; i < tenths; i++) {
    yield i % 5 == 4
        ? room * 1.2
        : loudness * (0.7 + 0.6 * random.nextDouble());
  }
}

Iterable<double> room(double level, {int tenths = 20}) sync* {
  final random = Random(2);
  for (var i = 0; i < tenths; i++) {
    yield level * (0.8 + 0.4 * random.nextDouble());
  }
}

void main() {
  late VoiceLevelDetector detector;
  setUp(() => detector = VoiceLevelDetector()..startLine(adaptive: true));

  void feed(Iterable<double> levels) => levels.forEach(detector.add);

  /// Samples of [levels] until the line counts as finished, or null.
  int? endsAfter(Iterable<double> levels) {
    var count = 0;
    for (final level in levels) {
      detector.add(level);
      count++;
      if (!detector.hearsVoice && detector.heardVoice) return count;
    }
    return null;
  }

  test('a quiet speaker in a quiet room is heard to the end', () {
    feed(room(0.0015, tenths: 5));
    expect(detector.heardVoice, isFalse);
    feed(speech(0.012, 0.0015));
    expect(detector.heardVoice, isTrue);
    expect(endsAfter(room(0.0015)), lessThan(8));
  });

  for (final noise in [0.008, 0.012, 0.016]) {
    test('the end is heard over a room at $noise', () {
      feed(speech(0.08, noise));
      expect(endsAfter(room(noise)), lessThan(12));
    });

    test('a room at $noise is not taken for a finished line', () {
      // Nobody has spoken; the first line is where the room is learned.
      expect(endsAfter(room(noise, tenths: 150)), isNull);
      detector.startLine(adaptive: true);
      feed(room(noise));
      expect(detector.hearsVoice, isFalse, reason: 'known by now');
      expect(detector.heardVoice, isFalse);
    });
  }

  test('a pause between words does not end a long quiet speech early', () {
    var longest = 0;
    var run = 0;
    for (final level in speech(0.014, 0.002, tenths: 300)) {
      detector.add(level);
      run = detector.hearsVoice ? 0 : run + 1;
      longest = max(longest, run);
    }
    expect(longest, lessThan(4), reason: '100 ms steps; a line ends at 500 ms');
  });

  test('on iPhone the threshold stays as it was', () {
    detector.startLine(adaptive: false);
    for (var i = 0; i < 30; i++) {
      detector.add(0.019);
    }
    expect(detector.heardVoice, isFalse);
    for (var i = 0; i < 30; i++) {
      detector.add(0.021);
    }
    expect(detector.hearsVoice, isTrue);
  });
}
