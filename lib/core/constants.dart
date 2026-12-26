class AppConstants {
  AppConstants._();

  static const String appName = 'CastCircle';

  /// Where feedback goes when it can't be sent from inside the app. Matches
  /// the contact address on docs/support.html.
  static const String feedbackEmail = 'jason@tiltastech.com';

  /// Public TestFlight link for the iPhone/iPad beta. Goes in every
  /// invitation: the join link itself only works once the app is installed.
  static const String iosBetaUrl = 'https://testflight.apple.com/join/Er9SWauJ';

  // Default rehearsal settings
  static const int defaultJumpBackLines = 3;
  static const double defaultPlaybackSpeed = 1.0;
  static const int defaultMatchThreshold = 70; // % word overlap for line match

  // Fast mode settings
  static const double defaultFastModeSpeed = 1.5;
  static const int defaultLineDelay = 300; // ms between lines (normal)
  static const int defaultFastModeLineDelay = 0; // ms between lines (fast)

  // Audio settings
  static const int sampleRate = 44100;
  static const String audioExtension = '.m4a';

  // Script parser settings
  static const int minCharacterNameLength = 2;
  static const int maxCharacterNameLength = 50;
}
