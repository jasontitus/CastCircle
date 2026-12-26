// The native speech plugins and SttChannel must agree on the shape of every
// event. Android once sent bare numbers for onLevel; each cast threw, and
// silence detection never ran there.
import 'dart:io';

import 'package:castcircle/data/services/stt_channel.dart';
import 'package:castcircle/data/services/stt_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('com.lineguide/apple_stt');

  Future<void> native(String method, Object? arguments) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (reply) {
        if (reply != null) channel.codec.decodeEnvelope(reply);
      },
    );
  }

  setUp(() {
    messenger.setMockMethodCallHandler(channel, (call) async => true);
  });

  test('levels reach the consumer during a recording', () async {
    final stt = SttChannel.instance;
    await stt.initialize();
    final levels = <double>[];
    stt.onLevel = levels.add;
    await stt.startRecording('/tmp/x.m4a', sessionId: 7);
    await native('onLevel', {'sessionId': 7, 'level': 0.05});
    await native('onLevel', {'sessionId': 6, 'level': 0.9}); // previous line
    expect(levels, [0.05]);
    await stt.dispose();
  });

  test('speech then quiet is reported in record-only capture', () async {
    final stt = SttService.instance;
    await stt.init();
    int? session;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'startRecording') {
        session = call.arguments['sessionId'] as int;
      }
      return true;
    });
    final silences = <Duration>[];
    stt.onSilence = silences.add;
    expect(await stt.startLineCapture('/tmp/y.m4a'), isTrue);
    for (var i = 0; i < 5; i++) {
      await native('onLevel', {'sessionId': session, 'level': 0.1});
    }
    expect(silences, everyElement(Duration.zero));
    silences.clear();
    for (var i = 0; i < 12; i++) {
      await native('onLevel', {'sessionId': session, 'level': 0.0});
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(silences.last, greaterThan(Duration.zero));
    await stt.stop();
  });

  test('the iPhone plugin reports a dropped recording with its session', () {
    final swift = File(
      'ios/Runner/AppleSttPlugin.swift',
    ).readAsStringSync().replaceAll(RegExp(r'\s+'), '');
    expect(
      swift,
      contains('invokeMethod("onRecordingLost",arguments:["sessionId":'),
    );
    expect(swift, contains('recordingSessionId=sessionId'));
  });

  test('the iPhone plugin asks for the microphone when told to', () {
    final swift = File('ios/Runner/AppleSttPlugin.swift').readAsStringSync();
    final initialize = swift.substring(
      swift.indexOf('private func initialize('),
      swift.indexOf('private func listen('),
    );
    expect(swift, contains('args["microphone"] as? Bool'));
    expect(initialize, contains('AVCaptureDevice.requestAccess(for: .audio)'));
    expect('requestAccess('.allMatches(swift).length, 1);
  });

  test('a recognizer that is refused later on is not available', () async {
    final stt = SttService.instance;
    expect(await stt.init(), isTrue);
    expect(stt.isAvailable, isTrue);
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => throw PlatformException(code: 'DENIED'),
    );
    expect(await stt.init(microphone: true), isFalse);
    expect(stt.isAvailable, isFalse);
  });

  // Asking opens a system activity, which pauses and resumes the app; a
  // resume tries the line again. So only `initialize` may ask.
  test('AndroidSttPlugin asks for the microphone in one place', () {
    final kotlin = File(
      'android/app/src/main/kotlin/com/tiltastech/lineguide/'
      'AndroidSttPlugin.kt',
    ).readAsStringSync();
    expect('requestPermissions('.allMatches(kotlin).length, 1);
    final initialize = kotlin.substring(
      kotlin.indexOf('"initialize" ->'),
      kotlin.indexOf('"listen" ->'),
    );
    expect(initialize, contains('requestPermissions('));
    expect(kotlin, contains('"microphoneAllowed" ->'));
  });

  test('AndroidSttPlugin sends a session id with every session event', () {
    final kotlin = File(
      'android/app/src/main/kotlin/com/tiltastech/lineguide/'
      'AndroidSttPlugin.kt',
    ).readAsStringSync().replaceAll(RegExp(r'\s+'), '');
    for (final event in ['onLevel', 'onResult', 'onDone', 'onRecordingLost']) {
      final sends = 'invokeMethod("$event",'.allMatches(kotlin).length;
      final withSession = 'invokeMethod("$event",mapOf("sessionId"to'
          .allMatches(kotlin)
          .length;
      expect(sends, greaterThan(0), reason: event);
      expect(withSession, sends, reason: event);
    }
  });
}
