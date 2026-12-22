import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:castcircle/data/services/playback_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('calls and lost headphones are reported, ducking is not', () async {
    final interruptions = StreamController<AudioInterruptionEvent>(sync: true);
    final noisy = StreamController<void>(sync: true);
    final log = <String>[];
    final listener = AndroidAudioInterruptions.fromStreams(
      interruptions: interruptions.stream,
      becomingNoisy: noisy.stream,
      onInterrupted: () => log.add('interrupted'),
      onRouteLost: () => log.add('route lost'),
    );

    interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.duck));
    interruptions.add(
      AudioInterruptionEvent(false, AudioInterruptionType.duck),
    );
    expect(log, isEmpty);

    interruptions.add(
      AudioInterruptionEvent(true, AudioInterruptionType.pause),
    );
    interruptions.add(
      AudioInterruptionEvent(false, AudioInterruptionType.pause),
    );
    interruptions.add(
      AudioInterruptionEvent(true, AudioInterruptionType.unknown),
    );
    noisy.add(null);
    expect(log, ['interrupted', 'interrupted', 'route lost']);

    await listener.cancel();
    noisy.add(null);
    expect(log, hasLength(3));
  });
}
