import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import 'script_models.dart';

/// Fingerprint of a script as the cloud stores it: one hash per line (with its
/// position) and one for all scenes. Kept per production to tell what changed
/// since the last sync without storing a second copy of the script.
class ScriptContent {
  const ScriptContent({required this.lines, required this.scenes});

  factory ScriptContent.of(List<ScriptLine> lines, List<ScriptScene> scenes) =>
      ScriptContent(
        lines: {
          for (var i = 0; i < lines.length; i++)
            lines[i].id: '$i:${_lineHash(lines[i])}',
        },
        scenes: scenes.isEmpty
            ? ''
            : _hash([for (final s in scenes) _scene(s)]),
      );

  static const empty = ScriptContent(lines: {}, scenes: '');

  /// Line id to position and content hash.
  final Map<String, String> lines;

  /// Empty when the script has no scenes, which older clients also produced.
  final String scenes;

  bool sameLines(ScriptContent other) {
    if (lines.length != other.lines.length) return false;
    for (final entry in lines.entries) {
      if (other.lines[entry.key] != entry.value) return false;
    }
    return true;
  }

  /// Whether the cloud holding [cloud] means nobody has changed the script
  /// since this content was synced. Missing cloud scenes are not a change:
  /// scripts shared by early versions have none.
  bool isUnchangedIn(ScriptContent cloud) =>
      sameLines(cloud) && (cloud.scenes.isEmpty || cloud.scenes == scenes);

  String encode() => jsonEncode({'lines': lines, 'scenes': scenes});

  static ScriptContent? decode(String? encoded) {
    if (encoded == null) return null;
    final json = jsonDecode(encoded) as Map<String, dynamic>;
    return ScriptContent(
      lines: (json['lines'] as Map).cast<String, String>(),
      scenes: json['scenes'] as String,
    );
  }

  // Lines are immutable and an edit replaces only the edited one, so the hash
  // is computed once per line rather than once per save.
  static final _lineHashes = Expando<String>();

  static String _lineHash(ScriptLine line) => _lineHashes[line] ??= _hash([
    line.act,
    line.scene,
    line.lineNumber,
    line.character,
    line.text,
    line.lineType.name,
    line.stageDirection,
    line.multiCharacters,
  ]);

  // Scene ids are left out: scenes rebuilt from line tags get new ones.
  static List<Object> _scene(ScriptScene scene) => [
    scene.act,
    scene.sceneName,
    scene.location,
    scene.description,
    scene.startLineIndex,
    scene.endLineIndex,
    scene.characters,
  ];

  static String _hash(Object value) => crypto.sha1
      .convert(utf8.encode(jsonEncode(value)))
      .toString()
      .substring(0, 20);
}

/// What this device last knew about the cloud copy of a script.
class ScriptSyncState {
  const ScriptSyncState({this.revision, this.content, this.inFlight});

  /// `productions.script_revision` that [content] belongs to. Null when the
  /// script was never synced by a version that records revisions; [content] is
  /// then what this device had before its first unsynced edit.
  final String? revision;
  final ScriptContent? content;

  /// Content of a push whose outcome is not known yet. If the reply was lost,
  /// finding it in the cloud means our own push arrived.
  final ScriptContent? inFlight;
}

/// A complete, consistent script read from the cloud.
class CloudScript {
  const CloudScript({
    required this.revision,
    required this.lines,
    required this.scenes,
  });

  factory CloudScript.fromRows({
    required String? revision,
    required List<Map<String, dynamic>> lines,
    required List<Map<String, dynamic>> scenes,
  }) => CloudScript(
    revision: revision,
    lines: lines.map(scriptLineFromCloudRow).toList(),
    scenes: _scenesFromRows(scenes, lines.length),
  );

  final String? revision;
  final List<ScriptLine> lines;

  /// Empty when the cloud has none or their ranges do not fit [lines]. The
  /// caller then derives scenes from the line tags rather than serving a
  /// wrong slice to rehearsal.
  final List<ScriptScene> scenes;

  ScriptContent get content => ScriptContent.of(lines, scenes);

  static List<ScriptScene> _scenesFromRows(
    List<Map<String, dynamic>> rows,
    int lineCount,
  ) {
    final scenes = <ScriptScene>[];
    for (final row in rows) {
      final start = row['start_line_index'] as int? ?? 0;
      final end = row['end_line_index'] as int? ?? -1;
      if (start < 0 || end < start || end >= lineCount) return const [];
      scenes.add(
        ScriptScene(
          id: row['id'] as String,
          act: row['act'] as String? ?? '',
          sceneName: row['scene_name'] as String? ?? '',
          location: row['location'] as String? ?? '',
          description: row['description'] as String? ?? '',
          startLineIndex: start,
          endLineIndex: end,
          characters: (row['characters'] as String? ?? '')
              .split(',')
              .where((c) => c.isNotEmpty)
              .toList(),
        ),
      );
    }
    return scenes;
  }
}

ScriptLine scriptLineFromCloudRow(Map<String, dynamic> row) => ScriptLine(
  id: row['id'] as String,
  act: row['act'] as String? ?? '',
  scene: row['scene'] as String? ?? '',
  lineNumber: row['line_number'] as int? ?? 0,
  orderIndex: row['order_index'] as int? ?? 0,
  character: row['character'] as String? ?? '',
  text: row['line_text'] as String? ?? '',
  // asNameMap fallback: one unknown line_type (newer app version, bad row)
  // degrades that line to dialogue instead of failing the whole script.
  lineType:
      LineType.values.asNameMap()[row['line_type'] as String? ?? 'dialogue'] ??
      LineType.dialogue,
  stageDirection: row['stage_direction'] as String? ?? '',
  multiCharacters:
      (row['multi_characters'] as List?)?.cast<String>() ?? const [],
);

/// The cloud does not know where a line was in the scanned script. Take that
/// from the [stored] line, and how well it was read while the words are the
/// same.
List<ScriptLine> withScanDetails(
  List<ScriptLine> cloud,
  List<ScriptLine> stored,
) {
  final known = {for (final line in stored) line.id: line};
  return [
    for (final line in cloud)
      if (known[line.id] case final old?
          when old.sourcePage != null || old.ocrConfidence != null)
        line.copyWith(
          sourcePage: () => old.sourcePage,
          sourceLineOnPage: () => old.sourceLineOnPage,
          ocrConfidence: () => old.text == line.text ? old.ocrConfidence : null,
        )
      else
        line,
  ];
}

/// One row of the `replace_script` and `save_script_changes` payloads.
Map<String, dynamic> scriptLineToCloudRow(
  String productionId,
  ScriptLine line,
  int position,
) => {
  // Preserve the line id so it's STABLE across the cast. Without this the
  // cloud regenerates ids on every push, and recordings (keyed by line id)
  // are orphaned for everyone who later pulls the script — they fall back
  // to TTS because no line matches.
  'id': line.id,
  'production_id': productionId,
  'order_index': position,
  'act': line.act,
  'scene': line.scene,
  'line_number': line.lineNumber,
  'character': line.character,
  'line_text': line.text,
  'line_type': line.lineType.name,
  'stage_direction': line.stageDirection,
  // Shared/ensemble lines ("BOTH", "MACBETH AND LENNOX") lose their
  // character list without this — joiners then never see those lines
  // under "my lines" and are never prompted to record them.
  'multi_characters': line.multiCharacters.isEmpty
      ? null
      : line.multiCharacters,
};

List<Map<String, dynamic>> scriptScenesToCloudRows(
  String productionId,
  List<ScriptScene> scenes,
) => [
  for (final (order, scene) in scenes.indexed)
    {
      'id': scene.id,
      'production_id': productionId,
      'sort_order': order,
      'scene_name': scene.sceneName,
      'act': scene.act,
      'location': scene.location,
      'description': scene.description,
      'start_line_index': scene.startLineIndex,
      'end_line_index': scene.endLineIndex,
      'characters': scene.characters.join(','),
    },
];

/// A line that cannot leave the shared script yet because someone recorded it.
class RecordedLine {
  const RecordedLine({
    required this.lineId,
    required this.character,
    required this.text,
    this.recordedBy = const [],
  });

  final String lineId;
  final String character;
  final String text;
  final List<String> recordedBy;
}

/// The cloud script is not the version this device last saw (CC001).
class ScriptConflictException implements Exception {
  const ScriptConflictException();

  @override
  String toString() => 'The script was changed on another device.';
}

/// The push would remove lines that people have recorded (CC002).
class RecordedLinesException implements Exception {
  const RecordedLinesException(this.lines);

  /// The server stops naming lines here, even when more are recorded.
  static const maxNamed = 50;

  /// Empty when the server is too old to name them.
  final List<RecordedLine> lines;

  @override
  String toString() => 'Some of the lines you removed have been recorded.';
}

/// The server could not apply a partial save (CC003); send the whole script.
class ScriptChangesRejectedException implements Exception {
  const ScriptChangesRejectedException();
}

/// The server does not offer a function this app version uses.
class ServerTooOldException implements Exception {
  const ServerTooOldException(this.function);
  final String function;

  @override
  String toString() => 'This is not available yet. Please try again later.';
}

/// A cloud read that does not add up to what the server says it holds.
class IncompleteReadException implements Exception {
  const IncompleteReadException({
    required this.what,
    required this.got,
    this.expected,
  });

  final String what;
  final int got;
  final int? expected;

  @override
  String toString() => 'Could not load all of the $what. Please try again.';
}

/// Something about a script push that only the organizer can decide.
sealed class ScriptSyncIssue {
  const ScriptSyncIssue({required this.productionId, required this.title});

  final String productionId;
  final String title;
}

/// The script changed both here and in the cast's copy.
class ScriptConflictIssue extends ScriptSyncIssue {
  const ScriptConflictIssue({
    required super.productionId,
    required super.title,
    required this.localLines,
    required this.cloud,
  });

  final List<ScriptLine> localLines;
  final CloudScript cloud;
}

/// Lines were removed here that people have recorded.
class RecordedLinesIssue extends ScriptSyncIssue {
  const RecordedLinesIssue({
    required super.productionId,
    required super.title,
    required this.lines,
    this.canRemove = true,
    this.mayBeMore = false,
  });

  final List<RecordedLine> lines;

  /// The server names a limited number of lines at a time.
  final bool mayBeMore;

  /// False on servers that cannot delete recordings together with a line.
  final bool canRemove;
}

enum ScriptSyncDecision {
  keepMine,
  useCastVersion,
  restoreLines,
  removeLinesAndRecordings,

  /// Closed without choosing. Asked again when the production is reopened.
  later,
}
