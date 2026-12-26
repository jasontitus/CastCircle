import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// Who speaks, and what: "NAME: text" for every spoken line.
List<String> spoken(String text) => [
  for (final l in ScriptParser().parse(text).lines)
    if (l.lineType == LineType.dialogue) '${l.character}: ${l.text}',
];

void main() {
  group('names that are more than plain capitals', () {
    const names = [
      'HORSE-COURSER',
      "O'BRIEN",
      'O’NEILL',
      'SOLDIER 1',
      '1ST WITCH',
      'JEAN-PAUL',
      'JOSÉ',
      'ÉLISE',
      'BJÖRN',
    ];

    for (final (format, cue) in [
      ('NAME. dialogue', (String n) => '$n. '),
      ('NAME: dialogue', (String n) => '$n: '),
      ('NAME (aside): dialogue', (String n) => '$n (aside): '),
      ('NAME. on its own line', (String n) => '$n.\n'),
      ('NAME: on its own line', (String n) => '$n:\n'),
    ]) {
      for (final name in names) {
        test('$format: $name', () {
          final text = [
            'ACT I',
            for (var i = 0; i < 3; i++) ...[
              '${cue('FAUSTUS').replaceFirst(' (aside)', '')}Friend, take him.',
              '${cue(name)}I beseech your worship.',
            ],
          ].join('\n\n');
          expect(spoken(text), [
            for (var i = 0; i < 3; i++) ...[
              'FAUSTUS: Friend, take him.',
              '$name: I beseech your worship.',
            ],
          ]);
        });
      }
    }

    test('a cue right after an entrance is not dropped', () {
      expect(
        spoken('''
ACT I

FAUSTUS. Leave me.

Enter a HORSE-COURSER.

HORSE-COURSER. I beseech your worship.

FAUSTUS. Friend, take him.
'''),
        [
          'FAUSTUS: Leave me.',
          'HORSE-COURSER: I beseech your worship.',
          'FAUSTUS: Friend, take him.',
        ],
      );
    });

    test('a script in which every name has an accent is recognised', () {
      expect(spoken('ÉLISE. Bonjour.\nJOSÉ. Hello.\nÉLISE. Come in.'), [
        'ÉLISE: Bonjour.',
        'JOSÉ: Hello.',
        'ÉLISE: Come in.',
      ]);
    });

    test('numbered roles stay apart, also when one of them says little', () {
      final lines = spoken(
        [
          for (var i = 0; i < 4; i++) 'SOLDIER 1. Halt, number $i.',
          'SOLDIER 2. Who goes there?',
        ].join('\n'),
      );
      expect(lines.last, 'SOLDIER 2: Who goes there?');
    });

    test('two spellings of one apostrophe are one person', () {
      expect(spoken("O'BRIEN. One.\nANNA. Two.\nO’BRIEN. Three."), [
        "O'BRIEN: One.",
        'ANNA: Two.',
        "O'BRIEN: Three.",
      ]);
    });

    test('a shared cue is split into its people', () {
      final script = ScriptParser().parse(
        "O'BRIEN. One.\nJEAN-PAUL. Two.\nO'BRIEN AND JEAN-PAUL. Three.",
      );
      expect(script.lines.last.multiCharacters, ["O'BRIEN", 'JEAN-PAUL']);
    });

    test('a speech that starts with a shout keeps its speaker', () {
      expect(spoken("ANNA. DON'T. Come back.\nBEN. No."), [
        "ANNA: DON'T. Come back.",
        'BEN: No.',
      ]);
    });

    test('a note and the rest of a list are not people', () {
      expect(
        spoken('''
DIRECTOR'S NOTE: Speak up.
ANNA. Hello.
[Enter LADY
BASILDON, MRS. MARCHMONT, MR. COLE and BEN.]
BEN. Good evening.
''').where((l) => !l.startsWith('ANNA') && !l.startsWith('BEN')),
        isEmpty,
      );
    });

    test('a numbered act heading does not decide the format', () {
      // Counted as names, the headings would make this a script with names on
      // their own line, and the second line of the speech a cue.
      final script = ScriptParser().parse(
        'ACT 1\nSCENE 1\nANNA. My name is\nANNA\nand not Hannah.',
      );
      expect(
        script.lines.where((l) => l.lineType == LineType.dialogue).length,
        1,
      );
    });
  });

  group('names alone on a line, without a period', () {
    for (final name in [
      'MRS. BENNET',
      'MR. LOYAL',
      'SOLDIER 1',
      "O'BRIEN",
      'JEAN-PAUL',
      'JOSÉ',
    ]) {
      test(name, () {
        expect(
          spoken('''
ACT I

DORINE
He is occupied.

$name
I am not by way of being unwelcome here.

DORINE
Your name, then?
'''),
          [
            'DORINE: He is occupied.',
            '$name: I am not by way of being unwelcome here.',
            'DORINE: Your name, then?',
          ],
        );
      });
    }

    test(
      'a numbered role that opens a scene is not taken for a page number',
      () {
        expect(
          spoken('''
SCENE 1

SOLDIER 1
Halt!

SOLDIER 2
Who goes there?

SOLDIER 1
A friend.
'''),
          [
            'SOLDIER 1: Halt!',
            'SOLDIER 2: Who goes there?',
            'SOLDIER 1: A friend.',
          ],
        );
      },
    );

    test('a shared cue is one when its people have lines of their own', () {
      expect(
        spoken(
          'MACBETH\nWho is there?\n\nLENNOX\nGood morrow.\n\n'
          'MACBETH, LENNOX\nWhat is the matter?',
        ),
        [
          'MACBETH: Who is there?',
          'LENNOX: Good morrow.',
          'MACBETH, LENNOX: What is the matter?',
        ],
      );
    });

    test('every title with a period', () {
      for (final title in [
        'MR',
        'MRS',
        'MS',
        'DR',
        'REV',
        'PROF',
        'CAPT',
        'ST',
      ]) {
        for (final end in ['. ', '\n', ': ']) {
          expect(
            spoken(
              'ANNA${end}Hello.\n$title. COLE${end}Good day.\n'
              'ANNA${end}Come in.\n$title. COLE${end}Thank you.\nANNA${end}No.',
            ),
            contains('$title. COLE: Good day.'),
          );
        }
      }
    });

    test('the people listed above a scene do not speak', () {
      expect(
        spoken('''
DAMIS
Good day.

DORINE
Good day.

SCENE II

DAMIS, DORINE

DAMIS
Who goes there?

SCENE III

DORINE, MR. LOYAL

MR. LOYAL
Good day, good sister.
'''),
        [
          'DAMIS: Good day.',
          'DORINE: Good day.',
          'DAMIS: Who goes there?',
          'MR. LOYAL: Good day, good sister.',
        ],
      );
    });

    test('the name under a letter that is read out is no cue', () {
      expect(
        spoken(
          'HAMLET\nTo be.\n\nKING\n‘High and mighty, first asking\n'
          'your pardon.\nHAMLET.’\nWhat should this mean?',
        ),
        [
          'HAMLET: To be.',
          'KING: ‘High and mighty, first asking your pardon. HAMLET.’ What should this mean?',
        ],
      );
    });

    test('a page header with its number is no character', () {
      final text = [
        for (var page = 1; page <= 12; page++) ...[
          'HAMLET $page',
          'and this goes on from the page before.',
          'HAMLET',
          'Words number $page, and more',
          'HORATIO',
          'My lord, I came to see you',
        ],
      ].join('\n');
      expect(
        ScriptParser().parse(text).characters.map((c) => c.name),
        unorderedEquals(['HAMLET', 'HORATIO']),
      );
    });

    test('the title of the play above an act heading is no character', () {
      expect(
        spoken(
          'THE SEAGULL\n\nA PLAY\n\nACT I\n\nNINA\nHello.\n\nMASHA\nHello.',
        ),
        ['NINA: Hello.', 'MASHA: Hello.'],
      );
    });

    test('the title on every page is no character', () {
      final text = [
        for (var page = 1; page <= 9; page++) ...[
          if (page.isEven) 'THE SEAGULL\n$page' else '$page\nTHE SEAGULL',
          'so it went on.',
          'NINA\nHello.',
          'MASHA\nHello.',
        ],
      ].join('\n');
      expect(
        ScriptParser().parse(text).characters.map((c) => c.name),
        unorderedEquals(['NINA', 'MASHA']),
      );
    });

    test('a character whose name heads every page keeps the speeches', () {
      final text = [
        for (var page = 1; page <= 40; page++) ...[
          if (page.isEven) 'MACBETH\n\n$page' else '$page\n\nMACBETH',
          for (final name in [
            ['MACBETH', 'BANQUO', 'ROSS'][page % 3],
            ['BANQUO', 'ROSS', 'MACBETH'][page % 3],
          ])
            '$name\nThis is what I say on page $page.',
        ],
      ].join('\n\n');
      expect(
        {
          for (final c in ScriptParser().parse(text).characters)
            c.name: c.lineCount,
        },
        {'MACBETH': 26, 'BANQUO': 27, 'ROSS': 27},
      );
    });

    test('a narrator who opens every scene is a character', () {
      final lines = spoken(
        [
          for (var scene = 1; scene <= 6; scene++)
            'SCENE $scene\n\nNARRATOR\nThis is day $scene.\n\n'
                'ANNA\nIt is.\n\nBEN\nSo it is.',
        ].join('\n\n'),
      );
      expect(lines.where((l) => l.startsWith('NARRATOR: ')), hasLength(6));
    });

    test('a song in capitals is sung by the name above it', () {
      expect(
        spoken('''
ANNA
Sing with me!

ANNA
OH WHAT A BEAUTIFUL MORNING
OH WHAT A BEAUTIFUL DAY

BEN
I'VE GOT A WONDERFUL FEELING
EVERYTHING'S GOING MY WAY
LA LA LA

ANNA
There was a sign.

NO SMOKING

BEN
Was there?

GUARD
STOP!

ANNA
Run.
'''),
        [
          'ANNA: Sing with me!',
          'ANNA: OH WHAT A BEAUTIFUL MORNING OH WHAT A BEAUTIFUL DAY',
          "BEN: I'VE GOT A WONDERFUL FEELING EVERYTHING'S GOING MY WAY LA LA LA",
          'ANNA: There was a sign. NO SMOKING',
          'BEN: Was there?',
          'GUARD: STOP!',
          'ANNA: Run.',
        ],
      );
    });

    test('a shouted line and a numbered part are no characters', () {
      expect(
        spoken('''
PART 1

ANNA
Listen to me.
I WON'T GO
Do you hear?

BEN
Go now.
'''),
        ["ANNA: Listen to me. I WON'T GO Do you hear?", 'BEN: Go now.'],
      );
    });
  });

  group('a direction behind a name on its own line', () {
    test('the cue is recognised and the direction is kept', () {
      final script = ScriptParser().parse('''
ACT V

CLEANTE
Good day.

ORGON
Good day.

CLEANTE (to Orgon)
Surely you must see him.

ORGON (to Cleante)
Perhaps he's come to make it up between us:
How shall I treat him?

MR. LOYAL (to Orgon)
Sir, good-day.
''');
      expect(
        [
          for (final l in script.lines)
            if (l.lineType == LineType.dialogue)
              '${l.character} {${l.stageDirection}} ${l.text}',
        ],
        [
          'CLEANTE {} Good day.',
          'ORGON {} Good day.',
          'CLEANTE {to Orgon} Surely you must see him.',
          "ORGON {to Cleante} Perhaps he's come to make it up between us: "
              'How shall I treat him?',
          'MR. LOYAL {to Orgon} Sir, good-day.',
        ],
      );
    });

    test('a direction alone is not spoken', () {
      expect(
        spoken(
          'ANNA\nHello.\n\nBEN (aside)\n(He sits.)\nWhat now?\n\n'
          'ANNA (to Ben)\n\nBEN\nNothing.',
        ),
        ['ANNA: Hello.', 'BEN: What now?', 'BEN: Nothing.'],
      );
    });

    test('names with a period', () {
      expect(
        spoken(
          'ANNA.\nHello.\n\nBEN. (aside)\nWhat now?\n\n'
          'ANNA (to Ben).\nNothing.',
        ),
        ['ANNA: Hello.', 'BEN: What now?', 'ANNA: Nothing.'],
      );
    });
  });

  group('a direction between the name and the speech', () {
    for (final (name, cue, text) in [
      ('NAME (direction). text', 'MORELL (amused).', 'Ah; but you see.'),
      ('NAME (direction): text', 'MORELL (amused):', 'Ah; but you see.'),
      ('NAME (direction) text', 'MORELL (amused)', 'Ah; but you see.'),
      ('NAME [direction] text', 'MORELL [amused]', 'Ah; but you see.'),
      ('NAME [direction]. text', 'MORELL [amused].', 'Ah; but you see.'),
    ]) {
      test(name, () {
        final lines = spoken(
          'ACT I\n\nCANDIDA. Well?\n\n$cue $text\n\nCANDIDA. Hm.\n\n'
          'PROSERPINE. Oh, is that all?\n\n$cue $text\n\nCANDIDA. Hm.',
        );
        expect(lines, hasLength(6));
        for (final i in [1, 4]) {
          expect(lines[i], startsWith('MORELL: '));
          expect(lines[i], endsWith(text));
        }
      });
    }

    test('the speech starts on the next line, or behind a dash', () {
      expect(
        spoken('''
ACT I

LIZA. I sold flowers.

HIGGINS [slinging the core of the apple decisively into the grate]
Tosh, Eliza.

MORELL (breezily, finishing with the letters and coming close to him).
If you'd like to stay, stay.

LIZA. No.

HIGGINS [quietly]—but I owe so much to you.

MORELL. Ah.
'''),
        [
          'LIZA: I sold flowers.',
          'HIGGINS: [slinging the core of the apple decisively into the grate] '
              'Tosh, Eliza.',
          "MORELL: If you'd like to stay, stay.",
          'LIZA: No.',
          'HIGGINS: [quietly] —but I owe so much to you.',
          'MORELL: Ah.',
        ],
      );
    });

    test('the direction is kept apart from the speech', () {
      final line = ScriptParser()
          .parse('ANNA. Well?\nMORELL (amused). Ah.\nANNA. Hm.')
          .lines[1];
      expect((line.text, line.stageDirection), ('Ah.', 'amused'));
    });

    test('a footnote mark is no direction', () {
      expect(
        spoken(
          'ANNA. I gave him all my\nFLESH AND BLOOD [185] for that.\n'
          'BEN. No.',
        ),
        ['ANNA: I gave him all my FLESH AND BLOOD [185] for that.', 'BEN: No.'],
      );
    });

    test('a cast list with ages is not spoken', () {
      expect(
        spoken(
          'ANNA (30s) - a nurse\nBEN (40s), her brother\n\nACT I\n\n'
          'ANNA. Hello.\nBEN. Hello.\nANNA. Come in.\nBEN. No.\nANNA. Why?',
        ),
        hasLength(5),
      );
    });
  });

  group('title case', () {
    // Enough plain cues to make it a title case script.
    String script(String speeches) =>
        'ACT I\n\nOswald. No, thanks.\n\nRegina. Yes?\n\n$speeches\n\n'
        'Oswald. Come in.\n\nRegina. No.';

    test('names of more than one word', () {
      const names = [
        'Mrs. Alving',
        'Mr. Manders',
        'Mrs Solness',
        'Miss Prism',
        'Lady Bracknell',
        'Dr. Rank',
        'First Gentleman',
        'Jean-Paul',
        'O’Brien',
        'José',
        'Soldier 1',
      ];
      expect(
        spoken(
          script(
            [
              for (final n in [...names, ...names]) '$n. Yes, do.',
            ].join('\n\n'),
          ),
        ),
        [
          'OSWALD: No, thanks.',
          'REGINA: Yes?',
          for (final n in [...names, ...names]) '${n.toUpperCase()}: Yes, do.',
          'OSWALD: Come in.',
          'REGINA: No.',
        ],
      );
    });

    test('two people with the same title stay two', () {
      final script = ScriptParser().parse(
        [
          for (var i = 0; i < 4; i++) ...[
            'Mrs. Alving. Yes, do.',
            'Mrs. Linde. Thank you.',
            'Mr. Alving. No.',
            'Lady. I am a stranger here.',
            'Lady Bracknell. Rise, sir.',
          ],
        ].join('\n\n'),
      );
      expect(
        script.characters.map((c) => '${c.name} ${c.lineCount}'),
        unorderedEquals([
          'MRS. ALVING 4',
          'MRS. LINDE 4',
          'MR. ALVING 4',
          'LADY 4',
          'LADY BRACKNELL 4',
        ]),
      );
    });

    test('an entrance is no character', () {
      expect(
        spoken(script('Enter Ros. Good day.\n\nEnter Ros. Good day.')),
        hasLength(4),
      );
    });

    test('a direction behind the name', () {
      final line = ScriptParser()
          .parse(script('Mrs. Alving (looks up). Yes, do.'))
          .lines[3];
      expect(
        (line.character, line.text, line.stageDirection),
        ('MRS. ALVING', 'Yes, do.', 'looks up'),
      );
    });
  });

  group('a name alone on a line where names share a line with the speech', () {
    test('is a cue when the text above it is finished', () {
      expect(
        spoken('''
ACT I

FREDDY. What's the matter?
LIZA.

Never mind. I spoke to
FREDDY.
He said no.

FREDDY.
OH WHAT A BEAUTIFUL MORNING
OH WHAT A BEAUTIFUL DAY
LIZA. That was nice.
FREDDY. Thanks.
LIZA. Good night.
FREDDY. Stay.
LIZA. No.
FREDDY. Please.
LIZA. No.
'''),
        [
          "FREDDY: What's the matter?",
          'LIZA: Never mind. I spoke to FREDDY. He said no.',
          'FREDDY: OH WHAT A BEAUTIFUL MORNING OH WHAT A BEAUTIFUL DAY',
          'LIZA: That was nice.',
          'FREDDY: Thanks.',
          'LIZA: Good night.',
          'FREDDY: Stay.',
          'LIZA: No.',
          'FREDDY: Please.',
          'LIZA: No.',
        ],
      );
    });

    test('is not one in a list of people', () {
      expect(
        spoken(
          'THE POPE.\nANNA.\nBEN.\nCARL, a servant.\n\nANNA. Hello.\n'
          'BEN. Hello.\nANNA. Come in.\nBEN. No.\nANNA. Why?',
        ),
        hasLength(5),
      );
    });
  });

  test('a title at the end of a line belongs to the name below it', () {
    expect(
      spoken('''
ANNA. I went to see MRS.
BENNET. She was out.
MRS. BENNET. I was in!
ANNA. Dear me.
MRS. BENNET. So.
ANNA. So.
'''),
      [
        'ANNA: I went to see MRS. BENNET. She was out.',
        'MRS. BENNET: I was in!',
        'ANNA: Dear me.',
        'MRS. BENNET: So.',
        'ANNA: So.',
      ],
    );
    expect(
      spoken('''
Regina. Good day, Mr.
Manders. Do sit down.

Manders. Thank you.

Regina. Is it wet?

Manders. Yes.
'''),
      [
        'REGINA: Good day, Mr. Manders. Do sit down.',
        'MANDERS: Thank you.',
        'REGINA: Is it wet?',
        'MANDERS: Yes.',
      ],
    );
  });

  test('title case: a direction with its own period, or a whole line', () {
    final lines = ScriptParser()
        .parse('''
ACT I

Oswald. Oh.

Mrs. Alving (with an uneasy expression.) Oswald, dear.

Oswald. Mother?

Mrs. Alving (walking up and down, and trying to control her agitation).
Nor I. But, what are we to do?

Oswald. Regina (my sister) said so.
''')
        .lines
        .skip(1);
    expect(
      [for (final l in lines) (l.character, l.stageDirection, l.text)],
      [
        ('OSWALD', '', 'Oh.'),
        ('MRS. ALVING', 'with an uneasy expression.', 'Oswald, dear.'),
        ('OSWALD', '', 'Mother?'),
        (
          'MRS. ALVING',
          'walking up and down, and trying to control her agitation',
          'Nor I. But, what are we to do?',
        ),
        ('OSWALD', '', 'Regina (my sister) said so.'),
      ],
    );
  });

  test('a name in italics', () {
    expect(
      spoken('''
_Pros._ Hast thou, spirit, perform'd?

_Ari._ To every article.
_Never_ was I so quick.

_Pros._ My brave spirit!

_Ari._ Sir.

_Pros._ Go.
'''),
      [
        "PROS: Hast thou, spirit, perform'd?",
        'ARI: To every article. _Never_ was I so quick.',
        'PROS: My brave spirit!',
        'ARI: Sir.',
        'PROS: Go.',
      ],
    );
  });

  test('tabs and spaces that do not break are spaces', () {
    expect(
      spoken(
        'ANNA.\tHello there.\nBEN.\u00a0Hello.\nMRS.\u00a0PEEL.\u2003Good day.\n'
        'ANNA.\t\tCome in.\nBEN. No.\nMRS. PEEL. Yes.\r\n\fANNA. So.',
      ),
      [
        'ANNA: Hello there.',
        'BEN: Hello.',
        'MRS. PEEL: Good day.',
        'ANNA: Come in.',
        'BEN: No.',
        'MRS. PEEL: Yes.',
        'ANNA: So.',
      ],
    );
  });

  test('a long run of spaces or blank lines takes no time', () {
    final watch = Stopwatch()..start();
    for (final run in [' ' * 20000, '\n' * 20000, '\n ' * 20000]) {
      expect(
        spoken('Anna. Yes.\n\nBen. No.\n\nAnna.$run(low) So.\nBen. Oh.').last,
        'BEN: Oh.',
      );
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('a telegram and a headline are no characters', () {
    expect(
      spoken('''
ANNA. A telegram came:
FATHER ILL. COME AT ONCE. MOTHER.
BEN. Mine says:
WAR IS OVER. Come home.
ANNA. Dear me.
BEN. Yes.
ANNA. So.
'''),
      [
        'ANNA: A telegram came: FATHER ILL. COME AT ONCE. MOTHER.',
        'BEN: Mine says: WAR IS OVER. Come home.',
        'ANNA: Dear me.',
        'BEN: Yes.',
        'ANNA: So.',
      ],
    );
  });

  test('no line of a speech is dropped', () {
    expect(
      spoken('''
РОМЕО. Но что за блеск я вижу
на балконе?
ANNA. I do not know if
I
want to do it or
no
| x
but I do.
РОМЕО. Она сказала
что-то.
ANNA. Oh.
РОМЕО. О.
'''),
      [
        'РОМЕО: Но что за блеск я вижу на балконе?',
        'ANNA: I do not know if I want to do it or no but I do.',
        'РОМЕО: Она сказала что-то.',
        'ANNA: Oh.',
        'РОМЕО: О.',
      ],
    );
  });

  group('more ways to write a name', () {
    test('a number sign, initials, a title in small letters, an ampersand', () {
      expect(
        spoken('''
ACT I

MAN #1. Halt!
MAN #2. Who goes?
J.B. PRIEST. A friend.
Sir LUCIUS. And I.
Mrs. MALAPROP. And I, sir.
SIR LUCIUS. Good.
ANNA & BEN. We too.

METHUEN & CO. LTD.
'''),
        [
          'MAN #1: Halt!',
          'MAN #2: Who goes?',
          'J.B. PRIEST: A friend.',
          'SIR LUCIUS: And I.',
          'Mrs. MALAPROP: And I, sir.',
          'SIR LUCIUS: Good.',
          'ANNA & BEN: We too. METHUEN & CO. LTD.',
        ],
      );
    });

    test('a misread title is not a character', () {
      final text = [
        for (var i = 0; i < 4; i++) 'MRS. BENNET. Yes.\nMR. BENNET. No.',
        'MKS. BENNET. My dear!',
      ].join('\n');
      expect(spoken(text).last, 'MRS. BENNET: My dear!');
    });
  });

  group('small roles are not merged into others', () {
    test('when the name also stands in the cast list or a speech', () {
      final text = [
        'MARIO, her brother.\n\nACT I\n',
        for (var i = 0; i < 4; i++)
          'MARIA. Yes.\nJOHN. Is Joan here?\nSERVANT. No.',
        'MARIO. It is me.\nJOAN. And me.\nSERVANT 1. Me too.\nMARLA. Oh.',
      ].join('\n');
      final lines = spoken(text);
      expect(lines.sublist(lines.length - 4), [
        'MARIO: It is me.',
        'JOAN: And me.',
        'SERVANT 1: Me too.',
        'MARIA: Oh.',
      ]);
    });

    List<String> cast(Map<String, int> cues) => [
      for (final c
          in ScriptParser()
              .parse(
                [
                  for (final MapEntry(key: name, value: count) in cues.entries)
                    for (var i = 0; i < count; i++) '$name. This is number $i.',
                ].join('\n'),
              )
              .characters)
        '${c.name} ${c.lineCount}',
    ];

    test('a wife with few lines next to her husband', () {
      for (final title in ['LADY', 'MRS.', 'MRS', 'MISS']) {
        expect(cast({'MONTAGUE': 10, '$title MONTAGUE': 2}), [
          'MONTAGUE 10',
          '$title MONTAGUE 2',
        ]);
      }
    });

    test('a title on the same person still merges', () {
      expect(cast({'DARCY': 10, 'MR. DARCY': 2}), ['DARCY 12']);
      expect(cast({'CAPULET': 10, 'LORD CAPULET': 2}), ['CAPULET 12']);
    });

    test('roles named by an ordinary word', () {
      expect(cast({'SECOND WOMAN': 5, 'SECOND MAN': 2}), [
        'SECOND WOMAN 5',
        'SECOND MAN 2',
      ]);
      expect(cast({'OLD GENTLEWOMAN': 5, 'OLD GENTLEMAN': 1}), [
        'OLD GENTLEWOMAN 5',
        'OLD GENTLEMAN 1',
      ]);
      expect(cast({'THIRD WITCH': 5, 'THIRD WATCH': 1}), [
        'THIRD WITCH 5',
        'THIRD WATCH 1',
      ]);
    });

    test('a misread role word still merges', () {
      expect(cast({'SECOND WOMAN': 5, 'SECOND WOMAM': 1}), ['SECOND WOMAN 6']);
    });
  });

  group('roles that begin like a heading', () {
    for (final (format, cue) in [
      ('NAME. dialogue', (String n) => '$n. '),
      ('NAME: dialogue', (String n) => '$n: '),
      ('NAME. on its own line', (String n) => '$n.\n'),
      ('NAME on its own line', (String n) => '$n\n'),
    ]) {
      for (final name in ['STAGE MANAGER', 'AUTHOR']) {
        test('$format: $name', () {
          expect(
            spoken(
              [
                'ACT I',
                for (var i = 0; i < 3; i++) ...[
                  '${cue('EMILY')}Goodbye, world.',
                  '${cue(name)}The morning star gets bright.',
                ],
              ].join('\n\n'),
            ),
            [
              for (var i = 0; i < 3; i++) ...[
                'EMILY: Goodbye, world.',
                '$name: The morning star gets bright.',
              ],
            ],
          );
        });
      }
    }

    test('PROLOGUE and EPILOGUE, who speak once', () {
      for (final gap in [' ', '\n']) {
        expect(
          spoken('''
OPHELIA.${gap}I’ll mark the play.

PROLOGUE.${gap}For us, and for our tragedy.

HAMLET.${gap}Is this a prologue?

OPHELIA.${gap}’Tis brief, my lord.

EPILOGUE.${gap}The play is done.
'''),
          [
            'OPHELIA: I’ll mark the play.',
            'PROLOGUE: For us, and for our tragedy.',
            'HAMLET: Is this a prologue?',
            'OPHELIA: ’Tis brief, my lord.',
            'EPILOGUE: The play is done.',
          ],
        );
      }
    });

    test('PROLOGUE alone on its line, who speaks twice', () {
      expect(
        spoken('''
CONTENTS
EPILOGUE
Act One

ACT V

THESEUS
Let him approach.

PROLOGUE
If we offend, it is with our good will.

LYSANDER
He knows not the stop.

PROLOGUE
Gentles, perchance you wonder at this show.

THESEUS
I wonder if the lion be to speak.

EPILOGUE
The same wood, at night.

LYSANDER
No wonder, my lord.
'''),
        [
          'THESEUS: Let him approach.',
          'PROLOGUE: If we offend, it is with our good will.',
          'LYSANDER: He knows not the stop.',
          'PROLOGUE: Gentles, perchance you wonder at this show.',
          // One heading is no role.
          'THESEUS: I wonder if the lion be to speak. '
              'EPILOGUE The same wood, at night.',
          'LYSANDER: No wonder, my lord.',
        ],
      );
    });

    test('headings, credits and notices are still no roles', () {
      final script = ScriptParser().parse('''
OUR PLAY
AUTHOR: Jane Doe
STAGE MANAGER: Joe Cole
STAGE DIRECTIONS: Keep them short.
STAGE DIRECTIONS: Do not read them.

PROLOGUE.

Spoken by MR. BETTERTON.

Of those few fools who with ill stars are cursed.

PROLOGUE
A street at night.
ANNA. Who is there?
BEN. Me.
ANNA. Come in.

EPILOGUE.
Spoken by ANNA.
ANNA. The play is done.
BEN. Good night.
''');
      expect({for (final c in script.characters) c.name}, {'ANNA', 'BEN'});
    });
  });
}
