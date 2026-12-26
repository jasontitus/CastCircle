import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/providers/script_saver.dart';

ScriptLine testLine(
  String id,
  String text, {
  String character = 'HAMLET',
  String act = 'ACT I',
  int number = 0,
}) => ScriptLine(
  id: id,
  act: act,
  scene: '',
  lineNumber: number,
  orderIndex: 0,
  character: character,
  text: text,
  lineType: LineType.dialogue,
);

ScriptScene testScene(String id, int start, int end) => ScriptScene(
  id: id,
  act: 'ACT I',
  sceneName: id,
  location: '',
  description: '',
  startLineIndex: start,
  endLineIndex: end,
  characters: const ['HAMLET'],
);

ParsedScript testScript(
  List<ScriptLine> lines, [
  List<ScriptScene> scenes = const [],
]) => ParsedScript(
  title: 'Hamlet',
  lines: lines,
  characters: const [],
  scenes: scenes,
  rawText: '',
);

/// The script part of the server, with the rules of the SQL functions: base
/// revisions must match, recorded lines cannot disappear unnoticed, and a
/// partial save has to add up.
class FakeScriptServer implements ScriptCloud {
  @override
  String? userId = 'me';

  /// False behaves like the server before the migration, seen through
  /// SupabaseService: no partial saves, no removal of recorded lines.
  bool migrated = true;

  final Map<String, List<Map<String, dynamic>>> lines = {};
  final Map<String, List<Map<String, dynamic>>> scenes = {};
  final Map<String, String?> revisions = {};
  final Map<String, Set<String>> recorded = {};

  /// Thrown by every call while set, like a dead connection.
  Object? offline;

  /// The next save is applied, but its reply gets lost.
  bool loseNextReply = false;

  /// Runs once, in the middle of the next save.
  Future<void> Function()? duringNextSave;

  final List<String> calls = [];
  List<Map<String, dynamic>> lastUpserts = const [];
  int _revision = 0;

  List<String> texts(String productionId) => [
    for (final row in lines[productionId] ?? const [])
      row['line_text'] as String,
  ];

  /// Somebody else saves [script], for example in the web editor.
  void editElsewhere(String productionId, ParsedScript script) =>
      _store(productionId, [
        for (final (i, line) in script.lines.indexed)
          scriptLineToCloudRow(productionId, line, i),
      ], scriptScenesToCloudRows(productionId, script.scenes));

  String _store(
    String productionId,
    List<Map<String, dynamic>> newLines,
    List<Map<String, dynamic>> newScenes,
  ) {
    lines[productionId] = newLines;
    scenes[productionId] = newScenes;
    return revisions[productionId] = 'revision-${++_revision}';
  }

  void _connect(String call) {
    calls.add(call);
    if (offline case final error?) throw error;
  }

  @override
  bool get canRemoveRecordedLines => migrated;

  @override
  Future<({String? revision, int lineCount})?> fetchHead(String id) async {
    _connect('head');
    return (revision: revisions[id], lineCount: lines[id]?.length ?? 0);
  }

  @override
  Future<CloudScript> fetchScript(String id) async {
    _connect('fetch');
    return CloudScript.fromRows(
      revision: revisions[id],
      lines: lines[id] ?? const [],
      scenes: scenes[id] ?? const [],
    );
  }

  @override
  Future<Set<String>> fetchRecordedLineIds(String id) async {
    _connect('recorded');
    return recorded[id] ?? {};
  }

  @override
  Future<String> saveScript({
    required String productionId,
    required List<Map<String, dynamic>> lines,
    required List<Map<String, dynamic>> scenes,
    String? baseRevision,
    List<String> removeRecorded = const [],
  }) async {
    _connect('replace');
    return _save(productionId, lines, scenes, baseRevision, removeRecorded);
  }

  @override
  Future<String> saveScriptChanges({
    required String productionId,
    required String baseRevision,
    required List<Map<String, dynamic>> upserts,
    required List<String> deletedIds,
    required List<Map<String, dynamic>> scenes,
    required int lineCount,
    List<String> removeRecorded = const [],
  }) async {
    if (!migrated) throw const ServerTooOldException('save_script_changes');
    _connect('changes');
    lastUpserts = upserts;
    final byId = <Object?, Map<String, dynamic>>{
      for (final row in lines[productionId] ?? const <Map<String, dynamic>>[])
        row['id']: row,
      for (final row in upserts) row['id']: row,
    }..removeWhere((id, _) => deletedIds.contains(id));
    final result = byId.values.toList()
      ..sort(
        (a, b) => (a['order_index'] as int).compareTo(b['order_index'] as int),
      );
    final addsUp =
        result.length == lineCount &&
        result.indexed.every((e) => e.$2['order_index'] == e.$1);
    if (baseRevision == revisions[productionId] && !addsUp) {
      throw const ScriptChangesRejectedException();
    }
    return _save(productionId, result, scenes, baseRevision, removeRecorded);
  }

  Future<String> _save(
    String productionId,
    List<Map<String, dynamic>> newLines,
    List<Map<String, dynamic>> newScenes,
    String? baseRevision,
    List<String> removeRecorded,
  ) async {
    final during = duringNextSave;
    duringNextSave = null;
    await during?.call();
    if (baseRevision != null && baseRevision != revisions[productionId]) {
      throw const ScriptConflictException();
    }
    final kept = {for (final row in newLines) row['id']};
    final blocked = [
      for (final row in lines[productionId] ?? const <Map<String, dynamic>>[])
        if (!kept.contains(row['id']) &&
            (recorded[productionId]?.contains(row['id']) ?? false) &&
            !(migrated && removeRecorded.contains(row['id'])))
          RecordedLine(
            lineId: row['id'] as String,
            character: row['character'] as String,
            text: row['line_text'] as String,
            recordedBy: const ['Ann'],
          ),
    ];
    if (blocked.isNotEmpty) {
      throw RecordedLinesException(
        migrated ? blocked.take(50).toList() : const [],
      );
    }
    recorded[productionId]?.removeAll(removeRecorded);
    final revision = _store(productionId, newLines, newScenes);
    if (loseNextReply) {
      loseNextReply = false;
      throw StateError('connection closed');
    }
    return revision;
  }
}
