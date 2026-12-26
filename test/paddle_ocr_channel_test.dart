import 'dart:io';

import 'package:castcircle/data/services/paddle_ocr_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('com.lineguide/paddle_ocr');

Map<String, Object> _piece(
  String text, {
  required double left,
  required double top,
  double width = 0.5,
  double height = 0.02,
}) => {
  'text': text,
  'confidence': 0.9,
  'left': left,
  'top': top,
  'width': width,
  'height': height,
};

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  /// What the app makes of a page whose pieces the plugin sends as [lines],
  /// when importing and when showing the page.
  Future<List<String>> read(List<Map<String, Object>> lines) async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'ocrPdfPage') return {'lines': lines};
      final requestId = (call.arguments as Map)['requestId'];
      await messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(
          MethodCall('ocrPage', {
            'requestId': requestId,
            'pageIndex': 1,
            'lines': lines,
          }),
        ),
        (_) {},
      );
      return {'pageCount': 1, 'failedPages': 0};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final imported = await PaddleOcrChannel.startPdf('play.pdf').result;
    final texts = [for (final line in imported!.pages.single.lines) line.text];
    final shown = await PaddleOcrChannel.ocrPage('play.pdf', 1);
    expect([for (final line in shown!) line.text], texts);
    return texts;
  }

  test('a printed row is read left to right', () async {
    // Sorted by the top edge, as the plugins send them, on a page that is a
    // little askew.
    expect(
      await read([
        _piece('Oh dear.', left: 0.4, top: 0.100),
        _piece('JANE', left: 0.1, top: 0.104, width: 0.1),
        _piece('What is it?', left: 0.4, top: 0.130),
        _piece('(rising)', left: 0.25, top: 0.132, width: 0.1),
        _piece('LYDIA', left: 0.1, top: 0.134, width: 0.1),
      ]),
      ['JANE', 'Oh dear.', 'LYDIA', '(rising)', 'What is it?'],
    );
  });

  test('lines below each other keep their order', () async {
    // Tight lines whose boxes overlap, the second one further to the left, and
    // a drop capital beside them.
    final lines = [
      _piece('O', left: 0.1, top: 0.099, width: 0.05, height: 0.06),
      _piece('nce upon a time', left: 0.16, top: 0.100, height: 0.03),
      _piece('there was a play', left: 0.15, top: 0.114, height: 0.03),
      _piece('with three acts.', left: 0.14, top: 0.140, height: 0.03),
    ];
    expect(await read(lines), [for (final line in lines) line['text']]);
  });

  test('pieces without a position stay as they came', () async {
    expect(
      await read([
        {'text': 'one', 'confidence': 0.9},
        _piece('two', left: 0.4, top: 0.2),
        _piece('three', left: 0.1, top: 0.2, width: 0.1),
      ]),
      ['one', 'two', 'three'],
    );
  });

  // Without the full position the pieces of a printed row stay unsorted.
  test('the plugins send where each piece of an imported page is', () {
    for (final (path, block) in [
      (
        'android/app/src/main/kotlin/com/tiltastech/lineguide/'
            'PaddleOcrPlugin.kt',
        RegExp(r'val pageLines = lines\.map[\s\S]*?\n\s*\}'),
      ),
      (
        'ios/Runner/PaddleOcrPlugin.swift',
        RegExp(r'return recognized\.compactMap[\s\S]*?\n\s*\]'),
      ),
    ]) {
      final sent = block.firstMatch(File(path).readAsStringSync())?.group(0);
      expect(sent, isNotNull, reason: path);
      for (final key in const ['left', 'top', 'width', 'height']) {
        expect(sent, contains('"$key"'), reason: path);
      }
    }
  });
}
