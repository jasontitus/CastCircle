import 'dart:io';

import 'package:castcircle/data/services/live_asr_service.dart';
import 'package:castcircle/data/services/memory_pressure_service.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _kokoro = MethodChannel('com.lineguide/kokoro_mlx');
const _ocr = MethodChannel('com.lineguide/paddle_ocr');

void main() {
  final calls = <String>[];

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kokoro, (call) async {
      calls.add('kokoro.${call.method}');
      return call.method == 'loadModel' ? true : null;
    });
    messenger.setMockMethodCallHandler(_ocr, (call) async {
      calls.add('ocr.${call.method}');
      return null;
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => '${Directory.systemTemp.path}/no-models-here',
    );
    await TtsService.instance.tryLoadKokoro();
    calls.clear();
  });

  void lifecycle(WidgetTester tester, AppLifecycleState state) =>
      tester.binding.handleAppLifecycleStateChanged(state);

  MemoryPressureService install(WidgetTester tester, {bool isAndroid = false}) {
    final service = MemoryPressureService.forTesting(isAndroid: isAndroid)
      ..install();
    addTearDown(() => WidgetsBinding.instance.removeObserver(service));
    return service;
  }

  testWidgets('releases every model when no rehearsal is on', (tester) async {
    install(tester);
    tester.binding.handleMemoryPressure();
    await tester.pump();
    expect(calls, containsAll(['ocr.releaseModels', 'kokoro.unloadModel']));
    expect(TtsService.instance.isKokoroLoaded, isFalse);
  });

  testWidgets('keeps the voices during a rehearsal', (tester) async {
    final service = install(tester);
    final (first, second) = (Object(), Object());
    service.rehearsalStarted(first);
    service.rehearsalStarted(second); // next scene opens first ...
    service.rehearsalEnded(first); // ... then this one goes
    tester.binding.handleMemoryPressure();
    await tester.pump();
    expect(calls, ['ocr.releaseModels']);

    service.rehearsalEnded(second);
    tester.binding.handleMemoryPressure();
    await tester.pump();
    expect(calls, contains('kokoro.unloadModel'));
  });

  testWidgets('Android: a short trip to another app keeps the voices', (
    tester,
  ) async {
    install(tester, isAndroid: true);
    addTearDown(() => lifecycle(tester, AppLifecycleState.resumed));
    lifecycle(tester, AppLifecycleState.inactive);
    lifecycle(tester, AppLifecycleState.hidden);
    tester.binding.handleMemoryPressure();
    await tester.pump(const Duration(seconds: 30));
    lifecycle(tester, AppLifecycleState.inactive);
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pump(MemoryPressureService.backgroundGrace);
    expect(calls, ['ocr.releaseModels']);

    lifecycle(tester, AppLifecycleState.inactive);
    lifecycle(tester, AppLifecycleState.hidden);
    tester.binding.handleMemoryPressure();
    await tester.pump(MemoryPressureService.backgroundGrace);
    expect(calls, contains('kokoro.unloadModel'));
  });

  testWidgets('the recognizer survives a quick restart', (tester) async {
    final asr = LiveAsrService.instance;
    asr.stopWhenIdle();
    expect(asr.stopIsScheduled, isTrue);
    // Next scene: the model is not installed here, but asking is enough.
    await tester.runAsync(asr.ensureStarted);
    expect(asr.stopIsScheduled, isFalse);

    asr.stopWhenIdle(after: const Duration(minutes: 2));
    await tester.pump(const Duration(minutes: 2));
    expect(asr.stopIsScheduled, isFalse);
  });
}
