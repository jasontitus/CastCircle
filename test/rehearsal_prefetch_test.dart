// Voices prepared ahead of time, through the real screen and TtsService. The
// fake native engine writes one file per line and deletes it on release.
import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_just_audio.dart';
import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  late RehearsalHarness app;
  late Directory voices;
  final made = <String>[];

  setUp(() async {
    app = await RehearsalHarness.create();
    voices = Directory('${app.root.path}/voices')..createSync();
    made.clear();
    var n = 0;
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
                made.add(call.arguments['text'] as String);
                final file = File('${voices.path}/${n++}.wav')
                  ..writeAsBytesSync(Uint8List(64));
                return file.path;
              case 'releaseSynthesis':
                final file = File(call.arguments['path'] as String);
                if (file.existsSync()) file.deleteSync();
                return true;
            }
            return null;
          },
        );
    await TtsService.instance.tryLoadKokoro();
  });
  tearDown(() => FakeAudioPlayer.length = const Duration(milliseconds: 150));

  final script = scriptOf([
    for (var i = 0; i < 12; i++) scriptLine(i, 'BERNARDO', 'Line number $i.'),
  ]);

  // One test, because the service and its player live as long as the app does:
  // a second testWidgets has another fake clock, on which that player hangs.
  testWidgets('prepared voices are used once and never left behind', (
    tester,
  ) async {
    final file = File('${app.root.path}/castmate.wav')
      ..writeAsBytesSync(List.filled(64, 0));
    app.container.read(recordingsProvider.notifier).loadFromMap({
      script.lines[1].id: Recording(
        id: 'r',
        scriptLineId: script.lines[1].id,
        character: 'BERNARDO',
        localPath: file.path,
        durationMs: 1000,
        recordedAt: DateTime(2026),
      ),
    });
    final synthesized = [
      for (final line in script.lines)
        if (line.id != script.lines[1].id) line.text,
    ];

    // Straight through.
    await app.open(tester, script, mode: RehearsalMode.readthrough);
    await app.settle(tester, const Duration(seconds: 16));
    expect(app.state, RehearsalState.sceneComplete);
    expect(made, synthesized, reason: 'each line is made once');
    expect(app.spoken, isEmpty, reason: 'never the system voice');
    expect(voices.listSync(), isEmpty);

    // Again, jumping about (F1).
    FakeAudioPlayer.length = const Duration(seconds: 30);
    made.clear();
    await tester.ensureVisible(find.text('Listen again'));
    await app.tap(tester, 'Listen again');
    await app.settle(tester);
    expect(app.lineIndex, 0);
    // The line being played and the four after it.
    expect(voices.listSync().length, inInclusiveRange(2, 5));

    // Line 1 is a recording; voices are prepared while it plays (F3).
    await app.tap(tester, 'Next');
    await app.settle(tester);
    expect(FakeAudioPlayer.played.last, file.path);
    expect(made, contains(script.lines[5].text));

    for (var i = 1; i < 8; i++) {
      await app.tap(tester, 'Next');
      await app.settle(tester, const Duration(milliseconds: 400));
      expect(voices.listSync().length, lessThanOrEqualTo(5), reason: 'at $i');
    }
    expect(app.lineIndex, 8);
    await app.tap(tester, 'Restart');
    await app.settle(tester);
    expect(app.lineIndex, 0);
    expect(voices.listSync().length, inInclusiveRange(2, 5));

    // Leaving gives everything back.
    await tester.pumpWidget(const SizedBox());
    await app.settle(tester);
    expect(voices.listSync(), isEmpty);
    await app.close(tester);
  });
}
