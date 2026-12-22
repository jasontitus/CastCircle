import 'package:flutter/material.dart';

import 'rehearsal_takes.dart';

/// What the actor decided. The dialog returns null when they closed it
/// without deciding.
sealed class SaveTakesDecision {
  const SaveTakesDecision();
}

class SaveTakes extends SaveTakesDecision {
  const SaveTakes(this.takes);
  final List<RehearsalTake> takes;
}

class DiscardTakes extends SaveTakesDecision {
  const DiscardTakes();
}

String _lines(int count) => count == 1 ? '1 line' : '$count lines';

/// Asks which of a session's takes to keep. Only lines without a recording
/// whose words matched are kept unless the actor asks for more.
class SaveTakesDialog extends StatefulWidget {
  const SaveTakesDialog({super.key, required this.plan, this.leaving = false});

  final SaveTakesPlan plan;

  /// Shown because the actor is leaving mid-scene, so cancelling means
  /// staying.
  final bool leaving;

  static Future<SaveTakesDecision?> show(
    BuildContext context, {
    required SaveTakesPlan plan,
    bool leaving = false,
  }) => showDialog<SaveTakesDecision>(
    context: context,
    builder: (_) => SaveTakesDialog(plan: plan, leaving: leaving),
  );

  @override
  State<SaveTakesDialog> createState() => _SaveTakesDialogState();
}

class _SaveTakesDialogState extends State<SaveTakesDialog> {
  bool _includeUnmatched = false;
  bool _replaceExisting = false;

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final chosen = plan.choose(
      includeUnmatched: _includeUnmatched,
      replaceExisting: _replaceExisting,
    );
    final unmatchedReplacements = plan.replacing
        .where((take) => !take.matched)
        .length;

    return AlertDialog(
      icon: const Icon(Icons.mic, size: 40),
      title: const Text('Save your recordings?'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            plan.newMatched.isEmpty
                ? 'No new lines matched the script this time.'
                : 'You recorded ${_lines(plan.newMatched.length)} that '
                      '${plan.newMatched.length == 1 ? 'matches' : 'match'} '
                      'the script. Your cast will hear '
                      '${plan.newMatched.length == 1 ? 'it' : 'them'} when '
                      'they rehearse.',
          ),
          if (plan.newUnmatched.isNotEmpty)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _includeUnmatched,
              onChanged: (value) =>
                  setState(() => _includeUnmatched = value ?? false),
              title: Text('Also save ${_lines(plan.newUnmatched.length)}'),
              subtitle: const Text(
                "The words didn't match, or couldn't be checked.",
              ),
            ),
          if (plan.replacing.isNotEmpty)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _replaceExisting,
              onChanged: (value) =>
                  setState(() => _replaceExisting = value ?? false),
              title: Text(
                'Replace ${_lines(plan.replacing.length)} already recorded',
              ),
              subtitle: Text(
                unmatchedReplacements == 0
                    ? 'The recordings you have now will be removed.'
                    : 'The recordings you have now will be removed. '
                          "$unmatchedReplacements of the new ones didn't "
                          "match, or couldn't be checked.",
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(widget.leaving ? 'Stay here' : 'Not now'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, const DiscardTakes()),
          child: const Text('Discard'),
        ),
        FilledButton(
          onPressed: chosen.isEmpty
              ? null
              : () => Navigator.pop(context, SaveTakes(chosen)),
          child: Text(
            chosen.isEmpty ? 'Save' : 'Save ${_lines(chosen.length)}',
          ),
        ),
      ],
    );
  }
}
