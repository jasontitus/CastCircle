// The dialect set for single characters, through the real screen and
// TtsService. One test, as in rehearsal_prefetch_test.dart.
import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  testWidgets('a dialect belongs to its character only', (tester) async {
    final app = (await tester.runAsync(
      () => RehearsalHarness.create(
        preferences: {
          'character_locales_production': jsonEncode({
            'HAMLET': 'en-GB',
            'OPHELIA': 'en-GB',
          }),
        },
      ),
    ))!;
    final voices = <String, String>{};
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
                voices[text] = call.arguments['voice'] as String;
                return (File('${app.root.path}/${voices.length}.wav')
                      ..writeAsBytesSync(Uint8List(64)))
                    .path;
            }
            return null;
          },
        );
    await tester.runAsync(TtsService.instance.tryLoadKokoro);

    await app.open(
      tester,
      scriptOf([
        scriptLine(0, 'HAMLET', 'Who is there?'),
        scriptLine(1, 'GHOST', 'Mark me.'),
        scriptLine(2, 'OPHELIA', 'My lord.'),
      ]),
      character: 'HAMLET',
      mode: RehearsalMode.readthrough,
    );
    await app.settle(tester, const Duration(seconds: 5));

    expect(app.state, RehearsalState.sceneComplete);
    expect(voices['Who is there?'], startsWith('b'));
    expect(voices['Mark me.'], startsWith('a'), reason: 'American production');
    expect(voices['My lord.'], startsWith('b'));
    expect(voices.values.toSet(), hasLength(3));
    await app.close(tester);
  });
}
