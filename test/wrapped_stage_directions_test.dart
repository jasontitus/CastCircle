import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every line in order: "NAME: speech", or "(direction)" as it was written.
List<String> linesOf(String text) => [
  for (final l in ScriptParser().parse(text).lines)
    if (l.lineType == LineType.dialogue)
      '${l.character}: ${l.text}'
    else if (l.lineType == LineType.stageDirection)
      l.text,
];

void main() {
  group('a direction in parentheses that wraps', () {
    test('a scene shift does not repeat the speech before it', () {
      expect(
        linesOf('''
ACT I
JANE. He is gone.
ELIZABETH. Well...
(Shift begins into Netherfield drawing room, which appears
on the other side of the stage.)
JANE. He is most attentive.
'''),
        [
          'JANE: He is gone.',
          'ELIZABETH: Well...',
          '(Shift begins into Netherfield drawing room, which appears '
              'on the other side of the stage.)',
          'JANE: He is most attentive.',
        ],
      );
    });

    test('one that never closes does not repeat it either', () {
      expect(linesOf('ANNA. Good night.\nBEN. Good night.\n(The lights go'), [
        'ANNA: Good night.',
        'BEN: Good night.',
        '(The lights go',
      ]);
      expect(
        linesOf('ANNA. Good night.\n(Shift begins into the garden\nBEN. Ah.'),
        ['ANNA: Good night.', '(Shift begins into the garden', 'BEN: Ah.'],
      );
    });
  });
}
