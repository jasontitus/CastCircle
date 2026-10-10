import 'package:castcircle/core/constants.dart';
import 'package:castcircle/core/invite_text.dart';
import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:flutter_test/flutter_test.dart';

Uri _linkIn(String text) =>
    Uri.parse(RegExp(r'castcircle://\S+').firstMatch(text)!.group(0)!);

void main() {
  test('the beta link is the public TestFlight invitation', () {
    expect(
      AppConstants.iosBetaUrl,
      'https://testflight.apple.com/join/Er9SWauJ',
    );
  });

  group('a character invitation', () {
    final text = InviteText.forCharacter(
      productionTitle: 'Hamlet',
      characterName: 'Ophelia',
      joinCode: 'ABC123',
    );

    test('gives the steps in the order a newcomer needs them: get the app, '
        'enter the code, and only then the link', () {
      final install = text.indexOf(AppConstants.iosBetaUrl);
      final code = text.indexOf('enter join code ABC123');
      final link = text.indexOf('castcircle://join');
      expect(install, greaterThan(0));
      expect(code, greaterThan(install));
      expect(link, greaterThan(code));
    });

    test('the link opens the join screen on that character', () {
      final join = PendingJoin.fromUri(_linkIn(text))!;
      expect(join.code, 'ABC123');
      expect(join.characterName, 'Ophelia');
      expect(text, contains('play Ophelia in "Hamlet"'));
    });

    test('does not promise the iPhone link to Android testers', () {
      expect(text, contains('iPhone & iPad beta'));
    });

    test('is plain ASCII, so a text message stays one message', () {
      expect(text.runes.every((rune) => rune < 128), isTrue, reason: text);
    });
  });

  test('awkward names survive the round trip through the link', () {
    for (final name in [
      "O'Brien & Sons",
      'Rosencrantz #2',
      'Zoë 50% + more?',
    ]) {
      final text = InviteText.forCharacter(
        productionTitle: 'Hamlet',
        characterName: name,
        joinCode: 'ABC123',
        actorName: name,
      );
      final join = PendingJoin.fromUri(_linkIn(text))!;
      expect(join.characterName, name, reason: name);
      expect(join.actorName, name, reason: name);
      expect(join.code, 'ABC123');
    }
  });

  test('a reminder is worded as one and still has every step', () {
    final text = InviteText.forCharacter(
      productionTitle: 'Hamlet',
      characterName: 'Ophelia',
      joinCode: 'ABC123',
      reminder: true,
    );
    expect(text, startsWith('Reminder: '));
    expect(text, contains(AppConstants.iosBetaUrl));
    expect(text, contains('enter join code ABC123'));
    expect(_linkIn(text).queryParameters['code'], 'ABC123');
  });

  group('without a join code there is no dead link and no blank code', () {
    for (final code in [null, '']) {
      final label = code == null ? 'null' : 'empty';
      test('character invitation, code=$label', () {
        final text = InviteText.forCharacter(
          productionTitle: 'Hamlet',
          characterName: 'Ophelia',
          joinCode: code,
        );
        expect(text, isNot(contains('castcircle://')));
        expect(text, isNot(contains('enter join code')));
        expect(text, contains(AppConstants.iosBetaUrl));
        // Says what happens next rather than stopping at "get the app".
        expect(text, contains('join code as soon as'));
      });

      test('open invitation, code=$label', () {
        final text = InviteText.forProduction(
          productionTitle: 'Hamlet',
          joinCode: code,
        );
        expect(text, isNot(contains('castcircle://')));
        expect(text, isNot(contains('enter join code')));
        expect(text, contains(AppConstants.iosBetaUrl));
      });
    }
  });

  test('an open invitation has the install step, code and link', () {
    final text = InviteText.forProduction(
      productionTitle: 'Hamlet',
      joinCode: 'ABC123',
    );
    expect(text, startsWith('Join "Hamlet" on CastCircle!'));
    expect(
      text.indexOf(AppConstants.iosBetaUrl),
      lessThan(text.indexOf('castcircle://join?code=ABC123')),
    );
    expect(text, contains('enter join code ABC123'));
  });
}
