import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_import_service.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// The demo is the first thing a new user sees, and it ships inside the app —
/// a broken demo asset can't be fixed without a release. These assertions are
/// about the SHAPE a demo needs: short enough to finish, cast-able by one
/// person, and structured so scene selection and cue practice both have
/// something to show.
void main() {
  late ParsedScript script;

  setUpAll(() async {
    final file = File('assets/demo/hamlet_demo.txt');
    expect(
      file.existsSync(),
      isTrue,
      reason:
          'assets/demo/hamlet_demo.txt is missing — regenerate it with '
          'python3 scripts/make-demo-script.py',
    );
    script = await ScriptImportService().importFromText(
      file.readAsStringSync(),
      title: 'Hamlet (Demo)',
    );
  });

  test('parses into dialogue, characters and scenes', () {
    expect(script.lines, isNotEmpty);
    expect(script.characters, isNotEmpty);
    expect(
      script.scenes.length,
      greaterThanOrEqualTo(2),
      reason:
          'two scenes is the point — one scene has no scene picker to '
          'demonstrate',
    );
  });

  test('stays small enough to be a demo', () {
    final dialogue = script.lines
        .where((l) => l.lineType == LineType.dialogue)
        .length;
    expect(
      dialogue,
      greaterThan(60),
      reason: 'too short to show a rehearsal loop',
    );
    expect(
      dialogue,
      lessThan(400),
      reason: 'a demo longer than this is a play, not a demo',
    );
    expect(
      script.characters.length,
      lessThanOrEqualTo(14),
      reason:
          'the cast screen greets the user with "N characters need '
          'actors" — keep N approachable',
    );
  });

  test('has the parts the walkthrough promises', () {
    final names = script.characters.map((c) => c.name.toUpperCase()).toSet();
    expect(names, contains('HAMLET'));
    // A scene where the user's character trades short lines with someone else
    // is what makes Cue mode legible on first use.
    expect(names, contains('HORATIO'));
  });

  test('the cast is gendered correctly', () {
    // The demo is the first thing anyone hears, and voices are assigned from
    // these. Before role words were understood, nine of eleven parts —
    // including the KING — were female, so the demo opened with the King of
    // Denmark in a woman's voice.
    const expected = {
      'HAMLET': CharacterGender.male,
      'HORATIO': CharacterGender.male,
      'KING': CharacterGender.male,
      'QUEEN': CharacterGender.female,
      'POLONIUS': CharacterGender.male,
      'OPHELIA': CharacterGender.female,
      'BARNARDO': CharacterGender.male,
      'FRANCISCO': CharacterGender.male,
      'MARCELLUS': CharacterGender.male,
      'ROSENCRANTZ': CharacterGender.male,
      'GUILDENSTERN': CharacterGender.male,
    };
    for (final c in script.characters) {
      final want = expected[c.name.toUpperCase()];
      expect(
        want,
        isNotNull,
        reason:
            '${c.name} is in the demo but not in this table — if the '
            'demo script changed, update the expectation',
      );
      expect(c.gender, want, reason: c.name);
    }
  });

  test('no print markup reaches the screen or the voice', () {
    // The source is a Gutenberg transcription: directions are written
    // [_Exit._], and the demo used to show the underscores and print
    // "[_To Ophelia._]" in the middle of Polonius's line.
    for (final line in script.lines) {
      expect(line.text, isNot(contains('_')), reason: line.text);
      if (line.lineType != LineType.dialogue) continue;
      final spoken = TtsService.stripStageDirections(line.text);
      expect(spoken, isNot(contains(RegExp(r'[\[\]()_]'))), reason: line.text);
      expect(spoken, isNotEmpty, reason: line.text);
    }
  });

  test('directions inside a speech are kept as directions, not spoken', () {
    final aside = script.lines.singleWhere(
      (l) => l.character.toUpperCase() == 'KING' && l.text.contains('too true'),
    );
    expect(TtsService.stripStageDirections(aside.text), startsWith('O ’tis'));
    final toOphelia = script.lines.singleWhere(
      (l) => l.text.contains('We will bestow ourselves'),
    );
    expect(
      TtsService.stripStageDirections(toOphelia.text),
      contains('ourselves.— Read on this book'),
    );
  });

  test('words the voice is known to mispronounce are spelled so it does '
      'not', () {
    // "re-deliver" was read as "ray deliver": the pronunciation dictionary
    // has "re" only as the musical note. Folger prints "redeliver".
    final line = script.lines.singleWhere(
      (l) => l.text.contains('remembrances of yours'),
    );
    expect(line.character.toUpperCase(), 'OPHELIA');
    expect(line.text, contains('longed long to redeliver.'));
    final spoken = script.lines.where((l) => l.lineType == LineType.dialogue);
    for (final l in spoken) {
      expect(l.text, isNot(contains(RegExp(r'\bre-', caseSensitive: false))));
    }
  });

  test('the script is the one that was checked against the editions', () {
    // 121 lines, 11 parts, word for word against Gutenberg #1524 and
    // compared with Folger and MIT (2026-10-10). A different count means
    // the text or the importer changed and needs checking again.
    expect(script.lines, hasLength(121));
    expect(script.characters, hasLength(11));
    expect(
      script.lines.where((l) => l.character.toUpperCase() == 'OPHELIA'),
      hasLength(13),
    );
    expect(
      script.lines
          .singleWhere((l) => l.text == 'It would be spoke to.')
          .character
          .toUpperCase(),
      'BARNARDO',
    );
  });

  test('the bundled file is what the generator produces', () {
    final generated = Process.runSync('python3', [
      'scripts/make-demo-script.py',
      '--check',
    ]);
    expect(
      generated.exitCode,
      0,
      reason: '${generated.stdout}${generated.stderr}',
    );
  });

  test('every dialogue line has a speaker', () {
    final orphans = script.lines
        .where((l) => l.lineType == LineType.dialogue && l.character.isEmpty)
        .toList();
    expect(
      orphans,
      isEmpty,
      reason:
          '${orphans.length} dialogue lines parsed without a character; '
          'they would be unassignable and unspeakable',
    );
  });
}
