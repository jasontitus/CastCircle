import '../../providers/production_providers.dart';

/// The one name for each mode, used by the hub and by rehearsal.
String rehearsalModeLabel(RehearsalMode mode) => switch (mode) {
  RehearsalMode.sceneReadthrough => 'Read',
  RehearsalMode.cuePractice => 'Cue',
  RehearsalMode.readthrough => 'Listen',
};

/// Badge shown while the actor's own lines are hidden.
const linesHiddenLabel = 'LINES HIDDEN';
