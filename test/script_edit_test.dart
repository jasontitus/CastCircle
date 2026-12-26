import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/script_editor/script_edit.dart';
import 'package:flutter_test/flutter_test.dart';

ScriptLine line(
  String id,
  int order,
  String character, {
  List<String> shared = const [],
  LineType type = LineType.dialogue,
}) => ScriptLine(
  id: id,
  act: 'ACT I',
  scene: 'Scene 1',
  lineNumber: order,
  orderIndex: order,
  character: character,
  text: 'Text of $id',
  lineType: type,
  multiCharacters: shared,
);

void main() {
  final script = ParsedScript(
    title: 'Play',
    lines: [
      line('a', 1, 'ANNA'),
      line('b', 2, 'BEN'),
      line('c', 3, 'BEN, CARA', shared: ['BEN', 'CARA']),
      line('d', 4, '', type: LineType.stageDirection),
      line('e', 5, 'DAN', type: LineType.song),
    ],
    characters: const [
      ScriptCharacter(
        name: 'BEN',
        colorIndex: 0,
        lineCount: 2,
        gender: CharacterGender.male,
      ),
      ScriptCharacter(name: 'ANNA', colorIndex: 1, lineCount: 1),
      ScriptCharacter(name: 'CARA', colorIndex: 2, lineCount: 1),
      ScriptCharacter(name: 'DAN', colorIndex: 3, lineCount: 1),
    ],
    scenes: const [
      ScriptScene(
        id: 's1',
        act: 'ACT I',
        sceneName: 'Scene 1',
        location: '',
        description: '',
        startLineIndex: 0,
        endLineIndex: 4,
        characters: ['ANNA', 'BEN', 'CARA'],
      ),
    ],
    rawText: '',
  );

  Map<String, int> counts(ParsedScript s) => {
    for (final c in s.characters) c.name: c.lineCount,
  };

  test('someone who only speaks in a shared line stays in the cast', () {
    final edited = rebuildScript(script, [
      for (final l in script.lines) l.id == 'a' ? l.copyWith(text: 'New') : l,
    ]);
    expect(counts(edited), {'BEN': 2, 'ANNA': 1, 'CARA': 1, 'DAN': 1});
    expect(edited.scenes.single.characters, ['ANNA', 'BEN', 'CARA']);
  });

  test('genders survive an edit and follow a rename', () {
    final renamed = rebuildScript(
      script,
      [
        for (final l in script.lines)
          l.copyWith(
            character: l.character.replaceAll('BEN', 'BENEDICK'),
            multiCharacters: [
              for (final c in l.multiCharacters) c == 'BEN' ? 'BENEDICK' : c,
            ],
          ),
      ],
      renamedFrom: 'BEN',
      renamedTo: 'BENEDICK',
    );
    expect(renamed.characters.first.name, 'BENEDICK');
    expect(renamed.characters.first.gender, CharacterGender.male);
  });

  test('an inserted line never shares its stored position', () {
    // The database sorts by orderIndex, so a tie could swap the halves of a
    // split line with the line after it.
    final lines = [
      script.lines[0],
      script.lines[1],
      script.lines[1].copyWith(id: 'b2', orderIndex: 3),
      ...script.lines.skip(2),
    ];
    final edited = rebuildScript(script, lines);
    expect(edited.lines.map((l) => l.orderIndex), [1, 2, 3, 4, 5, 6]);
    expect(edited.lines.map((l) => l.id), ['a', 'b', 'b2', 'c', 'd', 'e']);
  });

  test('deleting leaves the other stored positions alone', () {
    final edited = rebuildScript(script, script.lines.sublist(2));
    expect(edited.lines.map((l) => l.orderIndex), [3, 4, 5]);
  });

  test('deleting every line leaves an empty script', () {
    final edited = rebuildScript(script, const []);
    expect(edited.characters, isEmpty);
    expect(edited.scenes, isEmpty);
  });
}
