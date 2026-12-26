import 'package:flutter/material.dart';

/// A refused Contacts permission used to look like a dead button.
const contactPickerFailedMessage = SnackBar(
  content: Text(
    'Couldn\'t open your contacts. Allow Contacts for CastCircle in your '
    'device settings, or type the name in.',
  ),
  duration: Duration(seconds: 5),
);
