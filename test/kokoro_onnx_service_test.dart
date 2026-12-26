import 'dart:io';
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

/// Loads for a while, then works through commands one at a time in a way that
/// cannot be interrupted, like the native engine. Slow to say where commands
/// go, and slow to give its memory back; tells [freed] when it has.
Future<void> _engine((SendPort, SendPort) ports) async {
  final (toService, freed) = ports;
  final commands = ReceivePort();
  sleep(const Duration(milliseconds: 100));
  toService.send(commands.sendPort);
  sleep(const Duration(milliseconds: 50));
  toService.send(const {'ready': true});
  await for (final message in commands) {
    if (message is! Map) continue;
    if (message['cmd'] == 'dispose') {
      sleep(const Duration(milliseconds: 300));
      freed.send('freed');
      commands.close();
      return;
    }
    toService.send({'seq': message['seq'], 'path': '/tmp/one.wav'});
    sleep(const Duration(milliseconds: 300));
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

  group('stopping gives the memory of the model back', () {
    late ReceivePort freed;
    late int count;
    late int spawned;
    late KokoroOnnxService engine;
    setUp(() {
      count = 0;
      spawned = 0;
      freed = ReceivePort()..listen((_) => count++);
      engine = KokoroOnnxService.forTesting((
        toService, {
        required onExit,
        required onError,
      }) {
        spawned++;
        return Isolate.spawn(
          _engine,
          (toService, freed.sendPort),
          onExit: onExit,
          onError: onError,
        );
      });
    });
    tearDown(() => freed.close());

    test('while idle', () async {
      for (var i = 1; i <= 5; i++) {
        expect(await engine.ensureStarted(), isTrue);
        await engine.stop();
        expect(count, i);
      }
    });

    test('while speaking', () async {
      expect(await engine.ensureStarted(), isTrue);
      await engine.synthesize('hello', voice: 'af_heart');
      await engine.stop();
      expect(count, 1);
    });

    test('while loading', () async {
      for (final after in [0, 40, 120]) {
        final started = engine.ensureStarted();
        await Future<void>.delayed(Duration(milliseconds: after));
        await engine.stop();
        expect(await started, isFalse);
        expect(count, spawned, reason: 'stopped after $after ms');
      }
      expect(spawned, greaterThan(0));
    });

    test('and a start right after waits for it', () async {
      expect(await engine.ensureStarted(), isTrue);
      final stopped = engine.stop();
      expect(await engine.ensureStarted(), isTrue);
      expect(count, 1);
      await stopped;
      await engine.stop();
      expect(count, 2);
    });
  });
}
