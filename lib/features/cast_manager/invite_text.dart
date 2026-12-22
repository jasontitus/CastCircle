import 'package:flutter/material.dart';

import '../../data/services/deep_link_service.dart';

/// Where someone without the app starts. The app is not in a public store
/// yet, so this is the project page rather than a store link.
const getTheAppUrl = 'https://jasontitus.github.io/CastCircle/';

/// The message an organizer sends. It has to work for someone who has never
/// heard of the app: the castcircle:// link does nothing until it is
/// installed, so the steps come first and the link last.
String inviteText({
  required String productionTitle,
  required String joinCode,
  String? characterName,
  String? actorName,
  bool reminder = false,
}) {
  final link = PendingJoin.buildUri(
    code: joinCode,
    characterName: characterName,
    actorName: actorName,
  );
  final what = characterName == null
      ? 'join "$productionTitle"'
      : 'play $characterName in "$productionTitle"';
  return '${reminder ? 'Reminder: you' : 'You'}\'re invited to $what on '
      'CastCircle.\n\n'
      '1. Get the app: $getTheAppUrl\n'
      '2. Open it, tap Join Production and enter $joinCode\n\n'
      'Already have the app? Tap $link';
}

/// A refused Contacts permission used to look like a dead button.
const contactPickerFailedMessage = SnackBar(
  content: Text(
    'Couldn\'t open your contacts. Allow Contacts for CastCircle in your '
    'device settings, or type the name in.',
  ),
  duration: Duration(seconds: 5),
);
