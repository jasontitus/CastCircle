import 'dart:convert';

import 'package:castcircle/data/models/rehearsal_models.dart';
import 'package:castcircle/features/rehearsal/rehearsal_history_screen.dart';
import 'package:castcircle/features/rehearsal/rehearsal_settings.dart';
import 'package:castcircle/features/rehearsal/rehearsal_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

LineAttempt _attempt(
  String id,
  double score, {
  bool skipped = false,
  bool prompted = false,
  bool scored = true,
}) => LineAttempt(
  lineId: id,
  lineText: id,
  attemptCount: 1,
  bestScore: score,
  skipped: skipped,
  prompted: prompted,
  scored: scored,
);

void main() {
  test('a line said again counts once, at its best', () {
    final score = RehearsalScore.of([
      _attempt('a', 0.2, skipped: true),
      _attempt('a', 1),
      _attempt('b', 0.9, prompted: true),
      _attempt('c', 0.3, skipped: true),
    ], ownLines: 5);
    expect(score.matched, 1);
    expect(score.prompted, 1);
    expect(score.average, closeTo((1 + 0.9 + 0.3) / 3, 1e-9));
    expect(score.toPractise.map((a) => a.lineId), ['b', 'c']);
  });

  test('lines nothing listened to are left out of the score', () {
    final mixed = RehearsalScore.of([
      _attempt('a', 1),
      _attempt('b', 0, scored: false),
    ], ownLines: 2);
    expect(mixed.average, 1);
    final none = RehearsalScore.of([
      _attempt('b', 0, scored: false),
    ], ownLines: 2);
    expect(none.average, isNull);
    expect(none.attempted, isTrue);
  });

  test('history keeps the new details and reads old entries', () async {
    final old = {
      'id': 'old',
      'productionId': 'p',
      'sceneId': 's',
      'sceneName': 'Scene',
      'character': 'ANNE',
      'startedAt': '2026-01-01T10:00:00.000',
      'endedAt': '2026-01-01T10:05:00.000',
      'totalLines': 2,
      'completedLines': 1,
      'averageMatchScore': 0.5,
      'rehearsalMode': 'cuePractice',
      'lineAttempts': [
        {
          'lineId': 'a',
          'lineText': 'a',
          'attemptCount': 1,
          'bestScore': 0.5,
          'skipped': false,
        },
      ],
    };
    SharedPreferences.setMockInitialValues({
      'history': jsonEncode([old]),
    });
    final history = RehearsalHistoryNotifier(storageKey: 'history');
    await pumpEventQueue();
    final loaded = history.state.single;
    expect(loaded.isScored, isTrue);
    expect(loaded.lineAttempts.single.prompted, isFalse);
    expect(loaded.stoppedAtLine, isNull);

    history.add(
      RehearsalSession(
        id: 'new',
        productionId: 'p',
        sceneId: 's',
        sceneName: 'Scene',
        character: 'ANNE',
        startedAt: DateTime(2026),
        endedAt: DateTime(2026),
        totalLines: 2,
        completedLines: 0,
        averageMatchScore: 0,
        lineAttempts: [_attempt('a', 0, prompted: true, scored: false)],
        rehearsalMode: 'cuePractice',
        stoppedAtLine: 14,
        sceneLineCount: 42,
      ),
    );
    await pumpEventQueue();
    final again = RehearsalHistoryNotifier(storageKey: 'history');
    await pumpEventQueue();
    final session = again.state.first;
    expect((session.stoppedAtLine, session.sceneLineCount), (14, 42));
    expect(session.lineAttempts.single.prompted, isTrue);
    expect(session.isScored, isFalse);
  });

  test('"If I go quiet" is remembered and starts at Prompt me', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final setting = QuietBehaviorController(preferences);
    expect(setting.state, QuietBehavior.promptMe);
    setting.choose(QuietBehavior.waitForMe);
    await pumpEventQueue();
    expect(QuietBehaviorController(preferences).state, QuietBehavior.waitForMe);
  });
}
