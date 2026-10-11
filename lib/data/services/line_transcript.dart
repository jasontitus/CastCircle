/// The transcript of one spoken line, kept whole across everything the
/// platform recognizer does to its own text.
///
/// The recognizer's text for an utterance is not append-only. It ends a
/// session after a pause and starts the next one from nothing; it can also
/// start over INSIDE a session, with no final result and no error — the next
/// partial simply holds only the newest words. A line was scored against
/// whatever the recognizer currently showed, so a 34-second speech delivered
/// in full ended at a 5% match and sat until the timeout (field, build 170,
/// 2026-10-10: the take is complete; the score was over the threshold two
/// thirds of the way through and 5% at the end).
///
/// So the text is held here in segments. A segment is closed when its session
/// ends, and also when the recognizer's text stops being a continuation of
/// what it showed a moment ago. A REVISION (the recognizer rewriting or
/// retracting its last words) must still be honoured, so the two are told
/// apart by where the new text starts: a revision keeps the segment's opening
/// words, a fresh start does not.
class LineTranscript {
  final List<String> _closed = [];
  String _live = '';

  /// What the live segment showed before it shrank, while it is still unclear
  /// whether that was a revision or a fresh start.
  String? _beforeShrink;

  /// How many times the recognizer started over inside a session.
  int restartsInSession = 0;

  /// Words in closed segments (for diagnostics; never the words themselves).
  int get closedWordCount =>
      _closed.fold(0, (sum, segment) => sum + _words(segment).length);

  /// The whole line as heard so far.
  String get text => _join([..._closed, _live]);

  /// Start a new line.
  void reset() {
    _closed.clear();
    _live = '';
    _beforeShrink = null;
    restartsInSession = 0;
  }

  /// The recognizer's current text for the live session. Returns [text].
  String update(String recognized) {
    final next = recognized.trim();
    final nextWords = _words(next);
    final held = _beforeShrink;

    if (held != null) {
      final heldWords = _words(held);
      if (_startsElsewhere(nextWords, heldWords)) {
        _close(held);
      } else if (nextWords.length >= heldWords.length ||
          nextWords.length >= _opening) {
        _beforeShrink = null; // same opening: it was a revision
      }
    } else {
      final liveWords = _words(_live);
      if (nextWords.isEmpty && liveWords.isNotEmpty) {
        _close(_live);
      } else if (nextWords.length * 2 <= liveWords.length) {
        // Only a collapse can be a fresh start. Losing a word or two is the
        // recognizer revising, even when it rewrites the opening ("Go thou
        // ways" becoming "Goth ways" in the captured take).
        if (_startsElsewhere(nextWords, liveWords)) {
          _close(_live);
        } else {
          _beforeShrink = _live;
        }
      }
    }

    _live = next;
    return text;
  }

  /// The live session ended (final result, error, or the recognizer giving
  /// up). Its text is kept; the next session starts a new segment.
  void endSession() {
    final held = _beforeShrink;
    if (held != null) {
      // Still undecided, and no more evidence is coming: a word or two that
      // happen to match the old opening. Losing a heard passage strands the
      // actor; keeping a retracted one adds words to a transcript whose
      // scoring tolerates extras.
      _close(held);
    }
    if (_live.isNotEmpty) _closed.add(_live);
    _live = '';
  }

  void _close(String segment) {
    if (segment.isNotEmpty) _closed.add(segment);
    _beforeShrink = null;
    restartsInSession++;
  }

  /// How many opening words decide between a revision and a fresh start.
  /// Only the opening is compared: a revision that drops or adds one word
  /// shifts everything after it, and must not read as a fresh start.
  static const _opening = 6;

  /// Whether [next] is a fresh start rather than a revision of [previous]:
  /// fewer than half its opening words sit where [previous] had them.
  static bool _startsElsewhere(List<String> next, List<String> previous) {
    if (next.isEmpty) return false;
    final compared = next.length < _opening ? next.length : _opening;
    var inPlace = 0;
    for (var i = 0; i < compared && i < previous.length; i++) {
      if (next[i] == previous[i]) inPlace++;
    }
    return inPlace * 2 < compared;
  }

  static final _notWord = RegExp(r"[^\w\s']");
  static final _space = RegExp(r'\s+');

  static List<String> _words(String text) => text
      .toLowerCase()
      .replaceAll(_notWord, '')
      .split(_space)
      .where((word) => word.isNotEmpty)
      .toList();

  static String _join(List<String> parts) =>
      parts.map((part) => part.trim()).where((p) => p.isNotEmpty).join(' ');
}
