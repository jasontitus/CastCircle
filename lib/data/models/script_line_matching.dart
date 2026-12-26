import 'dart:math';

import 'package:collection/collection.dart' show lowerBound;

import 'script_models.dart';

/// Give the lines of a re-imported script the ids of the lines they replace,
/// so recordings made against the old script stay attached.
///
/// Every import creates new ids. A line is the same line when the character
/// and the words match, ignoring case, spacing and punctuation. Matching
/// follows script order, so repeated lines ("Yes.") pair up with the right
/// occurrence, and moved passages are matched afterwards. Between two matched
/// lines, a line by the same character with nearly the same words also counts:
/// that is a corrected typo, not a new line.
///
/// A name can change as well, for instance when a newer version of the app
/// reads the same file better. The same text at the same place stays the same
/// line when only the end of the name was found elsewhere ("MRS" saying
/// "Alving. Yes."), or when the old name is gone from the script and the new
/// one was not there before. A line that went from one character to another
/// is a new line, even with the same words: somebody else has to record it.
///
/// Returns [imported] itself when nothing matched.
List<ScriptLine> preserveLineIds(
  List<ScriptLine> previous,
  List<ScriptLine> imported,
) {
  final idFor = matchLineIds(previous, imported);
  if (idFor.isEmpty) return imported;
  return [
    for (final line in imported)
      idFor[line.id] == null ? line : line.copyWith(id: idFor[line.id]),
  ];
}

/// New line id to previous line id, for every line [preserveLineIds] keeps.
///
/// Pass [wholeScripts] false when lines were left out of either list: then
/// nothing says whether a name is gone or new.
Map<String, String> matchLineIds(
  List<ScriptLine> previous,
  List<ScriptLine> imported, {
  bool wholeScripts = true,
}) {
  final oldKeys = [for (final l in previous) _key(l)];
  final newKeys = [for (final l in imported) _key(l)];
  final matchOfNew = List.filled(imported.length, -1);
  final usedOld = List.filled(previous.length, false);

  void pair(int o, int n) {
    matchOfNew[n] = o;
    usedOld[o] = true;
  }

  _matchInOrder(oldKeys, newKeys, 0, oldKeys.length, 0, newKeys.length, pair);

  // "Yes." matches every "Yes.". Take the one spoken right before the next
  // matched line, unless it already follows on from the previous one.
  for (var i = imported.length - 2; i >= 0; i--) {
    final current = matchOfNew[i];
    final better = matchOfNew[i + 1] - 1;
    if (current < 0 || better <= current || usedOld[better]) continue;
    if (oldKeys[better] != newKeys[i]) continue;
    if (i > 0 && matchOfNew[i - 1] == current - 1) continue;
    usedOld[current] = false;
    pair(better, i);
  }

  // Corrected lines sit between the same two matched neighbours.
  final corrections = _Corrections(previous);
  var o = 0;
  var n = 0;
  for (var i = 0; i <= imported.length; i++) {
    final atEnd = i == imported.length;
    if (!atEnd && matchOfNew[i] < 0) continue;
    final oldEnd = atEnd ? previous.length : matchOfNew[i];
    var from = o;
    for (var j = n; j < i && from < oldEnd; j++) {
      final k = corrections.firstOf(imported[j], from, oldEnd, usedOld);
      if (k == null) continue;
      pair(k, j);
      from = k + 1;
    }
    o = oldEnd + 1;
    n = i + 1;
  }

  _matchDividedNames(previous, imported, matchOfNew, pair);
  if (wholeScripts) _matchRenamed(previous, imported, matchOfNew, pair);

  // Whatever is left with identical words was moved; pair in order.
  final leftovers = <String, List<int>>{};
  for (var i = 0; i < previous.length; i++) {
    if (!usedOld[i]) (leftovers[oldKeys[i]] ??= []).add(i);
  }
  for (var i = 0; i < imported.length; i++) {
    if (matchOfNew[i] >= 0) continue;
    final candidates = leftovers[newKeys[i]];
    if (candidates != null && candidates.isNotEmpty) {
      pair(candidates.removeAt(0), i);
    }
  }

  return {
    for (var i = 0; i < imported.length; i++)
      if (matchOfNew[i] >= 0) imported[i].id: previous[matchOfNew[i]].id,
  };
}

final _notWord = RegExp(r"[^\p{L}\p{N}]+", unicode: true);

String _normalize(String text) =>
    text.toLowerCase().replaceAll(_notWord, ' ').trim();

String _key(ScriptLine line) {
  final words = _normalize(line.text);
  // Lines made only of punctuation ("...", "—") still need to be told apart.
  return '${line.lineType.name}|${_normalize(line.character)}|'
      '${words.isEmpty ? line.text.trim() : words}';
}

/// The places between matched lines that still have lines on both sides, as
/// the indexes of those lines. The matches have to be in script order.
List<(List<int>, List<int>)> _gaps(int oldLength, List<int> matchOfNew) {
  final gaps = <(List<int>, List<int>)>[];
  var o = 0;
  var n = 0;
  for (var i = 0; i <= matchOfNew.length; i++) {
    final atEnd = i == matchOfNew.length;
    if (!atEnd && matchOfNew[i] < 0) continue;
    final oldEnd = atEnd ? oldLength : matchOfNew[i];
    if (o < oldEnd && n < i) {
      gaps.add((
        [for (var k = o; k < oldEnd; k++) k],
        [for (var k = n; k < i; k++) k],
      ));
    }
    o = oldEnd + 1;
    n = i + 1;
  }
  return gaps;
}

final _direction = RegExp(r'[(\[{][^()\[\]{}]*[)\]}]');

/// Pair lines whose name and spoken words are the same text, divided at
/// another place: "MRS" saying "Alving. Yes." and "MRS. ALVING" saying "Yes."
void _matchDividedNames(
  List<ScriptLine> previous,
  List<ScriptLine> imported,
  List<int> matchOfNew,
  void Function(int oldIndex, int newIndex) pair,
) {
  // A line without spoken words gets a key of its own.
  String key(ScriptLine line, String side, int index) {
    final spoken = _normalize(line.text.replaceAll(_direction, ' '));
    return spoken.isEmpty
        ? '$side$index'
        : '${line.lineType.name}|${_normalize(line.character)} $spoken';
  }

  for (final (olds, news) in _gaps(previous.length, matchOfNew)) {
    final oldKeys = [for (final i in olds) key(previous[i], 'old', i)];
    final newKeys = [for (final i in news) key(imported[i], 'new', i)];
    _matchInOrder(
      oldKeys,
      newKeys,
      0,
      olds.length,
      0,
      news.length,
      (o, n) => pair(olds[o], news[n]),
    );
  }
}

/// Pair lines with the same words when the character was renamed: the old name
/// is gone and the new one did not exist. The place has to be certain: next to
/// a line that is matched, and no second line there with these words.
void _matchRenamed(
  List<ScriptLine> previous,
  List<ScriptLine> imported,
  List<int> matchOfNew,
  void Function(int oldIndex, int newIndex) pair,
) {
  Set<String> names(List<ScriptLine> lines) => {
    for (final line in lines) ...{
      _normalize(line.character),
      ...line.multiCharacters.map(_normalize),
    },
  };
  final oldNames = names(previous);
  final newNames = names(imported);
  bool isDialogue(ScriptLine line) => line.lineType == LineType.dialogue;
  String words(ScriptLine line) => _normalize(line.text);

  /// Index of the speech before or after, or an end of the script.
  int next(List<ScriptLine> lines, int from, int step) {
    var i = from + step;
    while (i >= 0 && i < lines.length && !isDialogue(lines[i])) {
      i += step;
    }
    return i;
  }

  final candidates = <(int, int)>[];
  for (final (olds, news) in _gaps(previous.length, matchOfNew)) {
    Map<String, List<int>> byWords(List<int> indexes, List<ScriptLine> lines) {
      final result = <String, List<int>>{};
      for (final i in indexes) {
        if (isDialogue(lines[i])) (result[words(lines[i])] ??= []).add(i);
      }
      return result;
    }

    final inNew = byWords(news, imported);
    for (final MapEntry(key: text, value: o) in byWords(
      olds,
      previous,
    ).entries) {
      final n = inNew[text];
      if (text.isEmpty || o.length != 1 || n == null || n.length != 1) continue;
      final before = _normalize(previous[o.single].character);
      final after = _normalize(imported[n.single].character);
      if (before.isEmpty || after.isEmpty) continue;
      if (newNames.contains(before) || oldNames.contains(after)) continue;
      candidates.add((o.single, n.single));
    }
  }

  // Each one found makes the place of its neighbours certain.
  bool isAnchored(int o, int n, int step) {
    final besideNew = next(imported, n, step);
    return besideNew >= 0 &&
        besideNew < imported.length &&
        matchOfNew[besideNew] >= 0 &&
        matchOfNew[besideNew] == next(previous, o, step);
  }

  for (final order in [candidates, candidates.reversed.toList()]) {
    for (final (o, n) in order) {
      if (matchOfNew[n] >= 0) continue;
      if (isAnchored(o, n, -1) || isAnchored(o, n, 1)) pair(o, n);
    }
  }
}

/// Pair equal keys in script order: shared ends first, then lines that occur
/// exactly once on both sides as fixed points, then the gaps between those.
void _matchInOrder(
  List<String> oldKeys,
  List<String> newKeys,
  int oldStart,
  int oldEnd,
  int newStart,
  int newEnd,
  void Function(int oldIndex, int newIndex) pair,
) {
  while (oldStart < oldEnd &&
      newStart < newEnd &&
      oldKeys[oldStart] == newKeys[newStart]) {
    pair(oldStart++, newStart++);
  }
  while (oldStart < oldEnd &&
      newStart < newEnd &&
      oldKeys[oldEnd - 1] == newKeys[newEnd - 1]) {
    pair(--oldEnd, --newEnd);
  }
  if (oldStart == oldEnd || newStart == newEnd) return;

  if ((oldEnd - oldStart) * (newEnd - newStart) <= 250000) {
    _longestCommonSequence(
      oldKeys,
      newKeys,
      oldStart,
      oldEnd,
      newStart,
      newEnd,
      pair,
    );
    return;
  }

  final anchors = _uniqueAnchors(
    oldKeys,
    newKeys,
    oldStart,
    oldEnd,
    newStart,
    newEnd,
  );
  if (anchors.isEmpty) return; // the caller pairs leftovers in order
  var o = oldStart;
  var n = newStart;
  for (final (anchorOld, anchorNew) in anchors) {
    _matchInOrder(oldKeys, newKeys, o, anchorOld, n, anchorNew, pair);
    pair(anchorOld, anchorNew);
    o = anchorOld + 1;
    n = anchorNew + 1;
  }
  _matchInOrder(oldKeys, newKeys, o, oldEnd, n, newEnd, pair);
}

void _longestCommonSequence(
  List<String> oldKeys,
  List<String> newKeys,
  int oldStart,
  int oldEnd,
  int newStart,
  int newEnd,
  void Function(int oldIndex, int newIndex) pair,
) {
  final rows = oldEnd - oldStart;
  final columns = newEnd - newStart;
  final best = List.generate(rows + 1, (_) => List.filled(columns + 1, 0));
  for (var i = rows - 1; i >= 0; i--) {
    for (var j = columns - 1; j >= 0; j--) {
      best[i][j] = oldKeys[oldStart + i] == newKeys[newStart + j]
          ? best[i + 1][j + 1] + 1
          : max(best[i + 1][j], best[i][j + 1]);
    }
  }
  var i = 0;
  var j = 0;
  while (i < rows && j < columns) {
    if (oldKeys[oldStart + i] == newKeys[newStart + j]) {
      pair(oldStart + i++, newStart + j++);
    } else if (best[i + 1][j] >= best[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }
}

/// Keys that occur once on each side, reduced to those in the same order.
List<(int, int)> _uniqueAnchors(
  List<String> oldKeys,
  List<String> newKeys,
  int oldStart,
  int oldEnd,
  int newStart,
  int newEnd,
) {
  Map<String, int> once(List<String> keys, int start, int end) {
    final seen = <String, int>{};
    for (var i = start; i < end; i++) {
      seen.update(keys[i], (_) => -1, ifAbsent: () => i);
    }
    return seen..removeWhere((_, index) => index < 0);
  }

  final inOld = once(oldKeys, oldStart, oldEnd);
  final inNew = once(newKeys, newStart, newEnd);
  final pairs = [
    for (final MapEntry(:key, value: newIndex) in inNew.entries)
      if (inOld[key] != null) (inOld[key]!, newIndex),
  ]..sort((a, b) => a.$2.compareTo(b.$2));

  final tails = <int>[];
  final previous = List.filled(pairs.length, -1);
  for (var i = 0; i < pairs.length; i++) {
    var low = 0;
    var high = tails.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (pairs[tails[mid]].$1 < pairs[i].$1) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low > 0) previous[i] = tails[low - 1];
    if (low == tails.length) {
      tails.add(i);
    } else {
      tails[low] = i;
    }
  }
  final result = <(int, int)>[];
  for (var i = tails.isEmpty ? -1 : tails.last; i >= 0; i = previous[i]) {
    result.add(pairs[i]);
  }
  return result.reversed.toList();
}

/// Finds the previous line that an imported one corrects.
///
/// Comparing every line with every other one takes many seconds when a long
/// script is replaced by a different one. Two versions of a line share most
/// words, so at least one of the rarer words too: only lines that have one of
/// those are compared.
class _Corrections {
  _Corrections(this._previous);

  final List<ScriptLine> _previous;
  late final List<List<String>> _words = [
    for (final line in _previous) _wordsOf(line),
  ];

  /// The lines, in script order, in which each speaker says each word.
  late final Map<String, Map<String, List<int>>> _linesWith = () {
    final result = <String, Map<String, List<int>>>{};
    for (final (i, words) in _words.indexed) {
      if (words.length < _fewestWords) continue;
      final ofSpeaker = result[_speaker(_previous[i])] ??= {};
      for (final word in words.toSet()) {
        (ofSpeaker[word] ??= []).add(i);
      }
    }
    return result;
  }();

  /// One word out of three or fewer is too much change to call a typo.
  static const _fewestWords = 4;

  static List<String> _wordsOf(ScriptLine line) =>
      _normalize(line.text).split(' ');

  static String _speaker(ScriptLine line) =>
      '${line.lineType.name}|${_normalize(line.character)}';

  /// The first unused line in [start]..<[end] that [line] corrects.
  int? firstOf(ScriptLine line, int start, int end, List<bool> used) {
    final words = _wordsOf(line);
    if (words.length < _fewestWords) return null;
    final ofSpeaker = _linesWith[_speaker(line)];
    if (ofSpeaker == null) return null;

    final counts = <String, int>{};
    for (final word in words) {
      counts.update(word, (count) => count + 1, ifAbsent: () => 1);
    }
    // 70% alike means that at least 7 of 13 words are shared, so any selection
    // larger than the other 6 has a shared one. Look up the rarest.
    final byRarity = [for (final word in words) (word, ofSpeaker[word])]
      ..sort((a, b) => (a.$2?.length ?? 0).compareTo(b.$2?.length ?? 0));
    final mustShareOne = words.length - words.length * 7 ~/ 13 + 1;

    var first = end;
    String? before;
    for (final (word, lines) in byRarity.take(mustShareOne)) {
      if (lines == null || word == before) continue;
      before = word;
      for (var i = lowerBound(lines, start); i < lines.length; i++) {
        final candidate = lines[i];
        if (candidate >= first) break;
        if (used[candidate]) continue;
        if (_isAlike(_words[candidate], words.length, counts)) {
          first = candidate;
        }
      }
    }
    return first == end ? null : first;
  }

  static bool _isAlike(List<String> left, int length, Map<String, int> counts) {
    final total = left.length + length;
    if (2 * min(left.length, length) / total < 0.7) return false;
    final seen = <String, int>{};
    var shared = 0;
    for (final word in left) {
      final count = counts[word];
      if (count == null) continue;
      final used = seen[word] ?? 0;
      if (used == count) continue;
      seen[word] = used + 1;
      shared++;
    }
    return 2 * shared / total >= 0.7;
  }
}
