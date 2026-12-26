import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/toast.dart';
import '../../data/models/script_models.dart';
import '../../providers/production_providers.dart';
import '../cast_manager/share_production.dart';

/// Whether this account may change the open script. A cast member's changes
/// would reach nobody, and the next update from the director would replace
/// them.
final canEditScriptProvider = Provider<bool>((ref) {
  final production = ref.watch(currentProductionProvider);
  return production == null ||
      isOnThisDeviceOnly(production) ||
      // The account the app works for, not the session: an organizer whose
      // session ends while typing keeps the editor.
      production.organizerId == ref.watch(activeAccountNamespaceProvider);
});

/// Whether voice style and dialect go to the cast. On anyone else's phone, and
/// in a production that is not shared, they are settings of this device.
final voicesGoToCastProvider = Provider<bool>((ref) {
  final production = ref.watch(currentProductionProvider);
  return production != null &&
      !isOnThisDeviceOnly(production) &&
      ref.watch(canEditScriptProvider);
});

/// For an edit whose character or scene is gone by the time it is confirmed.
void sayScriptChanged(BuildContext context) {
  ScriptUndo.withdraw();
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showAutoToast(
      const SnackBar(
        content: Text('The script has just been updated. Please try again.'),
      ),
    );
}

/// Says why a script screen has nothing to change on it.
class ScriptReadOnlyNotice extends StatelessWidget {
  const ScriptReadOnlyNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: colors.secondaryContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Text(
        'Only your director can change this script.',
        style: TextStyle(color: colors.onSecondaryContainer),
      ),
    );
  }
}

/// Below this OCR confidence a line is offered for checking.
const lowOcrConfidence = 0.85;

bool isLowOcr(ScriptLine line) =>
    line.ocrConfidence != null && line.ocrConfidence! < lowOcrConfidence;

bool isSpoken(LineType type) =>
    type == LineType.dialogue || type == LineType.song;

/// The people who speak [line]; several for a shared line.
Iterable<String> speakersOf(ScriptLine line) => line.multiCharacters.isNotEmpty
    ? line.multiCharacters
    : [if (line.character.isNotEmpty) line.character];

/// [script] with [lines] in place of its own, and everything derived from
/// the lines brought up to date: line counts, scene ranges, who is in each
/// scene, and the stored order.
///
/// Give [renamedFrom] and [renamedTo] when the edit renamed a character, so
/// that the new name keeps the gender of the old one.
ParsedScript rebuildScript(
  ParsedScript script,
  List<ScriptLine> lines, {
  String? renamedFrom,
  String? renamedTo,
}) {
  final ordered = _inStoredOrder(lines);

  // ScriptCharacter defaults to female, so a character's gender has to be
  // carried across or any edit would reset the whole cast's.
  final genders = {for (final c in script.characters) c.name: c.gender};
  final carried = genders[renamedFrom];
  if (carried != null && renamedTo != null) {
    // putIfAbsent: the target of a merge keeps its own.
    genders.putIfAbsent(renamedTo, () => carried);
  }

  final counts = <String, int>{};
  for (final line in ordered) {
    if (!isSpoken(line.lineType)) continue;
    for (final speaker in speakersOf(line)) {
      counts[speaker] = (counts[speaker] ?? 0) + 1;
    }
  }
  final byCount = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));

  // Scene ranges are positions in the line list, so they have to follow every
  // insertion, deletion and move (see ParsedScript.remapScenes).
  final scenes = ParsedScript.remapScenes(script.scenes, script.lines, ordered);

  return ParsedScript(
    title: script.title,
    lines: ordered,
    characters: [
      for (final (index, entry) in byCount.indexed)
        ScriptCharacter(
          name: entry.key,
          colorIndex: index,
          lineCount: entry.value,
          gender: genders[entry.key] ?? CharacterGender.female,
        ),
    ],
    scenes: [
      for (final scene in scenes)
        scene.copyWith(characters: _charactersIn(scene, ordered)),
    ],
    rawText: script.rawText,
  );
}

List<String> _charactersIn(ScriptScene scene, List<ScriptLine> lines) {
  final names = <String>{};
  final end = scene.endLineIndex.clamp(-1, lines.length - 1);
  for (var i = scene.startLineIndex; i <= end; i++) {
    if (lines[i].lineType == LineType.dialogue) {
      names.addAll(speakersOf(lines[i]));
    }
  }
  return names.toList()..sort();
}

/// The database returns lines by `orderIndex`, so two lines with the same one
/// may swap places when the script is next opened. Numbers are only changed
/// from the first line that is out of order.
List<ScriptLine> _inStoredOrder(List<ScriptLine> lines) {
  final result = <ScriptLine>[];
  for (final line in lines) {
    final after = result.isEmpty ? null : result.last.orderIndex;
    result.add(
      after != null && line.orderIndex <= after
          ? line.copyWith(orderIndex: after + 1)
          : line,
    );
  }
  return result;
}

/// The latest edit that can be taken back, for as long as it is offered.
class ScriptUndo {
  ScriptUndo._(this.message, this._undo);

  /// What was done, for example "Line deleted".
  final String message;
  final VoidCallback _undo;

  static const offeredFor = Duration(seconds: 6);

  /// For a sheet that covers the message at the bottom of the screen.
  static final current = ValueNotifier<ScriptUndo?>(null);
  static Timer? _timer;
  static ScaffoldMessengerState? _messenger;

  /// For a button other than the message's own.
  void undo() {
    withdraw();
    _undo();
  }

  /// The message closes itself once its button is pressed. Closing it here as
  /// well would take the next message with it.
  void _undoFromMessage() {
    _messenger = null;
    withdraw();
    _undo();
  }

  /// Say what was done, for example "Line deleted", with a button that runs
  /// [onUndo].
  static void offer(BuildContext context, String message, VoidCallback onUndo) {
    withdraw();
    final undo = current.value = ScriptUndo._(message, onUndo);
    _timer = Timer(offeredFor, () => current.value = null);
    // The offer is about what was just done: it does not wait behind older
    // messages.
    _messenger = ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showAutoToast(
        SnackBar(
          content: Text(message),
          duration: offeredFor,
          action: SnackBarAction(
            label: 'Undo',
            onPressed: undo._undoFromMessage,
          ),
        ),
      );
  }

  /// Stop offering it, because the script moved on or its screen is closing.
  static void withdraw() {
    _timer?.cancel();
    _timer = null;
    if (current.value != null) {
      current.value = null;
      final messenger = _messenger;
      if (messenger != null && messenger.mounted) {
        messenger.removeCurrentSnackBar();
      }
    }
    _messenger = null;
  }
}

/// Make [updated] the current script and save it soon.
///
/// [ref] must belong to the screen, not to a sheet or dialog on top of it: it
/// is used again if the edit is undone. With an [undoMessage] the edit can be
/// taken back for six seconds; [onUndo] then reverts whatever else the edit
/// changed.
void applyScriptEdit(
  WidgetRef ref,
  ParsedScript updated, {
  String? undoMessage,
  Future<void> Function()? onUndo,
}) {
  final script = ref.read(currentScriptProvider.notifier);
  final previous = script.state;
  script.state = updated;
  scheduleScriptSave(ref);

  if (undoMessage == null || previous == null) {
    ScriptUndo.withdraw();
    return;
  }
  final messenger = ScaffoldMessenger.of(ref.context);
  ScriptUndo.offer(ref.context, undoMessage, () {
    if (!ref.context.mounted) return;
    if (!_sameScript(script.state, updated)) {
      messenger.showAutoToast(
        const SnackBar(
          content: Text(
            "The script has changed since then, so this can't be undone.",
          ),
        ),
      );
      return;
    }
    script.state = previous;
    scheduleScriptSave(ref);
    if (onUndo != null) unawaited(onUndo());
  });
}

/// Saving may replace the script object with an equal one, so compare what
/// the actor can see.
bool _sameScript(ParsedScript? a, ParsedScript b) {
  if (identical(a, b)) return true;
  if (a == null ||
      a.lines.length != b.lines.length ||
      a.scenes.length != b.scenes.length) {
    return false;
  }
  for (final (i, line) in a.lines.indexed) {
    final other = b.lines[i];
    if (line.id != other.id ||
        line.text != other.text ||
        line.character != other.character ||
        line.lineType != other.lineType) {
      return false;
    }
  }
  for (final (i, scene) in a.scenes.indexed) {
    final other = b.scenes[i];
    if (scene.sceneName != other.sceneName ||
        scene.location != other.location ||
        scene.startLineIndex != other.startLineIndex ||
        scene.endLineIndex != other.endLineIndex) {
      return false;
    }
  }
  return true;
}
