import '../data/models/cast_member_model.dart';
import '../data/services/deep_link_service.dart';
import 'constants.dart';

/// What someone invited as [role] does with a character.
String inviteVerb(CastRole? role) =>
    role == CastRole.understudy ? 'understudy' : 'play';

/// The wording of every invitation the app shares.
///
/// One place, because every one of them has to solve the same problem: the
/// join link is `castcircle://…`, which does nothing on a phone that doesn't
/// have the app yet, and which many mail and chat apps won't make tappable
/// even on one that does. So each message leads with where to get the app
/// and the code to type in, and offers the link last, as the shortcut it is.
///
/// Plain ASCII punctuation throughout: one curly apostrophe turns a text
/// message into a multi-part one on many carriers.
class InviteText {
  InviteText._();

  /// Where someone without the app gets it. Only the iPhone/iPad beta has a
  /// public link today, and the wording says so rather than implying an
  /// Android tester can use it.
  static const installStep =
      'Get the app (iPhone & iPad beta): ${AppConstants.iosBetaUrl}';

  /// An invitation to play [characterName]. With [reminder], worded as a
  /// follow-up to one already sent.
  ///
  /// A null or empty [joinCode] (the production has not synced yet) yields a
  /// message with no link and no code: `castcircle://join?code=` is rejected
  /// by the join screen, so sending it would hand the actor a dead link.
  static String forCharacter({
    required String productionTitle,
    required String characterName,
    required String? joinCode,
    String? actorName,
    CastRole? role,
    bool reminder = false,
  }) {
    final opening = reminder
        ? "Reminder: You're invited to ${inviteVerb(role)} $characterName in "
              '"$productionTitle" on CastCircle.'
        : "You're invited to ${inviteVerb(role)} $characterName in \"$productionTitle\" "
              'on CastCircle!';
    if (joinCode == null || joinCode.isEmpty) {
      return _withoutCode(opening);
    }
    final link = PendingJoin.buildUri(
      code: joinCode,
      characterName: characterName,
      actorName: actorName,
      role: role,
    );
    return _withJoinSteps(opening, link, joinCode);
  }

  /// An open invitation to the production, not tied to a character.
  static String forProduction({
    required String productionTitle,
    required String? joinCode,
  }) {
    final opening = 'Join "$productionTitle" on CastCircle!';
    if (joinCode == null || joinCode.isEmpty) return _withoutCode(opening);
    return _withJoinSteps(
      opening,
      PendingJoin.buildUri(code: joinCode),
      joinCode,
    );
  }

  static String _withJoinSteps(String opening, Uri link, String joinCode) =>
      '$opening\n\n'
      '1. $installStep\n'
      '2. Open CastCircle and enter join code $joinCode\n\n'
      'Already have the app? Tap: $link';

  static String _withoutCode(String opening) =>
      '$opening\n\n'
      '$installStep\n\n'
      "I'll send you the join code as soon as the production is set up.";
}
