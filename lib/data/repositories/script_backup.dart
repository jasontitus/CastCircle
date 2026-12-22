import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/script_models.dart';
import '../services/debug_log_service.dart';

/// Second local copy of a script, used when the database has lost it.
class ScriptBackup {
  ScriptBackup._();

  static String _legacyKey(String productionId) =>
      'script_backup_$productionId';

  static Future<File> _file(String productionId) async {
    final docs = await getApplicationDocumentsDirectory();
    return File(p.join(docs.path, 'script_backups', '$productionId.json'));
  }

  static Future<void> write(String productionId, List<ScriptLine> lines) async {
    final file = await _file(productionId);
    final path = file.path;
    // Encoding a full play is a multi-MB synchronous pass. The rename means an
    // interrupted write cannot destroy the previous copy.
    await Isolate.run(() {
      final json = jsonEncode([for (final line in lines) line.toJson()]);
      File(path).parent.createSync(recursive: true);
      File('$path.tmp')
        ..writeAsStringSync(json, flush: true)
        ..renameSync(path);
    });
    // Builds up to 168 kept the copy in the preferences, which are loaded
    // whole at every start.
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_legacyKey(productionId))) {
      await prefs.remove(_legacyKey(productionId));
    }
  }

  static Future<List<ScriptLine>> read(String productionId) async {
    String? json;
    try {
      final file = await _file(productionId);
      if (await file.exists()) json = await file.readAsString();
    } catch (error) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Reading the script backup file failed',
        error,
      );
    }
    json ??= (await SharedPreferences.getInstance()).getString(
      _legacyKey(productionId),
    );
    if (json == null || json.isEmpty) return const [];
    return [
      for (final line in jsonDecode(json) as List)
        ScriptLine.fromJson(line as Map<String, dynamic>),
    ];
  }

  static Future<void> delete(String productionId) async {
    await (await SharedPreferences.getInstance()).remove(
      _legacyKey(productionId),
    );
    final file = await _file(productionId);
    if (await file.exists()) await file.delete();
  }
}
