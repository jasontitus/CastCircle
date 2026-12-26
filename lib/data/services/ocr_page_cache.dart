import 'dart:io';

import 'package:flutter/foundation.dart';

import 'paddle_ocr_channel.dart';

/// Where the text sits on recently read pages.
///
/// Reading one page takes seconds on a phone, and the views that highlight a
/// line come and go with every line that is selected, so the result is kept
/// here rather than in the view. Views asking for the same page at the same
/// time share one request.
class OcrPageCache {
  @visibleForTesting
  OcrPageCache({this.capacity = 20});

  static final instance = OcrPageCache();

  final int capacity;
  final _lines = <String, List<OcrPageLine>>{};
  final _inFlight = <String, Future<List<OcrPageLine>?>>{};

  /// The lines on 1-based [page] of [pdfPath], or null when this device
  /// cannot read them. Failures are not kept, so a later call tries again.
  Future<List<OcrPageLine>?> linesOn(String pdfPath, int page) async {
    // A new import replaces the file under the same name.
    final stat = await File(pdfPath).stat();
    final key = [
      pdfPath,
      stat.modified.microsecondsSinceEpoch,
      stat.size,
      page,
    ].join('\u0000');

    final known = _lines.remove(key);
    if (known != null) return _lines[key] = known; // now the newest
    return _inFlight[key] ??= _read(key, pdfPath, page).whenComplete(() {
      // Not as `=>`: that would return, and so wait for, this very future.
      _inFlight.remove(key);
    });
  }

  Future<List<OcrPageLine>?> _read(String key, String pdfPath, int page) async {
    final lines = await PaddleOcrChannel.ocrPage(pdfPath, page);
    if (lines == null || lines.isEmpty) return lines;
    _lines[key] = lines;
    if (_lines.length > capacity) _lines.remove(_lines.keys.first);
    return lines;
  }
}
