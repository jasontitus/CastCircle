import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/paddle_ocr_channel.dart';
import 'package:castcircle/data/services/script_import_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A line over the width of the page.
PaddleTextBlock body(String text, {double left = 0.12}) =>
    PaddleTextBlock(text: text, confidence: 0.9, left: left, width: 0.6);

/// A narrow box at the left edge.
PaddleTextBlock margin(String text) =>
    PaddleTextBlock(text: text, confidence: 0.9, left: 0.05, width: 0.1);

/// The import of a scan with these boxes on its pages.
Future<ParsedScript> importOf(List<List<PaddleTextBlock>> pages) =>
    ScriptImportService().importFromPdf(
      'scan.pdf',
      completedPaddleOcr: PaddlePdfResult(
        pages: [
          for (final (i, lines) in pages.indexed)
            PaddlePage(page: i + 1, lines: lines),
        ],
        pageCount: pages.length,
        failedPages: 0,
      ),
    );

/// Its lines: "NAME: speech", or the heading or direction itself.
Future<List<String>> linesOf(List<List<PaddleTextBlock>> pages) async {
  final script = await importOf(pages);
  return [
    for (final l in script.lines)
      l.lineType == LineType.dialogue ? '${l.character}: ${l.text}' : l.text,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('a header on every page', () {
    test('with the name of a character keeps the cues', () async {
      final lines = await linesOf([
        for (var i = 1; i <= 4; i++)
          [
            // The number stands in a box of its own on every other page.
            if (i.isEven) body('$i'),
            body(i.isEven ? 'Hamlet' : 'Hamlet $i'),
            body('HAMLET'),
            body('Question $i of the prince?'),
            body('OPHELIA'),
            body('Answer $i, my lord.'),
          ],
      ]);
      expect(lines, [
        for (var i = 1; i <= 4; i++) ...[
          'HAMLET: Question $i of the prince?',
          'OPHELIA: Answer $i, my lord.',
        ],
      ]);
    });

    test('at the bottom is removed at the bottom only', () async {
      final lines = await linesOf([
        for (var i = 1; i <= 4; i++)
          [
            body('ANNA. I read it to you, line $i:'),
            body('The Seagull'),
            body('is what it is called.'),
            body('BEN. Yes, $i.'),
            body('The Seagull $i'),
          ],
      ]);
      expect(lines, [
        for (var i = 1; i <= 4; i++) ...[
          'ANNA: I read it to you, line $i: The Seagull is what it is called.',
          'BEN: Yes, $i.',
        ],
      ]);
    });

    test('is not mistaken for a cue on a page without it', () async {
      // Page 3 starts a chapter and has no header.
      final lines = await linesOf([
        for (var i = 1; i <= 6; i++)
          [
            if (i != 3) body('HAMLET $i'),
            body('HAMLET'),
            body('Question $i of the prince?'),
            body('OPHELIA'),
            body('Answer $i, my lord.'),
            body('HAMLET'),
            body('So be it, $i.'),
          ],
      ]);
      expect(lines, [
        for (var i = 1; i <= 6; i++) ...[
          'HAMLET: Question $i of the prince?',
          'OPHELIA: Answer $i, my lord.',
          'HAMLET: So be it, $i.',
        ],
      ]);
    });

    test('is found below a speck or a note', () async {
      final lines = await linesOf([
        for (var i = 1; i <= 6; i++)
          [
            if (i == 2) body('see me about this'),
            body('The Seagull'),
            body('ANNA. This is line $i of mine.'),
            body('BEN. Yes, $i.'),
            body('Jon Smith Plays'),
            if (i == 4) body('ok, cut'),
          ],
      ]);
      expect(lines.join(' '), isNot(contains('Seagull')));
      expect(lines.join(' '), isNot(contains('Plays')));
      expect(lines.where((l) => l.startsWith('ANNA')), hasLength(6));
    });

    test('that names the act keeps the acts', () async {
      final lines = await linesOf([
        for (var i = 1; i <= 6; i++)
          [
            body('ACT ${(i + 1) ~/ 2}'),
            body('ANNA. I say this on page $i, and'),
            body('BEN. I hear it on page $i.'),
            body('ANNA. This speech runs over the end of page $i'),
          ],
      ]);
      expect(lines.where((l) => l.startsWith('ACT')), [
        'ACT 1',
        'ACT 2',
        'ACT 3',
      ]);
    });
  });

  group('a narrow column at the left edge', () {
    test('with the names of the speakers is kept', () async {
      for (final column in [
        ['NORA', 'HELMER', 'NORA', 'HELMER', 'NORA'],
        ['NORA.', 'HELMER.', 'NORA.', 'RANK.', 'HELMER.'],
        ['NORA', 'HELMER', 'KROGSTAD', 'RANK', 'LINDE'],
      ]) {
        final lines = await linesOf([
          for (var page = 1; page <= 2; page++)
            [
              for (final (i, name) in column.indexed) ...[
                margin(name),
                body('Speech $i on page $page.', left: 0.29),
              ],
            ],
        ]);
        expect(lines, [
          for (var page = 1; page <= 2; page++)
            for (final (i, name) in column.indexed)
              '${name.replaceAll('.', '')}: Speech $i on page $page.',
        ]);
      }
    });

    test('with names that end in a number is kept', () async {
      final lines = await linesOf([
        for (var page = 1; page <= 2; page++)
          [
            for (var i = 0; i < 4; i++) ...[
              margin('SOLDIER ${i % 2 + 1}'),
              body('Speech $i on page $page.', left: 0.29),
            ],
          ],
      ]);
      expect(lines, [
        for (var page = 1; page <= 2; page++)
          for (var i = 0; i < 4; i++)
            'SOLDIER ${i % 2 + 1}: Speech $i on page $page.',
      ]);
    });

    test('with names keeps out the line numbers beside them', () async {
      final lines = await linesOf([
        [
          for (final (i, name) in [
            'NORA',
            'HELMER',
            'NORA',
            'HELMER',
          ].indexed) ...[
            margin(name),
            body('Speech $i.', left: 0.29),
            margin('${i * 5 + 5}'),
          ],
        ],
      ]);
      expect(lines, [
        'NORA: Speech 0.',
        'HELMER: Speech 1.',
        'NORA: Speech 2.',
        'HELMER: Speech 3.',
      ]);
    });

    test('with line numbers or notes is removed, as before', () async {
      for (final column in [
        ['FTLN 0001', 'FTLN 0002', 'FTLN 0003', 'FTLN 0004'],
        ['5', '10', '15', '20'],
        ['x DL', 'slow down', 'Wor', 'look at COLLIN'],
        ['PAUSE', 's Wurst id 6', 'ow', 'turn'],
        ['PAUSE', 'CROSS', 'PAUSE', 'SIT DOWN'],
        ['X DL', 'X DR', 'X DL', 'X DL'],
      ]) {
        final lines = await linesOf([
          for (var page = 1; page <= 2; page++)
            [
              for (final (i, note) in column.indexed) ...[
                margin(note),
                body(
                  '${i.isEven ? 'ANNA' : 'BEN'}. Speech $i on page $page.',
                  left: 0.29,
                ),
              ],
            ],
        ]);
        expect(lines, [
          for (var page = 1; page <= 2; page++)
            for (var i = 0; i < column.length; i++)
              '${i.isEven ? 'ANNA' : 'BEN'}: Speech $i on page $page.',
        ], reason: '$column');
      }
    });
  });
}
