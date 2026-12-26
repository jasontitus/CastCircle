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
      // As a name on its own line it would keep the speaker after a bracketed
      // exit, so this checks that the headings are not counted as names.
      final script = ScriptParser().parse(
        'ACT 1\nSCENE 1\nANNA. Hello.\n[Exit.]\nA street at night.',
      );
      expect(
        script.lines.where((l) => l.lineType == LineType.dialogue).length,
        1,
      );
    });
  });
}
