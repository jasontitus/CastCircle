import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';

/// Stands in for pdfium, which has no build for the test host: every file is
/// a document of [pages] blank pages.
class FakePdf extends Fake implements PdfrxEntryFunctions {
  FakePdf(this.pages);

  final int pages;
  final rendered = <int>[];

  /// Call before the first page is shown. Restores the real one afterwards.
  void install() {
    final before = PdfrxEntryFunctions.instance;
    PdfrxEntryFunctions.instance = this;
    addTearDown(() => PdfrxEntryFunctions.instance = before);
  }

  @override
  Future<PdfDocument> openFile(
    String filePath, {
    PdfPasswordProvider? passwordProvider,
    bool firstAttemptByEmptyPassword = true,
    bool useProgressiveLoading = false,
  }) async => _FakeDocument(this);
}

class _FakeDocument extends Fake implements PdfDocument {
  _FakeDocument(FakePdf pdf)
    : pages = [for (var i = 1; i <= pdf.pages; i++) _FakePage(pdf, i)];

  @override
  final List<PdfPage> pages;

  @override
  Future<void> dispose() async {}
}

class _FakePage extends Fake implements PdfPage {
  _FakePage(this.pdf, this.pageNumber);

  final FakePdf pdf;

  @override
  final int pageNumber;
  @override
  double get width => 800;
  @override
  double get height => 800;

  @override
  Future<PdfImage?> render({
    int x = 0,
    int y = 0,
    int? width,
    int? height,
    double? fullWidth,
    double? fullHeight,
    int? backgroundColor,
    PdfPageRotation? rotationOverride,
    PdfAnnotationRenderingMode annotationRenderingMode =
        PdfAnnotationRenderingMode.annotationAndForms,
    int flags = PdfPageRenderFlags.none,
    PdfPageRenderCancellationToken? cancellationToken,
  }) async {
    pdf.rendered.add(pageNumber);
    return PdfImage.createFromBgraData(
      Uint8List(800 * 800 * 4),
      width: 800,
      height: 800,
    );
  }
}
