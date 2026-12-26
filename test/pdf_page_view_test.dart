import 'dart:async';
import 'dart:io';

import 'package:castcircle/features/script_import/pdf_page_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pdf.dart';

const _channel = MethodChannel('com.lineguide/paddle_ocr');
const _first = 'She is tolerable, but not handsome enough';
const _second = 'I would not be so fastidious as you are';

void main() {
  late FakePdf fake;
  late File pdf;
  late List<int> read;
  late Map<int, Completer<void>> gates;

  setUp(() {
    fake = FakePdf(5)..install();
    final folder = Directory.systemTemp.createTempSync('castcircle-page');
    addTearDown(() => folder.deleteSync(recursive: true));
    pdf = File('${folder.path}/script.pdf')..writeAsStringSync('pdf');
    read = [];
    gates = {};
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      final page = (call.arguments as Map)['page'] as int;
      read.add(page);
      await gates[page]?.future;
      Map<String, Object> line(String text, double top) => {
        'text': text,
        'left': 0.1,
        'top': top,
        'width': 0.8,
        'height': 0.05,
      };
      return {
        'lines': [line(_first, 0.2), line(_second, 0.6)],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> show(
    WidgetTester t,
    String line, {
    int page = 2,
    bool wait = true,
  }) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PdfPageView(
            key: const ValueKey('viewer'),
            pdfPath: pdf.path,
            pageNumber: page,
            highlightText: line,
          ),
        ),
      ),
    );
    if (wait) await settle(t);
  }

  /// How far down the page the highlight sits, from 0 to 1.
  double highlight(WidgetTester t) {
    final page = t.getRect(find.byType(RawImage));
    final box = t.getRect(
      find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox &&
            w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).color ==
                Colors.yellow.withValues(alpha: 0.30),
      ),
    );
    return (box.top - page.top) / page.height;
  }

  testWidgets('the highlight moves to the next line on the same page', (
    t,
  ) async {
    await show(t, _first);
    expect(highlight(t), closeTo(0.2, 0.02));

    await show(t, _second);
    expect(highlight(t), closeTo(0.6, 0.02));
    expect(read, [2], reason: 'the page was read already');
    expect(fake.rendered, [2]);
  });

  testWidgets('a new line returns to its page after paging away', (t) async {
    await show(t, _first);
    await t.tap(find.byTooltip('Next page'));
    await settle(t);
    expect(find.text('Page 3/5'), findsOneWidget);

    await show(t, _second);
    expect(find.text('Page 2/5'), findsOneWidget);
    expect(highlight(t), closeTo(0.6, 0.02));
  });

  testWidgets('a line chosen while the page is being read wins', (t) async {
    gates[2] = Completer<void>();
    await show(t, _first);
    expect(find.text('Locating line…'), findsOneWidget);
    await show(t, _second);
    await show(t, _first);
    await show(t, _second);

    gates[2]!.complete();
    await settle(t);
    expect(highlight(t), closeTo(0.6, 0.02));
    expect(find.text('Locating line…'), findsNothing);
    expect(read, [2]);
  });

  testWidgets('a line on another page ignores the lookup still running', (
    t,
  ) async {
    gates[2] = Completer<void>();
    await show(t, _first);
    await show(t, _second, page: 3);
    expect(highlight(t), closeTo(0.6, 0.02));

    gates[2]!.complete();
    await settle(t);
    expect(find.text('Page 3/5'), findsOneWidget);
    expect(highlight(t), closeTo(0.6, 0.02));
  });

  testWidgets('another viewer for the same page does not read it again', (
    t,
  ) async {
    await show(t, _first);
    await t.pumpWidget(const SizedBox());
    await show(t, _second);
    expect(highlight(t), closeTo(0.6, 0.02));
    expect(read, [2]);
  });
}
