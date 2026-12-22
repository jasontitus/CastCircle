// F2 proof: replay the exact payloads AndroidSttPlugin.kt sends over
// com.lineguide/apple_stt and count what reaches the Dart consumer.
import 'package:castcircle/data/services/stt_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final m = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const name = 'com.lineguide/apple_stt';
  Future<Object?> native(String method, Object? args) async {
    Object? err;
    await m.handlePlatformMessage(
      name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (reply) {
        try {
          if (reply != null) const StandardMethodCodec().decodeEnvelope(reply);
        } catch (e) {
          err = e;
        }
      },
    );
    return err;
  }

  test('level events', () async {
    m.setMockMethodCallHandler(const MethodChannel(name), (c) async => true);
    final stt = SttChannel.instance;
    await stt.initialize();
    var levels = 0;
    stt.onLevel = (_) => levels++;
    await stt.startRecording('/tmp/x.m4a', sessionId: 7);
    Object? err;
    for (var i = 0; i < 10; i++) {
      err ??= await native('onLevel', 0.05); // Android: bare Double
    }
    // ignore: avoid_print
    print('RESULT android payload: delivered=$levels/10 error=$err');
    levels = 0;
    for (var i = 0; i < 10; i++) {
      await native('onLevel', {'sessionId': 7, 'level': 0.05}); // iOS
    }
    // ignore: avoid_print
    print('RESULT ios payload: delivered=$levels/10');
  });
}
