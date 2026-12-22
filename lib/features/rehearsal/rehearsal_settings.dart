import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/services/debug_log_service.dart';
import '../../main.dart' show sharedPreferencesProvider;

/// What rehearsal does when the actor goes quiet on their own line.
enum QuietBehavior {
  promptMe('Prompt me', 'Show how your line starts, then move on'),
  moveOn('Move on', 'Go to the next line after 5 seconds'),
  waitForMe('Wait for me', 'Stay on your line until you say it');

  const QuietBehavior(this.label, this.description);
  final String label;
  final String description;
}

final quietBehaviorProvider =
    StateNotifierProvider<QuietBehaviorController, QuietBehavior>(
      (ref) => QuietBehaviorController(ref.watch(sharedPreferencesProvider)),
    );

class QuietBehaviorController extends StateNotifier<QuietBehavior> {
  QuietBehaviorController(this._preferences) : super(_read(_preferences));

  static const _key = 'rehearsal_if_quiet';
  final SharedPreferences _preferences;

  static QuietBehavior _read(SharedPreferences preferences) {
    final saved = preferences.getString(_key);
    return QuietBehavior.values.firstWhere(
      (behavior) => behavior.name == saved,
      orElse: () => QuietBehavior.promptMe,
    );
  }

  void choose(QuietBehavior behavior) {
    state = behavior;
    unawaited(
      _preferences.setString(_key, behavior.name).then<void>((_) {}).catchError(
        (Object error) {
          DebugLogService.instance.logError(
            LogCategory.general,
            'Could not save the "If I go quiet" setting',
            error,
          );
        },
      ),
    );
  }
}

/// The "If I go quiet" row, for the settings screen and rehearsal's own
/// display sheet.
class QuietBehaviorTile extends ConsumerWidget {
  const QuietBehaviorTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final behavior = ref.watch(quietBehaviorProvider);
    final choice = DropdownButton<QuietBehavior>(
      value: behavior,
      underline: const SizedBox.shrink(),
      items: [
        for (final option in QuietBehavior.values)
          DropdownMenuItem(value: option, child: Text(option.label)),
      ],
      onChanged: (choice) {
        if (choice == null) return;
        ref.read(quietBehaviorProvider.notifier).choose(choice);
      },
    );
    // Beside the text there is no room for both on a phone with large text.
    final below =
        MediaQuery.textScalerOf(context).scale(16) > 20 &&
        MediaQuery.sizeOf(context).width < 600;
    return ListTile(
      leading: const Icon(Icons.hourglass_bottom),
      title: const Text('If I go quiet'),
      subtitle: below
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [Text(behavior.description), choice],
            )
          : Text(behavior.description),
      trailing: below ? null : choice,
    );
  }
}
