import 'package:flutter/material.dart';

import '../../data/models/script_models.dart';
import '../../data/models/script_sync_models.dart';
import '../../main.dart';
import 'cloud_sync_dialog.dart' show DiffType, LineDiff, diffScriptLines;

/// Screens a dialog must not cover: the actor is mid-scene or mid-take.
const _doNotInterrupt = {'/rehearsal', '/recording-studio'};

/// Ask the organizer how to settle [issue], above whatever screen is open.
/// Returns null, and shows nothing, when now is not the time to ask.
Future<ScriptSyncDecision>? showScriptSyncIssueDialog(ScriptSyncIssue issue) {
  final navigator = _rootNavigator();
  if (navigator == null || _isBusy(navigator)) return null;
  return showDialog<ScriptSyncDecision>(
    context: navigator.context,
    barrierDismissible: false,
    builder: (_) => ScriptSyncIssueDialog(issue: issue),
  ).then((decision) => decision ?? ScriptSyncDecision.later);
}

/// Whether a scene or a take is going on.
bool isRehearsingOrRecording() {
  final navigator = _rootNavigator();
  return navigator != null && _isBusy(navigator);
}

bool _isBusy(NavigatorState navigator) {
  Route<dynamic>? top;
  navigator.popUntil((route) {
    top ??= route;
    return true;
  });
  return _doNotInterrupt.contains(top?.settings.name);
}

NavigatorState? _rootNavigator() {
  NavigatorState? found;
  void visit(Element element) {
    if (found != null) return;
    if (element is StatefulElement && element.state is NavigatorState) {
      found = element.state as NavigatorState;
      return;
    }
    element.visitChildren(visit);
  }

  (rootScaffoldMessengerKey.currentContext as Element?)?.visitChildren(visit);
  return found;
}

class ScriptSyncIssueDialog extends StatelessWidget {
  const ScriptSyncIssueDialog({super.key, required this.issue});

  final ScriptSyncIssue issue;

  @override
  Widget build(BuildContext context) => switch (issue) {
    final ScriptConflictIssue conflict => _ConflictDialog(issue: conflict),
    final RecordedLinesIssue recorded => _RecordedLinesDialog(issue: recorded),
  };
}

class _ConflictDialog extends StatelessWidget {
  const _ConflictDialog({required this.issue});

  final ScriptConflictIssue issue;

  @override
  Widget build(BuildContext context) {
    // Mine is the starting point: "added" is only in the cast's version.
    final diffs = diffScriptLines(issue.localLines, issue.cloud.lines);
    int count(DiffType type) => diffs.where((d) => d.type == type).length;
    final onlyMine = count(DiffType.removed);
    final onlyTheirs = count(DiffType.added);
    final different = count(DiffType.changed);
    final shown = [
      for (final diff in diffs)
        if (diff.type != DiffType.unchanged) diff,
    ];

    return _IssueDialog(
      title: 'Two versions of “${issue.title}”',
      explanation:
          'The script your cast has is different from the one on this device. '
          'Nothing has been replaced. Choose which one everybody should use.',
      details: [
        Text(
          shown.isEmpty
              ? 'The lines are the same. Only scene names or scene limits '
                    'differ.'
              : [
                  if (different > 0) '${_lines(different)} different',
                  if (onlyMine > 0) '${_lines(onlyMine)} only in yours',
                  if (onlyTheirs > 0)
                    "${_lines(onlyTheirs)} only in the cast's",
                ].join(', '),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 8),
        for (final diff in shown.take(100)) _DiffTile(diff: diff),
        if (shown.length > 100) Text('and ${shown.length - 100} more'),
      ],
      choices: const [
        (
          ScriptSyncDecision.keepMine,
          'Keep mine',
          "Your version replaces the cast's. Their changes above are lost.",
        ),
        (
          ScriptSyncDecision.useCastVersion,
          "Use the cast's version",
          'Your changes above are removed from this device.',
        ),
      ],
    );
  }
}

class _RecordedLinesDialog extends StatelessWidget {
  const _RecordedLinesDialog({required this.issue});

  final RecordedLinesIssue issue;

  @override
  Widget build(BuildContext context) {
    final count = issue.lines.length;
    final part = issue.mayBeMore;
    return _IssueDialog(
      title: part
          ? 'At least $count lines you removed are recorded'
          : count == 1
          ? 'A line you removed is recorded'
          : 'Lines you removed are recorded',
      explanation:
          'Your cast still sees the old script of “${issue.title}”, because '
          '${count == 1 ? 'this line has' : 'these lines have'} recordings '
          'that would be deleted.',
      details: [
        for (final line in issue.lines)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  line.character,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                Text(line.text, maxLines: 3, overflow: TextOverflow.ellipsis),
                if (line.recordedBy.isNotEmpty)
                  Text(
                    'Recorded by ${line.recordedBy.join(', ')}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
      ],
      choices: [
        (
          ScriptSyncDecision.restoreLines,
          part
              ? 'Put these lines back'
              : count == 1
              ? 'Put the line back'
              : 'Put the lines back',
          part
              ? 'You are asked about any others next.'
              : 'Your other changes are sent to your cast.',
        ),
        if (issue.canRemove)
          (
            ScriptSyncDecision.removeLinesAndRecordings,
            part
                ? 'Remove these lines and their recordings'
                : count == 1
                ? 'Remove the line and its recordings'
                : 'Remove the lines and their recordings',
            part
                ? 'The recordings are deleted for everyone once you have '
                      'been asked about any others next. This cannot be undone.'
                : 'The recordings are deleted for everyone. This cannot be '
                      'undone.',
          ),
      ],
    );
  }
}

/// Explanation, scrollable details, and one full-width button per choice with
/// its consequence.
class _IssueDialog extends StatelessWidget {
  const _IssueDialog({
    required this.title,
    required this.explanation,
    required this.details,
    required this.choices,
  });

  final String title;
  final String explanation;
  final List<Widget> details;
  final List<(ScriptSyncDecision, String label, String consequence)> choices;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(title),
      scrollable: true,
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(explanation),
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: details,
                ),
              ),
            ),
            for (final (decision, label, consequence) in choices) ...[
              const SizedBox(height: 16),
              FilledButton.tonal(
                onPressed: () => Navigator.pop(context, decision),
                child: Text(label, textAlign: TextAlign.center),
              ),
              const SizedBox(height: 4),
              Text(
                consequence,
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, ScriptSyncDecision.later),
          child: const Text('Decide later'),
        ),
      ],
    );
  }
}

class _DiffTile extends StatelessWidget {
  const _DiffTile({required this.diff});

  final LineDiff diff;

  @override
  Widget build(BuildContext context) {
    final speaker = diff.local?.character ?? diff.cloud!.character;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (speaker.isNotEmpty)
            Text(speaker, style: Theme.of(context).textTheme.labelLarge),
          if (diff.local case final line?) _version('Yours', line),
          if (diff.cloud case final line?) _version("Cast's", line),
        ],
      ),
    );
  }

  Widget _version(String label, ScriptLine line) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: '$label: ',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        TextSpan(text: line.text),
      ],
    ),
    maxLines: 3,
    overflow: TextOverflow.ellipsis,
  );
}

String _lines(int count) => count == 1 ? '1 line' : '$count lines';
