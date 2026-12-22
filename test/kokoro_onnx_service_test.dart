import 'dart:isolate';

import 'package:castcircle/data/services/kokoro_onnx_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the synthesis isolate. "die" throws outside any handler, as
/// a bug in the real one would.
Future<void> _worker(SendPort toService) async {
  final commands = ReceivePort();
  toService.send(commands.sendPort);
  toService.send(const {'ready': true});
  await for (final message in commands) {
    if (message is! Map) continue;
    if (message['cmd'] == 'dispose') {
      commands.close();
      return;
    }
    final text = message['text'] as String;
    if (text == 'die') throw StateError('synthesis crashed');
    toService.send({'seq': message['seq'], 'path': '/tmp/$text.wav'});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late int spawns;
  late KokoroOnnxService service;
  setUp(() {
    spawns = 0;
    service = KokoroOnnxService.forTesting((
      toService, {
      required onExit,
      required onError,
    }) {
      spawns++;
      return Isolate.spawn(
        _worker,
        toService,
        onExit: onExit,
        onError: onError,
      );
    });
  });
  tearDown(() => service.stop());

  Future<String?> speak(String text, {bool urgent = false}) => service
      .synthesize(text, voice: 'af_heart', urgent: urgent)
      .timeout(const Duration(seconds: 5));

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  test('when the isolate dies, waiting lines end and it restarts', () async {
    expect(await service.ensureStarted(), isTrue);
    expect(await speak('one'), '/tmp/one.wav');

    final results = await Future.wait([speak('die'), speak('queued')]);
    expect(results, [null, null]);

    await until(() => service.isRunning);
    expect(spawns, 2);
    expect(await speak('two'), '/tmp/two.wav');
  });

  test('an isolate that keeps dying is not restarted forever', () async {
    expect(await service.ensureStarted(), isTrue);
    for (var i = 0; i < 5; i++) {
      expect(await speak('die'), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(spawns, 3);
    expect(service.isRunning, isFalse);
  });

  test('requests queued behind a failed start are answered', () async {
    final failing = KokoroOnnxService.forTesting(
      (toService, {required onExit, required onError}) async =>
          throw StateError('no model'),
    );
    final started = failing.ensureStarted();
    final line = failing.synthesize('hello', voice: 'af_heart');
    expect(await started, isFalse);
    expect(await line.timeout(const Duration(seconds: 2)), isNull);
  });
}
