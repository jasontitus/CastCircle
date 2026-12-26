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

  group('a direction in brackets that wraps', () {
    test('in the middle of a speech', () {
      expect(
        linesOf('''
EFIMOVNA. Over seventy years, little father.

KUSMA. You’ll soon come to crow’s years. [Looks at
BORTSOV] And what sort of a raisin is this? [Staring at BORTSOV] Sir!
[BORTSOV recognizes KUSMA and retires in confusion to a corner of the
room, where he sits on a bench] Semyon Sergeyevitch! Is that you?

BORTSOV. Be quiet!
'''),
        [
          'EFIMOVNA: Over seventy years, little father.',
          'KUSMA: You’ll soon come to crow’s years. [Looks at BORTSOV] And '
              'what sort of a raisin is this? [Staring at BORTSOV] Sir! '
              '[BORTSOV recognizes KUSMA and retires in confusion to a corner '
              'of the room, where he sits on a bench] Semyon Sergeyevitch! Is '
              'that you?',
          'BORTSOV: Be quiet!',
        ],
      );
    });

    test('on lines of its own', () {
      expect(
        linesOf('''
PRINCE.
Once more, on pain of death, all men depart.

 [_Exeunt Prince and Attendants; Capulet, Lady Capulet, Tybalt,
 Citizens and Servants._]

MONTAGUE.
Who set this ancient quarrel new abroach?
'''),
        [
          'PRINCE: Once more, on pain of death, all men depart.',
          '[_Exeunt Prince and Attendants; Capulet, Lady Capulet, Tybalt, '
              'Citizens and Servants._]',
          'MONTAGUE: Who set this ancient quarrel new abroach?',
        ],
      );
    });

    test('behind a name, over a page number and a blank line', () {
      expect(
        linesOf(
          'ANNA. Well?\nBEN [Turning away from her, he looks at\n\n12\n\n'
          'the sea] Yes.\nANNA. Hm.\nBEN. What?',
        ),
        [
          'ANNA: Well?',
          'BEN: [Turning away from her, he looks at the sea] Yes.',
          'ANNA: Hm.',
          'BEN: What?',
        ],
      );
    });

    test('a bracket that never closes takes nothing with it', () {
      expect(
        linesOf(
          'ANNA. Is it for me? [I.4 -HIL A leter for Miss\nThank you.\n'
          'BEN. No. [Aside] Yes.\nANNA. Oh.',
        ),
        [
          'ANNA: Is it for me? Thank you.',
          'BEN: No. [Aside] Yes.',
          'ANNA: Oh.',
        ],
      );
    });
  });

  test('a direction in parentheses behind a name that wraps', () {
    expect(
      linesOf('''
Oswald. And the dread of it.

Mrs. Alving (who has listened anxiously to him, gets up with a
cry). Oh, you must not go.

Mrs. Alving. Stay.

Oswald. No.
'''),
      [
        'OSWALD: And the dread of it.',
        'MRS. ALVING: Oh, you must not go.',
        'MRS. ALVING: Stay.',
        'OSWALD: No.',
      ],
    );
  });

  test('a speech goes on after a direction in brackets', () {
    expect(
      linesOf('''
FAUSTUS. Jerome's Bible, Faustus; view it well.
[Reads.]
Stipendium peccati mors est. Ha!

WAGNER. Sir?
[Exit
WAGNER.]
FAUSTUS. The reward of sin is death.

WAGNER. Sir?

FAUSTUS. That's hard.
'''),
      [
        "FAUSTUS: Jerome's Bible, Faustus; view it well.",
        '[Reads.]',
        'FAUSTUS: Stipendium peccati mors est. Ha!',
        'WAGNER: Sir?',
        '[Exit WAGNER.]',
        'FAUSTUS: The reward of sin is death.',
        'WAGNER: Sir?',
        "FAUSTUS: That's hard.",
      ],
    );
  });

  test('the direction before a colon is kept, wrapped or not', () {
    final lines = ScriptParser().parse('''
LIGNIÈRE (to Christian): 'Tis the tavern-keeper.
RAGUENEAU (dressed in the Sunday clothes of a pastry-cook,
going up quickly to Lignière): Sir, have you seen him?
LIGNIÈRE (aside):
No.
''').lines;
    expect(
      [for (final l in lines) (l.character, l.stageDirection, l.text)],
      [
        ('LIGNIÈRE', 'to Christian', "'Tis the tavern-keeper."),
        (
          'RAGUENEAU',
          'dressed in the Sunday clothes of a pastry-cook, going up quickly '
              'to Lignière',
          'Sir, have you seen him?',
        ),
        ('LIGNIÈRE', 'aside', 'No.'),
      ],
    );
  });
}
