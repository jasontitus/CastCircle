import 'dart:async';
import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/paddle_ocr_channel.dart';
import 'package:castcircle/data/services/script_import_service.dart';
import 'package:castcircle/data/services/voice_config_service.dart';
import 'package:castcircle/features/script_import/ocr_review_screen.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/providers/script_saver.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';
import 'support/fake_script_server.dart';

class _Picker extends FilePicker {
  _Picker(this.path);
  final String path;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([PlatformFile(path: path, name: 'script.pdf', size: 1)]);
}

/// Answers when the test says so.
class _Import extends ScriptImportService {
  final result = Completer<ParsedScript>();
  final progress = ValueNotifier<OcrProgress?>(null);
  int cancels = 0;

  @override
  ValueListenable<OcrProgress?> get ocrProgress => progress;

  @override
  Future<ParsedScript> importFromPdf(
    String pdfPath, {
    PaddlePdfResult? completedPaddleOcr,
    Object? completedVisionOcr,
  }) => result.future;

  @override
  Future<ParsedScript> importFromTextFile(String filePath) => result.future;

  @override
  Future<void> cancelActiveOcr() async => cancels++;
}

void main() {
  Future<(AppHarness, _Import)> openImport(
    WidgetTester t, {
    Size size = const Size(390, 844),
    double textScale = 1,
    FakeScriptServer? server,
  }) async {
    final service = _Import();
    final app = await AppHarness.pump(
      t,
      size: size,
      textScale: textScale,
      production: testProduction(
        id: 'import-${size.width}-$textScale',
        organizerId: server?.userId ?? 'local',
      ),
      overrides: [
        scriptImportServiceProvider.overrideWithValue(service),
        if (server != null) scriptCloudProvider.overrideWithValue(server),
      ],
    );
    final pdf = File('${app.documents.path}/picked.pdf')
      ..writeAsStringSync('pdf');
    FilePicker.platform = _Picker(pdf.path);
    await app.open('/import');
    return (app, service);
  }

  Future<void> tapText(WidgetTester t, AppHarness app, String text) async {
    await t.ensureVisible(find.text(text));
    await t.tap(find.text(text));
    await app.settle();
  }

  /// The file is read; wait until its preview is there.
  Future<void> showPreview(
    AppHarness app,
    _Import service,
    ParsedScript script,
  ) {
    service.result.complete(script);
    return app.settleUntil(
      () => find.text('Accept Script').evaluate().isNotEmpty,
    );
  }

  ParsedScript flagged() {
    final script = demoScript();
    return ParsedScript(
      title: script.title,
      lines: [
        for (final (i, line) in script.lines.indexed)
          i.isEven
              ? line
              : line.copyWith(
                  reviewStatus: OcrReviewStatus.review,
                  sourcePage: () => 1,
                ),
      ],
      characters: script.characters,
      scenes: script.scenes,
      rawText: script.rawText,
    );
  }

  for (final MapEntry(key: name, value: (size, scale)) in layouts.entries) {
    testWidgets('every step of an import fits: $name', (t) async {
      final (app, service) = await openImport(t, size: size, textScale: scale);
      expect(t.takeException(), isNull);
      for (final choice in ['Import Markdown', 'Import PDF']) {
        await t.ensureVisible(find.text(choice));
        await t.pump();
        final box = t.getRect(find.text(choice));
        expect(box.top, greaterThanOrEqualTo(0));
        expect(box.bottom, lessThanOrEqualTo(size.height));
      }

      await tapText(t, app, 'Import PDF');
      service.progress.value = (page: 3, total: 60);
      await app.settle(2);
      expect(find.text('Reading page 3 of 60…'), findsOneWidget);
      expect(find.text('Cancel').hitTestable(), findsOneWidget);
      expect(t.takeException(), isNull);

      await showPreview(app, service, flagged());
      expect(t.takeException(), isNull);
      expect(find.text('Accept Script').hitTestable(), findsOneWidget);
      expect(
        find.text('Choose a different file').hitTestable(),
        findsOneWidget,
      );
      await t.scrollUntilVisible(
        find.text('Characters Found'),
        100,
        scrollable: find.byType(Scrollable).last,
      );
      expect(t.takeException(), isNull);
      await app.close();
    });
  }

  testWidgets('a PDF is the first choice', (t) async {
    final (app, _) = await openImport(t);
    expect(find.widgetWithText(FilledButton, 'Import PDF'), findsOneWidget);
    expect(
      t.getTopLeft(find.text('Import PDF')).dy,
      lessThan(t.getTopLeft(find.text('Import Text File')).dy),
    );
    await app.close();
  });

  /// The stored PDF of the production's script; now that of an earlier one.
  File earlierPdf(AppHarness app) {
    final id = app.container.read(currentProductionProvider)!.id;
    return File('${app.documents.path}/scripts/$id.pdf')
      ..createSync(recursive: true)
      ..writeAsStringSync('earlier');
  }

  testWidgets('an import that cannot be stored is not added later', (t) async {
    final (app, service) = await openImport(t);
    final pdf = earlierPdf(app);
    final db = app.container.read(databaseProvider);
    await t.runAsync(
      () => db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON script_lines '
        "BEGIN SELECT RAISE(ABORT, 'disk is full'); END",
      ),
    );
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    await tapText(t, app, 'Accept Script');
    expect(find.textContaining("hasn't been added"), findsOneWidget);
    expect(app.container.read(currentScriptProvider), isNull);
    expect(pdf.readAsStringSync(), 'earlier');

    await t.runAsync(() async {
      await db.customStatement('DROP TRIGGER full');
      await app.container.read(scriptSaverProvider).flush();
      expect(await db.select(db.scriptLines).get(), isEmpty);
    });
    await tapText(t, app, 'Accept Script');
    await app.settleUntil(() => app.location.contains('/production'));
    expect(app.location, contains('/production'));
    expect(pdf.readAsStringSync(), 'pdf');
    expect(app.container.read(currentProductionProvider)!.scriptPath, pdf.path);
    await app.close();
  });

  testWidgets('the PDF does not wait for the cloud', (t) async {
    final server = FakeScriptServer();
    final (app, service) = await openImport(t, server: server);
    app.container.read(activeAccountNamespaceProvider.notifier).state = 'me';
    await t.runAsync(
      () => app.container
          .read(productionsProvider.notifier)
          .add(app.container.read(currentProductionProvider)!),
    );
    final pdf = earlierPdf(app);
    String? whileSending;
    server.duringNextSave = () async => whileSending = pdf.readAsStringSync();
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    await tapText(t, app, 'Accept Script');
    await app.settleUntil(() => app.location.contains('/production'));
    expect(whileSending, 'pdf');
    expect(app.location, contains('/production'));
    await app.close();
  });

  testWidgets('a script whose PDF cannot be stored is added without it', (
    t,
  ) async {
    final (app, service) = await openImport(t);
    final pdf = earlierPdf(app);
    Directory('${pdf.path}.incoming').createSync(); // in the way of the copy
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    await tapText(t, app, 'Accept Script');
    await app.settleUntil(() => app.location.contains('/production'));
    expect(find.textContaining("PDF couldn't be stored"), findsOneWidget);
    expect(find.textContaining("hasn't been added"), findsNothing);
    expect(app.location, contains('/production'));
    expect(app.container.read(currentScriptProvider), isNotNull);
    expect(pdf.existsSync(), isFalse); // not the pages of this script
    await app.close();
  });

  testWidgets('Cancel stops the reading and returns to the choices', (t) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    service.progress.value = (page: 3, total: 60);
    await app.settle(2);

    await tapText(t, app, 'Cancel');
    expect(service.cancels, 1);
    expect(find.text('Stopping after this page…'), findsOneWidget);

    service.result.completeError(const OcrCancelledException('x'));
    await app.settle();
    expect(find.text('Import PDF'), findsOneWidget);
    expect(find.byIcon(Icons.error_outline), findsNothing);
    await app.close();
  });

  testWidgets('a PDF that finishes just after Cancel is not shown', (t) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    await tapText(t, app, 'Cancel');
    service.result.complete(demoScript());
    await app.settle();
    expect(find.text('Accept Script'), findsNothing);
    expect(find.text('Import PDF'), findsOneWidget);
    await app.close();
  });

  testWidgets('Back while reading asks, and Stop ends the work', (t) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');

    await t.tap(find.byTooltip('Back').last);
    await app.settle();
    await tapText(t, app, 'Keep reading');
    expect(find.text('Reading PDF…'), findsOneWidget);
    expect(service.cancels, 0);

    await t.tap(find.byTooltip('Back').last);
    await app.settle();
    await tapText(t, app, 'Stop');
    expect(app.location, isNot(contains('/import')));
    expect(service.cancels, 1);
    service.result.completeError(const OcrCancelledException('x'));
    await app.settle();
    expect(t.takeException(), isNull);
    await app.close();
  });

  testWidgets('leaving a finished import asks first', (t) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());

    // The system back gesture as well as the arrow.
    for (final back in <Future<void> Function()>[
      () => t.tap(find.byTooltip('Back').last),
      () async => t.binding.handlePopRoute(),
      () => t.tap(find.text('Choose a different file')),
    ]) {
      await back();
      await app.settle();
      expect(find.text('Discard this import?'), findsOneWidget);
      expect(find.text("You'll need to scan the PDF again."), findsOneWidget);
      await tapText(t, app, 'Keep');
      expect(find.text('Accept Script'), findsOneWidget);
    }

    await tapText(t, app, 'Choose a different file');
    await tapText(t, app, 'Discard');
    expect(app.location, contains('/import'));
    expect(find.text('Import PDF'), findsOneWidget);

    // Nothing to lose any more.
    await t.tap(find.byTooltip('Back').last);
    await app.settle();
    expect(app.location, isNot(contains('/import')));
    await app.close();
  });

  testWidgets('Discard leaves the import', (t) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    await t.tap(find.byTooltip('Back').last);
    await app.settle();
    await tapText(t, app, 'Discard');
    expect(app.location, isNot(contains('/import')));
    await app.close();
  });

  testWidgets('an accepted import is not offered again on the way back', (
    t,
  ) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    await tapText(t, app, 'Accept Script');
    await app.settleUntil(() => app.location.endsWith('/production'));
    // The production's own screen is not under test here; it reports list
    // tiles drawn over a coloured box.
    t.takeException();
    expect(app.location, endsWith('/production'));
    expect(app.location, isNot(contains('/import')));
    expect(app.script.lines, hasLength(demoScript().lines.length));
    await app.close();
  });

  testWidgets('failures say what to do, without the technical details', (
    t,
  ) async {
    final failures = <(Object, String, String)>[
      (Exception('pdfium 0x3'), 'Import PDF', "That PDF couldn't be read."),
      (UnimplementedError('ml'), 'Import PDF', "That PDF couldn't be read."),
      (
        const NoTextInPdfException(),
        'Import PDF',
        'No text was found in that PDF.',
      ),
      (
        const FormatException('bad utf-8'),
        'Import Text File',
        "That file couldn't be read.",
      ),
    ];
    for (final (error, button, message) in failures) {
      final (app, service) = await openImport(t);
      await tapText(t, app, button);
      service.result.completeError(error);
      await app.settle();
      expect(find.textContaining(message), findsOneWidget);
      expect(find.textContaining('Exception'), findsNothing);
      expect(find.textContaining('pubspec'), findsNothing);
      await app.close();
    }
  });

  testWidgets('import and review meet the accessibility guidelines', (t) async {
    final handle = t.ensureSemantics();
    final (app, service) = await openImport(t);
    Future<void> check() async {
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(t, meetsGuideline(textContrastGuideline));
    }

    await check();
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, flagged());
    await check();
    await tapText(t, app, 'Review');
    expect(find.byType(OcrReviewScreen), findsOneWidget);
    await check();
    handle.dispose();
    await app.close();
  });

  testWidgets('the dialect only syncs for a production that is shared', (
    t,
  ) async {
    final (app, service) = await openImport(t);
    await tapText(t, app, 'Import PDF');
    await showPreview(app, service, demoScript());
    Future<Object?> pending(String id) => t.runAsync<Object?>(
      () => VoiceConfigService.instance.getPendingVoiceCloudSync(id),
    );

    await tapText(t, app, 'British English');
    final local = app.container.read(currentProductionProvider)!;
    expect(local.locale, 'en-GB');
    expect(find.textContaining('sync'), findsNothing);
    expect(await pending(local.id), isNull);

    app.container.read(activeAccountNamespaceProvider.notifier).state = 'me';
    app.container.read(currentProductionProvider.notifier).state =
        testProduction(id: 'shared', organizerId: 'me');
    await app.settle();
    await tapText(t, app, 'British English');
    expect(find.textContaining('sign in to sync'), findsOneWidget);
    expect(await pending('shared'), isNotNull);
    await app.close();
  });
}
