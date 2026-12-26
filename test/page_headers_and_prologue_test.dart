import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every line in order: "NAME: speech", or the header or direction itself.
List<String> linesOf(String text) => [
  for (final l in ScriptParser().parse(text).lines)
    l.lineType == LineType.dialogue ? '${l.character}: ${l.text}' : l.text,
];

List<ScriptLine> dialogueOf(ParsedScript script) =>
    script.lines.where((l) => l.lineType == LineType.dialogue).toList();

void main() {
  group('an act or scene printed again at the top of a page', () {
    for (final (first, again) in [
      ('ACT I', 'ACT I'),
      ('ACT I', 'ACT i'),
      ('ACT I', 'Act 1.'),
      ('ACT I', 'ACT I 45'),
      ('ACT I', '45 ACT I'),
      ('ACT THE FIRST.', 'ACT I'),
      ('ACT I. The garden', 'ACT I'),
      ('ACT I. The garden', 'ACT I. THE GARDEN'),
      ('Act 1, Scene 2', 'ACT I, SCENE II'),
      ('Act 1, Scene 2', 'Act 1, Scene 2 17'),
      ('ACT I\nSCENE II. The garden', 'SCENE II'),
      ('ACT I\nSCENE II', 'ACT I, SCENE 2'),
      ('ACT I\nSCENE II', 'ACT I'),
    ]) {
      test('$again, after $first', () {
        final script = ScriptParser().parse(
          '$first\nANNA. Good day. How do you\n$again\nlike my play?\n'
          'BEN. I am nervous.\nANNA. So am I.\nBEN. Hush.',
        );
        expect(
          [for (final l in dialogueOf(script)) '${l.character}: ${l.text}'],
          [
            'ANNA: Good day. How do you like my play?',
            'BEN: I am nervous.',
            'ANNA: So am I.',
            'BEN: Hush.',
          ],
        );
        expect({
          for (final l in dialogueOf(script)) (l.act, l.scene),
        }, hasLength(1));
        expect(
          script.lines.where((l) => l.lineType == LineType.header),
          hasLength(1),
        );
      });
    }

    test('another act or scene still starts', () {
      final script = ScriptParser().parse('''
ACT I
SCENE I
ANNA. One.
SCENE II
BEN. Two.
ACT II
SCENE II
ANNA. Three.
ACT II, SCENE III
BEN. Four.
ACT I. An epilogue
ANNA. Five.
''');
      expect(
        [for (final l in dialogueOf(script)) '${l.act}/${l.scene}: ${l.text}'],
        [
          'ACT I/SCENE I: One.',
          'ACT I/SCENE II: Two.',
          'ACT II/SCENE II: Three.',
          'ACT II/SCENE III: Four.',
          'ACT I. An epilogue/: Five.',
        ],
      );
    });

    test('an act or scene added with a letter', () {
      final script = ScriptParser().parse(
        'ACT I\nANNA. One.\nACT IB\nBEN. Two.\nSCENE 3\nANNA. Three.\n'
        'SCENE 3A\nBEN. Four.\nSCENE IIB\nANNA. Five.\nACT 2A\nBEN. Six.\n'
        'ACT 2B, SCENE 1C\nANNA. Seven.\nand they\nact via the door.',
      );
      expect(
        [for (final l in dialogueOf(script)) '${l.act}/${l.scene}: ${l.text}'],
        [
          'ACT I/: One.',
          'ACT IB/: Two.',
          'ACT IB/SCENE 3: Three.',
          'ACT IB/SCENE 3A: Four.',
          'ACT IB/SCENE IIB: Five.',
          'ACT 2A/: Six.',
          'ACT 2B/SCENE 1C: Seven. and they act via the door.',
        ],
      );
    });

    test('ACT III that a scan reads as "ACT in"', () {
      expect(
        linesOf(
          'ACT ii\nANNA. One.\nACT n\nTwo.\nACT in\nBEN. Three.\n'
          'ACT III\nFour.\nANNA. Five.\nBEN. Six.',
        ),
        [
          'ACT ii',
          'ANNA: One. Two.',
          'ACT in',
          'BEN: Three. Four.',
          'ANNA: Five.',
          'BEN: Six.',
        ],
      );
    });

    test('inside a direction that wraps', () {
      expect(
        linesOf(
          'ACT I\nANNA. Oh! [She takes\nACT I\nthe lamp] Is it you?\n'
          'BEN. Yes.\n(He sits\nACT I\ndown.)\nANNA. Ah.',
        ),
        [
          'ACT I',
          'ANNA: Oh! [She takes the lamp] Is it you?',
          'BEN: Yes.',
          '(He sits down.)',
          'ANNA: Ah.',
        ],
      );
    });
  });

  test('a line of a speech that starts with "act in" or "scene in"', () {
    expect(
      linesOf(
        'ACT I\nANNA. You must\nact in haste, as in the\nscene in the '
        'garden.\nBEN. I will.\nANNA. Good.\nBEN. Yes.',
      ),
      [
        'ACT I',
        'ANNA: You must act in haste, as in the scene in the garden.',
        'BEN: I will.',
        'ANNA: Good.',
        'BEN: Yes.',
      ],
    );
  });

  group('what stands before the first act', () {
    test('the prologue of Romeo and Juliet is in the script', () {
      final script = ScriptParser().parse(
        File(
          'sample-scripts/shakespeare_romeo_and_juliet.txt',
        ).readAsStringSync(),
      );
      final first = dialogueOf(script).first;
      expect(first.character, 'CHORUS');
      expect(first.text, startsWith('Two households, both alike in dignity,'));
      expect(first.text, endsWith('our toil shall strive to mend.'));
      expect(dialogueOf(script)[1].text, contains('carry coals'));
      expect(
        script.lines.where((l) => l.text == 'ACT I'),
        hasLength(1),
        reason: 'the contents list stays out',
      );
    });

    const play = 'ANNA. Good day.\nBEN. Good day.\nANNA. Sit.\nBEN. Thanks.\n';
    const spoken = [
      'ANNA: Good day.',
      'BEN: Good day.',
      'ANNA: Sit.',
      'BEN: Thanks.',
    ];

    test('a prologue between the cast list and the only first act', () {
      expect(
        linesOf(
          'THE PLAY\n\nDRAMATIS PERSONAE\nANNA, a girl.\nBEN, a boy.\n\n'
          'PROLOGUE\n\nCHORUS. Two households.\n\nACT I\n$play',
        ),
        ['CHORUS: Two households.', 'ACT I', ...spoken],
      );
    });

    test('a cast list between the prologue and the first act', () {
      expect(
        linesOf(
          'PROLOGUE\n\nCHORUS. Two households.\n\n'
          'DRAMATIS PERSONAE\nANNA. A girl.\nBEN. A boy.\n\nACT I\n$play',
        ),
        ['CHORUS: Two households.', 'ACT I', ...spoken],
      );
    });

    test('the first of two prologues, when only that one has speakers', () {
      expect(
        linesOf(
          'DRAMATIS PERSONAE\nANNA, a girl.\n\nPROLOGUE\n\n'
          'CARL. A vile hand!\nDORA. He means his fee.\n\nPrologue\n'
          'SPOKEN ON THE TENTH NIGHT, BY MRS. COLE.\n\nOur suit is over.\n'
          '\nACT I\n$play',
        ),
        ['CARL: A vile hand!', 'DORA: He means his fee.', 'ACT I', ...spoken],
      );
    });

    test('a prologue nobody is named for is left out, as before', () {
      expect(
        linesOf(
          'CHARACTERS\nANNA\nBEN\n\nPROLOGUE\n\nSpoken by Mr. Cole.\n\n'
          'Of those few fools.\n\nACT I\n$play',
        ),
        ['ACT I', ...spoken],
      );
    });

    test('a contents list and a cast list are left out', () {
      expect(
        linesOf(
          'CONTENTS\nPROLOGUE\nACT I\nACT II\n\nDRAMATIS PERSONAE\n'
          'ANNA. A girl.\nBEN. A boy.\n\nACT I\n$play\nACT II\n$play',
        ),
        ['ACT I', ...spoken, 'ACT II', ...spoken],
      );
    });

    test('the first page is kept when ACT I is printed on every page', () {
      expect(
        linesOf(
          'ACT I\n${play}ACT I\nCARL. Hello.\nANNA. Carl!\n'
          'ACT I\nCARL. Yes.\nACT II\n$play',
        ),
        [
          'ACT I',
          ...spoken,
          'CARL: Hello.',
          'ANNA: Carl!',
          'CARL: Yes.',
          'ACT II',
          ...spoken,
        ],
      );
      // One long speech on the first page.
      expect(
        linesOf('ACT I\nANNA. A long\nACT I\nspeech.\nACT I\nBEN. Yes.\n$play'),
        ['ACT I', 'ANNA: A long speech.', 'BEN: Yes.', ...spoken],
      );
    });
  });

  group('acts with their number in words', () {
    const talk = 'ANNA. Yes.\nBEN. No.\nANNA. Why?\nBEN. So.\n';

    test('ACT ONE, Act Two and SCENE ONE start an act and a scene', () {
      final script = ScriptParser().parse(
        'ACT ONE\n\nSCENE ONE\n$talk\nSCENE TWO\n$talk\nAct Two: The Garden\n$talk'
        'ANNA. He said that\nact one of them must learn.\n',
      );
      expect(
        [
          for (final s in script.scenes)
            (s.act, s.endLineIndex - s.startLineIndex),
        ],
        [('ACT ONE', 3), ('ACT ONE', 3), ('Act Two: The Garden', 5)],
      );
      expect(script.lines.last.text, contains('act one of them must learn'));
    });

    test('FIRST ACT is no character, and the list above it is left out', () {
      final script = ScriptParser().parse(
        'THE SCENES OF THE PLAY\n\nACT I. Morning-room\nACT II. The Garden\n\n'
        'TIME: The Present\n\nFIRST ACT\n\nSCENE\n\nA room.\n\n$talk\n'
        'SECOND ACT\n\nSCENE\n\nA garden.\n\n$talk',
      );
      expect(
        [for (final s in script.scenes) s.act],
        ['ACT FIRST', 'ACT SECOND'],
      );
      expect(script.characters.map((c) => c.name), ['ANNA', 'BEN']);
    });

    test('the first of two plays in one file stays', () {
      final script = ScriptParser().parse(
        'ACT I\n${talk * 6}\nACT II\n$talk\nACT I\n$talk\nACT II\n$talk',
      );
      expect(script.lines.where((l) => l.character == 'ANNA'), hasLength(18));
    });
  });

  test('the place of a scene without a number is no speech', () {
    final lines = ScriptParser()
        .parse('''
ACT I

MISS HARDCASTLE. Allons.

SCENE--An Alehouse Room. Several shabby Fellows with punch and
tobacco. TONY at the head of the table.

TONY. Hurrah!
MISS HARDCASTLE. Oh.
TONY. There was a
scene--an ugly one.
MISS HARDCASTLE. Ah.
''')
        .lines
        .skip(1);
    expect(
      [for (final l in lines) (l.character, l.text)],
      [
        ('MISS HARDCASTLE', 'Allons.'),
        (
          '',
          'SCENE--An Alehouse Room. Several shabby Fellows with punch and '
              'tobacco. TONY at the head of the table.',
        ),
        ('TONY', 'Hurrah!'),
        ('MISS HARDCASTLE', 'Oh.'),
        ('TONY', 'There was a scene--an ugly one.'),
        ('MISS HARDCASTLE', 'Ah.'),
      ],
    );
  });
}
