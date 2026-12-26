import 'package:flutter_test/flutter_test.dart';
import 'package:castcircle/data/services/stt_service.dart';

void main() {
  group('SttService', () {
    test('is a singleton', () {
      expect(identical(SttService.instance, SttService.instance), true);
    });

    test('isListening is false initially', () {
      expect(SttService.instance.isListening, false);
    });
  });

  group('SttService.matchScore', () {
    test('perfect match returns 1.0', () {
      expect(SttService.matchScore('Hello world', 'hello world'), 1.0);
    });

    test('partial match returns fraction', () {
      expect(
        SttService.matchScore('Hello beautiful world', 'hello world'),
        closeTo(0.666, 0.01),
      );
    });

    test('no match returns 0.0', () {
      expect(SttService.matchScore('Hello world', 'goodbye universe'), 0.0);
    });

    test('empty expected returns 1.0', () {
      expect(SttService.matchScore('', 'anything'), 1.0);
    });

    test('ignores punctuation', () {
      expect(
        SttService.matchScore(
          "It's a fine day, isn't it?",
          'its a fine day isnt it',
        ),
        1.0,
      );
    });

    test('case insensitive', () {
      expect(SttService.matchScore('HELLO WORLD', 'hello world'), 1.0);
    });

    test('handles extra spoken words gracefully', () {
      // Extra words in spoken should not reduce score
      expect(SttService.matchScore('hello', 'hello world goodbye'), 1.0);
    });

    test(
      'ignores parenthetical/bracketed stage directions in the expected line',
      () {
        // The actor says only the dialogue, never the direction — so a perfect
        // delivery of the dialogue should score 1.0 even though the line text
        // contains "(crossing)" / "[aside]".
        expect(
          SttService.matchScore('Hello (crossing) world', 'hello world'),
          1.0,
        );
        expect(
          SttService.matchScore('[aside] He is a fool', 'he is a fool'),
          1.0,
        );
        // Unclosed direction (OCR dropped the ')') running to end of line.
        expect(
          SttService.matchScore(
            'Nothing would delight me more. (MRS. GARDINER and ELIZABETH turn to',
            'nothing would delight me more',
          ),
          1.0,
        );
      },
    );
  });

  group('word boundaries the recognizer draws differently', () {
    test('"Ha, ha! Are you honest?" passes on what the recognizer returns '
        'for it: "Are you honest" (field: 60% on every attempt, so it waited '
        'out the timeout)', () {
      const line = 'Ha, ha! Are you honest?';
      expect(SttService.matchScore(line, 'Are you honest'), 1.0);
      expect(SttService.heardLineEnding(line, 'Are you honest'), isTrue);
      // ...and equally when the laugh is written down, either way.
      expect(SttService.matchScore(line, 'haha are you honest'), 1.0);
      expect(SttService.matchScore(line, 'Ha ha are you honest'), 1.0);
      // The words still have to be said.
      expect(SttService.matchScore(line, 'ha ha'), 0.0);
      expect(SttService.matchScore(line, 'are you'), closeTo(2 / 3, 0.001));
    });

    test('a line that is only laughter is still a line', () {
      expect(SttService.matchScore('Ha, ha!', 'ha ha'), 1.0);
      expect(SttService.matchScore('Ha, ha!', 'what'), 0.0);
    });

    test('a line ending in laughter ends at its last real word', () {
      expect(
        SttService.heardLineEnding('You thought so? Ha, ha!', 'you thought so'),
        isTrue,
      );
    });

    test('one script word heard as two', () {
      expect(
        SttService.matchScore(
          'I cannot come today',
          'I can not come '
              'to day',
        ),
        1.0,
      );
    });

    test('the ending counts when its last word was heard as two', () {
      expect(
        SttService.heardLineEnding('I shall come today', 'I shall come to day'),
        isTrue,
      );
    });

    test('words are only joined or split into the script\'s own words', () {
      // "to" + "day" is not in this line, so nothing is joined, and the
      // unrelated words still score as misses.
      expect(
        SttService.matchScore('Are you fair', 'are you to day'),
        closeTo(2 / 3, 0.001),
      );
      // A real second word is not swallowed into a join.
      expect(
        SttService.matchScore('today is fine', 'to is fine'),
        closeTo(2 / 3, 0.001),
      );
    });
  });

  group('SttService.heardLineEnding', () {
    const line =
        'He is just what a young man ought to be: '
        'sensible, good-humoured, lively.';

    test('true when the transcript reaches the closing words', () {
      expect(
        SttService.heardLineEnding(
          line,
          'what a young man ought to be sensible good humoured lively',
        ),
        true,
      );
    });

    test('false when the actor is mid-line', () {
      expect(
        SttService.heardLineEnding(line, 'he is just what a young man'),
        false,
      );
    });

    test('false on an empty transcript', () {
      expect(SttService.heardLineEnding(line, ''), false);
    });

    test('tolerates one misheard tail word', () {
      // "lively" misheard, but "good-humoured" (2 of last 3) present.
      expect(
        SttService.heardLineEnding(
          line,
          'ought to be sensible good humoured lovely',
        ),
        true,
      );
    });

    test('short lines need only one tail word', () {
      expect(SttService.heardLineEnding('Oh?', 'oh'), true);
      expect(SttService.heardLineEnding('Yes sir.', 'yes'), true);
    });

    test('ignores stage directions in the expected text', () {
      expect(
        SttService.heardLineEnding(
          'I always speak what I think. (turning away)',
          'i always speak what i think',
        ),
        true,
      );
    });

    test('early words alone never count as the ending', () {
      expect(
        SttService.heardLineEnding(
          'Your partner is the only handsome girl in the room',
          'your partner is the',
        ),
        false,
      );
    });

    test('common tail words mid-sentence do not fire (field cut-off)', () {
      // Line ends "...as I sit by the fire"; tail words "by"/"the" are
      // common enough to appear mid-line. The transcript below contains
      // both but the actor is clearly still mid-sentence — must NOT count
      // as the ending.
      const line =
          'or you are conscious that your figures appear to the '
          'greatest advantage in walking; I can admire you much better '
          'as I sit by the fire.';
      expect(
        SttService.heardLineEnding(
          line,
          'figures appear to the greatest advantage in walking',
        ),
        false,
      );
      // Reaching the actual ending still fires.
      expect(
        SttService.heardLineEnding(
          line,
          'i can admire you much better as i sit by the fire',
        ),
        true,
      );
    });

    test('one trailing recognizer word after the ending still fires', () {
      expect(
        SttService.heardLineEnding(
          'I can admire you much better as I sit by the fire.',
          'admire you much better as i sit by the fire um',
        ),
        true,
      );
    });
  });
}
