import 'dart:math';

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
Map<String, String> matchLineIds(
  List<ScriptLine> previous,
  List<ScriptLine> imported,
) {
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
  var o = 0;
  var n = 0;
  for (var i = 0; i <= imported.length; i++) {
    final atEnd = i == imported.length;
    if (!atEnd && matchOfNew[i] < 0) continue;
    final oldEnd = atEnd ? previous.length : matchOfNew[i];
    var from = o;
    for (var j = n; j < i; j++) {
      for (var k = from; k < oldEnd; k++) {
        if (usedOld[k] || !_isCorrection(previous[k], imported[j])) continue;
        pair(k, j);
        from = k + 1;
        break;
      }
    }
    o = oldEnd + 1;
    n = i + 1;
  }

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

bool _isCorrection(ScriptLine a, ScriptLine b) {
  if (a.lineType != b.lineType ||
      _normalize(a.character) != _normalize(b.character)) {
    return false;
  }
  final left = _normalize(a.text).split(' ');
  final right = _normalize(b.text).split(' ');
  // One word out of three or fewer is too much change to call a typo.
  if (left.length < 4 || right.length < 4) return false;
  final remaining = <String, int>{};
  for (final word in left) {
    remaining.update(word, (count) => count + 1, ifAbsent: () => 1);
  }
  var shared = 0;
  for (final word in right) {
    final count = remaining[word] ?? 0;
    if (count == 0) continue;
    remaining[word] = count - 1;
    shared++;
  }
  return 2 * shared / (left.length + right.length) >= 0.7;
}
