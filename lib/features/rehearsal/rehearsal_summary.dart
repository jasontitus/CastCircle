import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../data/models/rehearsal_models.dart';

/// How a session went, counted by line rather than by attempt: jumping back
/// and saying a line again does not count it twice.
class RehearsalScore {
  RehearsalScore._({
    required this.ownLines,
    required this.matched,
    required this.prompted,
    required this.average,
    required this.toPractise,
    required this.attempted,
  });

  /// [ownLines] is how many lines the actor has in the scene.
  factory RehearsalScore.of(
    List<LineAttempt> attempts, {
    required int ownLines,
  }) {
    final byLine = <String, List<LineAttempt>>{};
    for (final attempt in attempts) {
      (byLine[attempt.lineId] ??= []).add(attempt);
    }
    var matched = 0;
    var prompted = 0;
    var total = 0.0;
    var scoredLines = 0;
    final toPractise = <LineAttempt>[];
    for (final tries in byLine.values) {
      final scored = tries.where((a) => a.scored).toList();
      if (scored.isEmpty) continue;
      scoredLines++;
      final best = scored.reduce((a, b) => b.bestScore > a.bestScore ? b : a);
      total += best.bestScore;
      final fromMemory = scored.any((a) => !a.skipped && !a.prompted);
      if (fromMemory) {
        matched++;
      } else if (scored.any((a) => !a.skipped)) {
        prompted++;
      }
      if (!fromMemory || best.bestScore < 0.7) toPractise.add(best);
    }
    return RehearsalScore._(
      ownLines: ownLines,
      matched: matched,
      prompted: prompted,
      average: scoredLines == 0 ? null : total / scoredLines,
      toPractise: toPractise,
      attempted: byLine.isNotEmpty,
    );
  }

  final int ownLines;

  /// Lines said from memory, without a prompt.
  final int matched;

  /// Lines the actor only managed with a prompt.
  final int prompted;

  /// Mean of each line's best score, or null when nothing was checked.
  final double? average;

  final List<LineAttempt> toPractise;

  /// The actor had at least one turn, checked or not.
  final bool attempted;
}

/// Shown when the scene ends.
class RehearsalSummaryView extends StatelessWidget {
  const RehearsalSummaryView({
    super.key,
    required this.sceneName,
    required this.score,
    required this.duration,
    required this.linesHeard,
    required this.hasPart,
    required this.unsavedTakes,
    required this.onSaveTakes,
    required this.onRehearse,
    required this.onRunAgain,
    required this.onHistory,
    required this.onLeave,
  });

  final String sceneName;
  final RehearsalScore score;
  final Duration duration;
  final int linesHeard;

  /// The actor has chosen a character.
  final bool hasPart;
  final ValueListenable<int> unsavedTakes;
  final VoidCallback onSaveTakes;

  /// Rehearse the scene that was only listened to.
  final VoidCallback onRehearse;
  final VoidCallback onRunAgain;
  final VoidCallback onHistory;
  final VoidCallback onLeave;

  static const _buttonPadding = EdgeInsets.symmetric(
    horizontal: 32,
    vertical: 16,
  );

  @override
  Widget build(BuildContext context) {
    final listened = !score.attempted;
    final average = score.average;
    final didWell = average != null && average >= 0.8;
    final colors = Theme.of(context).colorScheme;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              didWell ? Icons.emoji_events : Icons.check_circle_outline,
              size: 72,
              color: didWell ? Colors.amber : colors.primary,
            ),
            const SizedBox(height: 16),
            Text(
              listened ? 'End of the scene' : 'Scene complete',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 24,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            _secondary(sceneName),
            const SizedBox(height: 16),
            if (listened) ...[
              if (linesHeard > 0)
                _headline(
                  'You listened to $linesHeard '
                  '${linesHeard == 1 ? 'line' : 'lines'}',
                ),
            ] else if (average == null) ...[
              _headline('Not scored'),
              const SizedBox(height: 4),
              _secondary(
                "Your lines couldn't be checked because speech recognition "
                "wasn't available.",
              ),
            ] else ...[
              _headline(
                '${score.matched} of ${score.ownLines} '
                '${score.ownLines == 1 ? 'line' : 'lines'} matched',
              ),
              if (score.prompted > 0) ...[
                const SizedBox(height: 4),
                _secondary('${score.prompted} with a prompt'),
              ],
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 32,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: [
                if (average != null)
                  _stat(
                    '${(average * 100).toInt()}%',
                    'Score',
                    didWell ? Colors.green[300]! : Colors.orange[300]!,
                  ),
                _stat(
                  '${duration.inMinutes}m ${duration.inSeconds.remainder(60)}s',
                  'Time',
                  Colors.white70,
                ),
              ],
            ),
            if (score.toPractise.isNotEmpty) ...[
              const SizedBox(height: 20),
              _linesToPractise(),
            ],
            ValueListenableBuilder<int>(
              valueListenable: unsavedTakes,
              builder: (context, count, _) => count == 0
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 24),
                      child: FilledButton.tonalIcon(
                        onPressed: onSaveTakes,
                        icon: const Icon(Icons.mic),
                        label: const Text('Save your recordings'),
                        style: FilledButton.styleFrom(padding: _buttonPadding),
                      ),
                    ),
            ),
            const SizedBox(height: 24),
            if (listened) ...[
              FilledButton.icon(
                onPressed: hasPart ? onRehearse : onLeave,
                icon: Icon(hasPart ? Icons.mic : Icons.person_search),
                label: Text(hasPart ? 'Now rehearse it' : 'Choose your part'),
                style: FilledButton.styleFrom(padding: _buttonPadding),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: onRunAgain,
                icon: const Icon(Icons.replay),
                label: const Text('Listen again'),
              ),
            ] else
              FilledButton.icon(
                onPressed: onRunAgain,
                icon: const Icon(Icons.replay),
                label: const Text('Run again'),
                style: FilledButton.styleFrom(padding: _buttonPadding),
              ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: onHistory,
              icon: const Icon(Icons.history),
              label: const Text('View history'),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: onLeave,
              child: const Text('Choose another scene'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _headline(String text) => Text(
    text,
    textAlign: TextAlign.center,
    style: const TextStyle(
      color: Colors.white,
      fontSize: 20,
      fontWeight: FontWeight.w600,
    ),
  );

  Widget _secondary(String text) => Text(
    text,
    textAlign: TextAlign.center,
    style: TextStyle(color: Colors.grey[400], fontSize: 15),
  );

  Widget _stat(String value, String label, Color color) => Column(
    children: [
      Text(
        value,
        style: TextStyle(
          color: color,
          fontSize: 22,
          fontWeight: FontWeight.bold,
        ),
      ),
      const SizedBox(height: 4),
      Text(label, style: TextStyle(color: Colors.grey[400], fontSize: 12)),
    ],
  );

  Widget _linesToPractise() => Container(
    width: double.infinity,
    constraints: const BoxConstraints(maxWidth: 560),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Colors.orange.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.orange.withValues(alpha: 0.3)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Lines to practice',
          style: TextStyle(
            color: Colors.orange[300],
            fontWeight: FontWeight.bold,
            fontSize: 13,
          ),
        ),
        const SizedBox(height: 8),
        for (final attempt in score.toPractise.take(5))
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '- ${attempt.lineText}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.grey[400], fontSize: 12),
            ),
          ),
      ],
    ),
  );
}
