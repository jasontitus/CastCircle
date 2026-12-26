// How fast the voices speak in a rehearsal, through the real screen and
// TtsService. One test, as in rehearsal_prefetch_test.dart.
import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  testWidgets('each character keeps its own speed', (tester) async {
    final app = (await tester.runAsync(
      () => RehearsalHarness.create(
        preferences: {
          'voice_preset_production': 'shakespearean', // 0.8
          'voice_overrides_production': jsonEncode({
            'version': 1,
            'overrides': {
              'GHOST': {
                'characterName': 'GHOST',
                'voiceId': 'bm_george',
                'speed': 0.6,
              },
            },
          }),
        },
      ),
    ))!;
    final speeds = <String, double>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.lineguide/kokoro_mlx'),
          (call) async {
            switch (call.method) {
              case 'getModelStatus':
                return {'downloaded': true, 'loaded': true};
              case 'loadModel':
                return true;
              case 'synthesize':
                final text = call.arguments['text'] as String;
                speeds[text] = call.arguments['speed'] as double;
                return (File('${app.root.path}/${speeds.length}.wav')
                      ..writeAsBytesSync(Uint8List(64)))
                    .path;
            }
            return null;
          },
        );
    await tester.runAsync(TtsService.instance.tryLoadKokoro);
    app.read(playbackSpeedProvider.notifier).state = 1.5;

    await app.open(
      tester,
      scriptOf([
        scriptLine(0, 'HAMLET', 'Who is there?'),
        scriptLine(1, 'GHOST', 'Mark me.'),
        scriptLine(2, 'HAMLET', 'I will.'),
        scriptLine(3, 'GHOST', 'My hour is almost come.'),
      ]),
      mode: RehearsalMode.readthrough,
    );
    await app.settle(tester, const Duration(seconds: 6));

    expect(app.state, RehearsalState.sceneComplete);
    expect(speeds, {
      'Who is there?': closeTo(1.2, 0.001),
      'Mark me.': closeTo(0.9, 0.001),
      'I will.': closeTo(1.2, 0.001),
      'My hour is almost come.': closeTo(0.9, 0.001),
    });
    await app.close(tester);
  });
}
