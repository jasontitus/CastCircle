/// Line type classification for script parsing.
enum LineType { dialogue, stageDirection, header, song }

/// OCR review classification for a script line.
///
/// Computed at import time from the merged OCR signal (dictionary validity +
/// Paddle rec-confidence). This is a transient, in-memory field used to drive
/// the import "Review OCR" surface; it is NOT persisted to the database.
enum OcrReviewStatus {
  /// Line looks clean — no review needed.
  ok,

  /// Genuinely-bad-but-editable line — surface it for inline correction.
  review,

  /// Low confidence AND low dictionary validity — likely a margin note or
  /// handwriting annotation rather than dialogue.
  likelyNotScript,
}

/// A single line in a parsed script.
class ScriptLine {
  final String id;
  final String act;
  final String scene;
  final int lineNumber;
  final int orderIndex;
  final String character; // empty for stage directions and headers
  final String text;
  final LineType lineType;
  final String stageDirection; // inline direction like "(Smiling:)"
  final double?
  ocrConfidence; // OCR confidence 0.0–1.0, null for non-OCR imports
  final int? sourcePage; // 1-based page from original PDF
  final int? sourceLineOnPage; // 1-based line within that page

  /// OCR review classification, computed at import time from the merged signal.
  /// Transient (NOT persisted to the DB); drives the import "Review OCR" UI.
  /// Defaults to [OcrReviewStatus.ok].
  final OcrReviewStatus reviewStatus;

  /// Individual characters for multi-character lines (e.g., "JOHN AND MARY"
  /// → ["JOHN", "MARY"]). Empty for single-character lines.
  final List<String> multiCharacters;

  const ScriptLine({
    required this.id,
    required this.act,
    required this.scene,
    required this.lineNumber,
    required this.orderIndex,
    required this.character,
    required this.text,
    required this.lineType,
    this.stageDirection = '',
    this.multiCharacters = const [],
    this.ocrConfidence,
    this.sourcePage,
    this.sourceLineOnPage,
    this.reviewStatus = OcrReviewStatus.ok,
  });

  /// Whether this line is spoken by (or includes) the given character.
  /// For multi-character lines, returns true if the character is one of
  /// the individuals.
  bool isForCharacter(String name) {
    if (character == name) return true;
    return multiCharacters.contains(name);
  }

  /// Page:line reference string (e.g., "p12:5"). Uses source page if
  /// available, otherwise computes from orderIndex.
  String get pageLineRef {
    if (sourcePage != null && sourceLineOnPage != null) {
      return 'p$sourcePage:$sourceLineOnPage';
    }
    // Fallback: compute from position (42 lines per page convention)
    final page = (orderIndex ~/ 42) + 1;
    final line = (orderIndex % 42) + 1;
    return 'p$page:$line';
  }

  ScriptLine copyWith({
    String? id,
    String? act,
    String? scene,
    int? lineNumber,
    int? orderIndex,
    String? character,
    String? text,
    LineType? lineType,
    String? stageDirection,
    List<String>? multiCharacters,
    double? Function()? ocrConfidence,
    int? Function()? sourcePage,
    int? Function()? sourceLineOnPage,
    OcrReviewStatus? reviewStatus,
  }) {
    return ScriptLine(
      id: id ?? this.id,
      act: act ?? this.act,
      scene: scene ?? this.scene,
      lineNumber: lineNumber ?? this.lineNumber,
      orderIndex: orderIndex ?? this.orderIndex,
      character: character ?? this.character,
      text: text ?? this.text,
      lineType: lineType ?? this.lineType,
      stageDirection: stageDirection ?? this.stageDirection,
      multiCharacters: multiCharacters ?? this.multiCharacters,
      ocrConfidence: ocrConfidence != null
          ? ocrConfidence()
          : this.ocrConfidence,
      sourcePage: sourcePage != null ? sourcePage() : this.sourcePage,
      sourceLineOnPage: sourceLineOnPage != null
          ? sourceLineOnPage()
          : this.sourceLineOnPage,
      reviewStatus: reviewStatus ?? this.reviewStatus,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'act': act,
    'scene': scene,
    'line_number': lineNumber,
    'order_index': orderIndex,
    'character': character,
    'text': text,
    'line_type': lineType.name,
    'stage_direction': stageDirection,
    if (multiCharacters.isNotEmpty) 'multi_characters': multiCharacters,
    if (ocrConfidence != null) 'ocr_confidence': ocrConfidence,
    if (sourcePage != null) 'source_page': sourcePage,
    if (sourceLineOnPage != null) 'source_line_on_page': sourceLineOnPage,
  };

  factory ScriptLine.fromJson(Map<String, dynamic> json) => ScriptLine(
    id: json['id'] as String,
    act: json['act'] as String? ?? '',
    scene: json['scene'] as String? ?? '',
    lineNumber: json['line_number'] as int,
    orderIndex: json['order_index'] as int,
    character: json['character'] as String? ?? '',
    text: json['text'] as String,
    lineType: LineType.values.byName(json['line_type'] as String),
    stageDirection: json['stage_direction'] as String? ?? '',
    multiCharacters:
        (json['multi_characters'] as List?)?.cast<String>() ?? const [],
    ocrConfidence: (json['ocr_confidence'] as num?)?.toDouble(),
    sourcePage: json['source_page'] as int?,
    sourceLineOnPage: json['source_line_on_page'] as int?,
  );
}

/// Gender assigned to a character, used for voice pool selection.
enum CharacterGender { female, male, nonGendered }

/// A character/role in the production.
class ScriptCharacter {
  final String name;
  final int colorIndex;
  final int lineCount;
  final CharacterGender gender;

  const ScriptCharacter({
    required this.name,
    required this.colorIndex,
    required this.lineCount,
    this.gender = CharacterGender.female,
  });

  ScriptCharacter copyWith({
    String? name,
    int? colorIndex,
    int? lineCount,
    CharacterGender? gender,
  }) {
    return ScriptCharacter(
      name: name ?? this.name,
      colorIndex: colorIndex ?? this.colorIndex,
      lineCount: lineCount ?? this.lineCount,
      gender: gender ?? this.gender,
    );
  }
}

/// A scene within the script — the primary unit for rehearsal.
class ScriptScene {
  final String id;
  final String act;
  final String sceneName;
  final String location; // e.g. "Longbourn", "Netherfield Ball"
  final String description; // summary derived from transition direction
  final int startLineIndex; // index into ParsedScript.lines
  final int endLineIndex; // inclusive
  final List<String> characters; // characters who speak in this scene

  const ScriptScene({
    required this.id,
    required this.act,
    required this.sceneName,
    required this.location,
    required this.description,
    required this.startLineIndex,
    required this.endLineIndex,
    required this.characters,
  });

  /// Display label for scene picker.
  String get displayLabel {
    if (location.isNotEmpty) return '$sceneName — $location';
    return sceneName;
  }

  ScriptScene copyWith({
    String? id,
    String? act,
    String? sceneName,
    String? location,
    String? description,
    int? startLineIndex,
    int? endLineIndex,
    List<String>? characters,
  }) {
    return ScriptScene(
      id: id ?? this.id,
      act: act ?? this.act,
      sceneName: sceneName ?? this.sceneName,
      location: location ?? this.location,
      description: description ?? this.description,
      startLineIndex: startLineIndex ?? this.startLineIndex,
      endLineIndex: endLineIndex ?? this.endLineIndex,
      characters: characters ?? this.characters,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'act': act,
    'scene_name': sceneName,
    'location': location,
    'description': description,
    'start_line_index': startLineIndex,
    'end_line_index': endLineIndex,
    'characters': characters,
  };

  factory ScriptScene.fromJson(Map<String, dynamic> json) => ScriptScene(
    id: json['id'] as String,
    act: json['act'] as String? ?? '',
    sceneName: json['scene_name'] as String,
    location: json['location'] as String? ?? '',
    description: json['description'] as String? ?? '',
    startLineIndex: json['start_line_index'] as int,
    endLineIndex: json['end_line_index'] as int,
    characters: (json['characters'] as List).cast<String>(),
  );
}

/// A recording of a single script line by a cast member.
class Recording {
  final String id;
  final String scriptLineId;
  final String character;
  final String localPath; // local file path for playback
  final String? remoteUrl; // Supabase storage URL (null if not uploaded yet)
  final int durationMs;
  final DateTime recordedAt;

  /// Not shared, because the cast has a later take of the actor's own that was
  /// made on another device.
  final bool superseded;

  const Recording({
    required this.id,
    required this.scriptLineId,
    required this.character,
    required this.localPath,
    this.remoteUrl,
    required this.durationMs,
    required this.recordedAt,
    this.superseded = false,
  });

  Recording copyWith({
    String? id,
    String? scriptLineId,
    String? character,
    String? localPath,
    String? remoteUrl,
    int? durationMs,
    DateTime? recordedAt,
    bool? superseded,
  }) {
    return Recording(
      id: id ?? this.id,
      scriptLineId: scriptLineId ?? this.scriptLineId,
      character: character ?? this.character,
      localPath: localPath ?? this.localPath,
      remoteUrl: remoteUrl ?? this.remoteUrl,
      durationMs: durationMs ?? this.durationMs,
      recordedAt: recordedAt ?? this.recordedAt,
      superseded: superseded ?? this.superseded,
    );
  }
}

/// A complete parsed script.
class ParsedScript {
  final String title;
  final List<ScriptLine> lines;
  final List<ScriptCharacter> characters;
  final List<ScriptScene> scenes;
  final String rawText;

  const ParsedScript({
    required this.title,
    required this.lines,
    required this.characters,
    required this.scenes,
    required this.rawText,
  });

  /// Rebuild scene line ranges after the lines list changed (removals,
  /// insertions, reordering), matching lines by id.
  ///
  /// Scenes are POSITIONAL — [ScriptScene.startLineIndex]/[endLineIndex]
  /// index into [lines] — so ANY edit that shifts positions silently
  /// repoints every later scene at the wrong slice. The script itself still
  /// reads correctly everywhere (the editor and export walk `lines`), but
  /// rehearsal plays [linesInScene], so it pulls dialogue from a different
  /// part of the play. That was the field report: "the lines are all out of
  /// order in rehearsal, but the script is fine" after an OCR review pass
  /// removed not-script lines.
  ///
  /// Each line is first given a scene, and the ranges follow from that:
  /// a new line joins the scene of the line before it, and a moved line joins
  /// the scene it was dropped into. The result is ordered and never overlaps.
  ///
  /// Scene identity (id, name, location) is preserved; a scene whose lines
  /// were all removed is dropped.
  static List<ScriptScene> remapScenes(
    List<ScriptScene> scenes,
    List<ScriptLine> oldLines,
    List<ScriptLine> newLines,
  ) {
    const outside = -1;
    const undecided = -2;

    // Which scene each old line was in. Where ranges overlap (data saved by
    // older builds), the narrowest one is the real one.
    final oldOwner = List.filled(oldLines.length, outside);
    final oldWidth = List.filled(oldLines.length, oldLines.length + 1);
    for (var s = 0; s < scenes.length; s++) {
      final from = scenes[s].startLineIndex.clamp(0, oldLines.length);
      final to = (scenes[s].endLineIndex + 1).clamp(from, oldLines.length);
      for (var i = from; i < to; i++) {
        if (to - from < oldWidth[i]) {
          oldOwner[i] = s;
          oldWidth[i] = to - from;
        }
      }
    }
    final oldIndexById = <String, int>{
      for (var i = 0; i < oldLines.length; i++) oldLines[i].id: i,
    };
    final oldIndex = [for (final l in newLines) oldIndexById[l.id] ?? -1];
    final stayed = _linesInOriginalOrder(oldIndex);

    final owner = [
      for (var i = 0; i < newLines.length; i++)
        stayed.contains(i) ? oldOwner[oldIndex[i]] : undecided,
    ];
    _keepScenesMovedAsBlocks(owner, oldIndex, oldOwner);

    for (var i = 0; i < owner.length; i++) {
      if (owner[i] != undecided) continue;
      final before = i == 0 ? outside : owner[i - 1];
      var after = outside;
      for (var j = i + 1; j < owner.length; j++) {
        if (owner[j] == undecided) continue;
        after = owner[j];
        break;
      }
      final own = oldIndex[i] < 0 ? outside : oldOwner[oldIndex[i]];
      owner[i] = own != outside && (own == before || own == after)
          ? own
          : before != outside
          ? before
          : after;
    }
    _joinSplitScenes(owner);

    final remapped = <ScriptScene>[];
    var start = 0;
    while (start < owner.length) {
      var end = start;
      while (end + 1 < owner.length && owner[end + 1] == owner[start]) {
        end++;
      }
      if (owner[start] != outside) {
        final scene = scenes[owner[start]];
        remapped.add(
          scene.copyWith(
            startLineIndex: start,
            endLineIndex: end,
            characters: _updatedSpeakers(
              scene.characters,
              before: [
                for (var i = 0; i < oldLines.length; i++)
                  if (oldOwner[i] == owner[start]) oldLines[i],
              ],
              after: newLines.sublist(start, end + 1),
            ),
          ),
        );
      }
      start = end + 1;
    }
    assert(scenesAreOrdered(remapped, newLines.length));
    return remapped;
  }

  /// Whether [scenes] are in order, inside the script and free of overlaps.
  static bool scenesAreOrdered(List<ScriptScene> scenes, int lineCount) {
    var next = 0;
    for (final scene in scenes) {
      if (scene.startLineIndex < next ||
          scene.endLineIndex < scene.startLineIndex) {
        return false;
      }
      next = scene.endLineIndex + 1;
    }
    return next <= lineCount;
  }

  /// Positions of the largest set of lines still in their original relative
  /// order; every other surviving line was moved.
  static Set<int> _linesInOriginalOrder(List<int> oldIndex) {
    final tails = <int>[]; // position ending the best run of each length
    final previous = List.filled(oldIndex.length, -1);
    for (var i = 0; i < oldIndex.length; i++) {
      if (oldIndex[i] < 0) continue;
      var low = 0;
      var high = tails.length;
      while (low < high) {
        final mid = (low + high) ~/ 2;
        if (oldIndex[tails[mid]] < oldIndex[i]) {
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
    final result = <int>{};
    for (var i = tails.isEmpty ? -1 : tails.last; i >= 0; i = previous[i]) {
      result.add(i);
    }
    return result;
  }

  /// A whole scene moved to a scene boundary stays one scene, rather than
  /// being absorbed by its new neighbour.
  static void _keepScenesMovedAsBlocks(
    List<int> owner,
    List<int> oldIndex,
    List<int> oldOwner,
  ) {
    int originalScene(int i) => oldIndex[i] < 0 ? -1 : oldOwner[oldIndex[i]];
    final positions = <int, List<int>>{};
    for (var i = 0; i < owner.length; i++) {
      final scene = originalScene(i);
      if (scene >= 0) (positions[scene] ??= []).add(i);
    }
    for (final MapEntry(key: scene, value: lines) in positions.entries) {
      if (lines.any((i) => owner[i] >= 0)) continue;
      if (lines.last - lines.first + 1 != lines.length) continue;
      final before = lines.first == 0 ? -1 : originalScene(lines.first - 1);
      final after = lines.last + 1 == owner.length
          ? -1
          : originalScene(lines.last + 1);
      if (before >= 0 && before == after) continue;
      for (final i in lines) {
        owner[i] = scene;
      }
    }
  }

  /// A scene must be one range. Keep its longest stretch and give the rest to
  /// the scene before it.
  static void _joinSplitScenes(List<int> owner) {
    while (true) {
      final runs = <({int scene, int start, int end})>[];
      for (var i = 0; i < owner.length; i++) {
        if (runs.isNotEmpty && runs.last.scene == owner[i]) {
          final last = runs.removeLast();
          runs.add((scene: last.scene, start: last.start, end: i));
        } else {
          runs.add((scene: owner[i], start: i, end: i));
        }
      }
      final longest = <int, int>{};
      int length(int r) => runs[r].end - runs[r].start;
      for (var r = 0; r < runs.length; r++) {
        final best = longest[runs[r].scene];
        if (best == null || length(r) > length(best)) {
          longest[runs[r].scene] = r;
        }
      }
      final stray = [
        for (var r = 0; r < runs.length; r++)
          if (runs[r].scene >= 0 && longest[runs[r].scene] != r) r,
      ];
      if (stray.isEmpty) return;
      final r = stray.first;
      final before = r > 0 ? runs[r - 1].scene : -1;
      final after = r + 1 < runs.length ? runs[r + 1].scene : -1;
      final scene = before >= 0 ? before : after;
      for (var i = runs[r].start; i <= runs[r].end; i++) {
        owner[i] = scene;
      }
    }
  }

  static List<String> _updatedSpeakers(
    List<String> listed, {
    required List<ScriptLine> before,
    required List<ScriptLine> after,
  }) {
    Set<String> speakers(List<ScriptLine> lines) => {
      for (final line in lines)
        if (line.lineType == LineType.dialogue)
          if (line.multiCharacters.isNotEmpty)
            ...line.multiCharacters
          else if (line.character.isNotEmpty)
            line.character,
    };
    final spokeBefore = speakers(before);
    final speaksNow = speakers(after);
    return [
      for (final name in listed)
        if (speaksNow.contains(name) || !spokeBefore.contains(name)) name,
      for (final name in speaksNow)
        if (!listed.contains(name)) name,
    ];
  }

  /// Get all lines for a specific character, including multi-character lines
  /// where this character is one of the speakers.
  List<ScriptLine> linesForCharacter(String characterName) {
    return lines
        .where(
          (l) =>
              l.lineType == LineType.dialogue &&
              l.isForCharacter(characterName),
        )
        .toList();
  }

  /// Get lines within a specific scene.
  List<ScriptLine> linesInScene(ScriptScene scene) {
    if (lines.isEmpty) return [];
    // Clamp indices to valid range to handle stale scene data
    final start = scene.startLineIndex.clamp(0, lines.length - 1);
    final end = (scene.endLineIndex + 1).clamp(start, lines.length);
    if (start >= end) return [];
    return lines.sublist(start, end);
  }

  /// Get all lines in a specific act.
  List<ScriptLine> linesInAct(String act) {
    return lines.where((l) => l.act == act).toList();
  }

  /// Get scenes filtered to those containing a specific character.
  List<ScriptScene> scenesForCharacter(String characterName) {
    return scenes.where((s) => s.characters.contains(characterName)).toList();
  }

  /// Find the line index for a page:line reference.
  /// Searches by sourcePage/sourceLineOnPage first, falls back to computed.
  int? indexForRef(int page, int lineOnPage) {
    // Try exact source page match first
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].sourcePage == page &&
          lines[i].sourceLineOnPage == lineOnPage) {
        return i;
      }
    }
    // Fallback: computed from 42 lines/page
    final idx = (page - 1) * 42 + (lineOnPage - 1);
    if (idx < 0 || idx >= lines.length) return null;
    return idx;
  }

  /// Get unique act names in order.
  // Memoized via Expando (the class has a const constructor, so it can't
  // hold a mutable field): every access walked all lines, and UI code reads
  // `acts` repeatedly. Instances are immutable (copyWith builds new ones).
  static final _actsCache = Expando<List<String>>();
  List<String> get acts {
    final cached = _actsCache[this];
    if (cached != null) return cached;
    final seen = <String>{};
    return _actsCache[this] = lines
        .where((l) => l.act.isNotEmpty && seen.add(l.act))
        .map((l) => l.act)
        .toList();
  }
}
