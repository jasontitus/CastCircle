import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/services/ocr_page_cache.dart';
import 'package:castcircle/data/services/paddle_ocr_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('com.lineguide/paddle_ocr');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory folder;
  late File pdf;
  late List<int> read;
  Completer<void>? gate;
  var fail = false;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('castcircle-ocr');
    pdf = File('${folder.path}/script.pdf')..writeAsStringSync('one');
    read = [];
    gate = null;
    fail = false;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      final page = (call.arguments as Map)['page'] as int;
      read.add(page);
      await gate?.future;
      if (fail) throw PlatformException(code: 'OCR_FAILED');
      return {
        'lines': [
          {'text': 'Line on $page'},
        ],
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    folder.deleteSync(recursive: true);
  });

  test('a page is read once, however many lines are looked up on it', () async {
    final cache = OcrPageCache();
    for (var i = 0; i < 3; i++) {
      final lines = await cache.linesOn(pdf.path, 4);
      expect(lines!.single.text, 'Line on 4');
    }
    expect(read, [4]);
  });

  test('requests for a page that is being read share the result', () async {
    final cache = OcrPageCache();
    gate = Completer<void>();
    final both = Future.wait([
      cache.linesOn(pdf.path, 2),
      cache.linesOn(pdf.path, 2),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    gate!.complete();
    final [first, second] = await both;
    expect(first, same(second));
    expect(read, [2]);
  });

  test('another PDF under the same name is read again', () async {
    final cache = OcrPageCache();
    await cache.linesOn(pdf.path, 1);
    pdf
      ..writeAsStringSync('two')
      ..setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
    await cache.linesOn(pdf.path, 1);
    expect(read, [1, 1]);
  });

  test('only the pages used last are kept', () async {
    final cache = OcrPageCache(capacity: 2);
    await cache.linesOn(pdf.path, 1);
    await cache.linesOn(pdf.path, 2);
    await cache.linesOn(pdf.path, 1); // now newer than page 2
    await cache.linesOn(pdf.path, 3);
    read.clear();
    await cache.linesOn(pdf.path, 1);
    await cache.linesOn(pdf.path, 3);
    expect(read, isEmpty);
    await cache.linesOn(pdf.path, 2);
    expect(read, [2]);
  });

  test('a page that failed is tried again', () async {
    final cache = OcrPageCache();
    fail = true;
    expect(await cache.linesOn(pdf.path, 1), isNull);
    fail = false;
    expect(await cache.linesOn(pdf.path, 1), hasLength(1));
  });

  group('releaseModels', () {
    test('asks the plugin', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        return null;
      });
      await PaddleOcrChannel.releaseModels();
      expect(calls, ['releaseModels']);
    });

    test('does nothing where there is no plugin', () async {
      messenger.setMockMethodCallHandler(_channel, null);
      await expectLater(PaddleOcrChannel.releaseModels(), completes);
    });
  });
}
