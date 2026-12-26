import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/services/paddle_ocr_channel.dart';
import 'package:castcircle/data/services/script_import_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pdf.dart';

const _pdfText = MethodChannel('com.lineguide/pdf_text');
const _paddle = MethodChannel('com.lineguide/paddle_ocr');
const _mlKit = MethodChannel('google_mlkit_text_recognizer');
const _paths = MethodChannel('plugins.flutter.io/path_provider');

/// On a Mac the import falls back to Vision, not to ML Kit.
final _noMlKit = Platform.isMacOS;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory folder;
  late int mlKitPages;

  void mock(MethodChannel channel, Future<Object?> Function(MethodCall) reply) {
    messenger.setMockMethodCallHandler(channel, reply);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  setUp(() {
    folder = Directory.systemTemp.createTempSync('castcircle-cancel');
    addTearDown(() => folder.deleteSync(recursive: true));
    FakePdf(5).install();
    mlKitPages = 0;
    mock(_paths, (_) async => folder.path);
    mock(_pdfText, (_) async => null); // no text layer
    mock(_mlKit, (call) async {
      if (call.method != 'vision#startTextRecognizer') return null;
      mlKitPages++;
      return {'text': '', 'blocks': <Object>[]};
    });
  });

  test('cancelling stops the native engine and starts no other', () async {
    final started = Completer<String>();
    final native = Completer<Object?>();
    mock(_paddle, (call) async {
      final id = (call.arguments as Map)['requestId'] as String;
      if (call.method == 'ocrPdf') {
        started.complete(id);
        return native.future;
      }
      expect(call.method, 'cancelOcrPdf');
      expect(id, await started.future);
      native.completeError(PlatformException(code: 'OCR_CANCELLED'));
      return true;
    });

    final service = ScriptImportService();
    final result = expectLater(
      service.importFromPdf('${folder.path}/script.pdf'),
      throwsA(isA<OcrCancelledException>()),
    );
    await started.future;
    await service.cancelActiveOcr();
    await result;
    expect(mlKitPages, 0);
    expect(service.ocrProgress.value, isNull);
  });

  test('cancelling also stops the fallback engine between pages', () async {
    final service = ScriptImportService();
    final pages = <int>[];
    service.ocrProgress.addListener(() {
      final page = service.ocrProgress.value?.page;
      if (page != null && page > 0) pages.add(page);
      if (page == 2) service.cancelActiveOcr();
    });

    await expectLater(
      service.importFromPdf('${folder.path}/script.pdf'),
      throwsA(isA<OcrCancelledException>()),
    );
    expect(pages, [1, 2]);
    expect(mlKitPages, lessThanOrEqualTo(2));
  }, skip: _noMlKit);

  test(
    'cancelling while the text layer is read does not go on to OCR',
    () async {
      final service = ScriptImportService();
      mock(_pdfText, (_) async {
        await service.cancelActiveOcr();
        return null;
      });
      await expectLater(
        service.importFromPdf('${folder.path}/script.pdf'),
        throwsA(isA<OcrCancelledException>()),
      );
      expect(mlKitPages, 0);
    },
  );

  test('an import after a cancelled one runs to the end', () async {
    final service = ScriptImportService();
    mock(_pdfText, (_) async {
      await service.cancelActiveOcr();
      return null;
    });
    await expectLater(
      service.importFromPdf('${folder.path}/script.pdf'),
      throwsA(isA<OcrCancelledException>()),
    );

    mock(_pdfText, (_) async => null);
    await expectLater(
      service.importFromPdf('${folder.path}/script.pdf'),
      throwsA(isA<NoTextInPdfException>()),
    );
    expect(mlKitPages, 5);
  }, skip: _noMlKit);
}
