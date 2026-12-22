import 'dart:math';

import 'package:castcircle/data/models/script_line_matching.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_script_server.dart';

void main() {
  List<ScriptLine> script(String prefix, List<(String, String)> lines) => [
    for (final (i, (character, text)) in lines.indexed)
      testLine('$prefix$i', text, character: character),
  ];

  List<String> ids(
    List<(String, String)> before,
    List<(String, String)> after,
  ) => [
    for (final line in preserveLineIds(script('o', before), script('n', after)))
      line.id,
  ];

  test('an identical script keeps every id', () {
    final lines = [('A', 'One'), ('B', 'Two'), ('A', 'Three')];
    expect(ids(lines, lines), ['o0', 'o1', 'o2']);
  });

  test('case, spacing and punctuation do not matter', () {
    expect(
      ids([('A', 'To be, or not to be')], [('A', 'To  be or NOT to be!')]),
      ['o0'],
    );
  });

  test('the same words by somebody else are another line', () {
    expect(ids([('A', 'Yes.')], [('B', 'Yes.')]), ['n0']);
  });

  test('repeated lines pair up with the right occurrence', () {
    final before = [
      ('A', 'Yes.'),
      ('B', 'Are you sure?'),
      ('A', 'Yes.'),
      ('B', 'Really?'),
      ('A', 'Yes.'),
    ];
    // The first exchange is cut.
    expect(ids(before, before.sublist(2)), ['o2', 'o3', 'o4']);
    // One more is added at the start.
    expect(ids(before, [('B', 'Hello'), ...before]), [
      'n0',
      'o0',
      'o1',
      'o2',
      'o3',
      'o4',
    ]);
  });

  test('every id is used once', () {
    expect(ids([('A', 'Yes.')], [('A', 'Yes.'), ('A', 'Yes.')]).toSet(), {
      'o0',
      'n1',
    });
  });

  test('a moved passage keeps its ids', () {
    final before = [
      ('A', 'First speech here'),
      ('B', 'Second speech here'),
      ('A', 'Third speech here'),
    ];
    expect(ids(before, [before[2], before[0], before[1]]), ['o2', 'o0', 'o1']);
  });

  test('a corrected typo is the same line, a rewritten one is not', () {
    final before = [
      ('A', 'Start'),
      ('B', 'The quick brwn fox jumps over it'),
      ('A', 'End'),
    ];
    expect(
      ids(before, [
        before[0],
        ('B', 'The quick brown fox jumps over it'),
        before[2],
      ]),
      ['o0', 'o1', 'o2'],
    );
    expect(
      ids(before, [before[0], ('B', 'Something else entirely'), before[2]]),
      ['o0', 'n1', 'o2'],
    );
  });

  test('a long script is matched quickly', () {
    final before = [
      for (var i = 0; i < 4000; i++)
        ('C${i % 9}', i % 5 == 0 ? 'Yes.' : 'Line $i'),
    ];
    final watch = Stopwatch()..start();
    final result = ids(before, [
      ...before.sublist(0, 1000),
      ...before.sublist(1010),
    ]);
    expect(result.where((id) => id.startsWith('n')), isEmpty);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('of several similar lines the first one still free is corrected', () {
    final before = [
      ('A', 'We must go to the old house now'),
      ('B', 'We must go to the old house now'),
      ('A', 'We must go to the old house soon'),
      ('A', 'We must go to the old barn soon'),
    ];
    expect(
      ids(before, [
        ('A', 'We must go to the new house soon'),
        ('A', 'We must go to the new barn soon'),
      ]),
      ['o0', 'o2'],
    );
  });

  test('repeating a word does not make lines alike', () {
    expect(
      ids(
        [('A', 'No and then he left us')],
        [('A', 'No no no no and then')],
      ),
      ['n0'],
    );
  });

  test('replacing a long script by a different one is quick', () {
    List<(String, String)> play(int seed) {
      final random = Random(seed);
      // A few words are very common and most are rare, as in real text.
      String word() => 'w${pow(3000, random.nextDouble()).floor()}';
      return [
        for (var i = 0; i < 6000; i++)
          (
            'C${random.nextInt(4)}',
            [for (var n = 4 + random.nextInt(16); n > 0; n--) word()].join(' '),
          ),
      ];
    }

    final before = script('o', play(1));
    final after = script('n', play(2));
    final watch = Stopwatch()..start();
    matchLineIds(before, after);
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });
}
