import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

/// Where the actor's own takes live, and how stored paths are resolved.
///
/// iOS can move the app container on update, so an absolute path saved by an
/// earlier launch may no longer exist although the file does.
class RecordingPaths {
  RecordingPaths._();

  static const directoryName = 'recordings';

  static Future<Directory> directory() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory(
      p.join(docs.path, directoryName),
    ).create(recursive: true);
  }

  /// [stored] if it still exists, else the same file name inside
  /// [currentDirectory]. The result may not exist; callers must check.
  static String resolve(String stored, String currentDirectory) {
    if (stored.isEmpty || File(stored).existsSync()) return stored;
    return p.join(currentDirectory, p.basename(stored));
  }

  /// [resolve] against wherever takes live now. Returns [stored] when that
  /// folder cannot be found.
  static Future<String> locate(String stored) async {
    if (stored.isEmpty || File(stored).existsSync()) return stored;
    try {
      final docs = await getApplicationDocumentsDirectory();
      return resolve(stored, p.join(docs.path, directoryName));
    } catch (_) {
      return stored;
    }
  }

  /// A fresh file name for a finished take. Every take gets its own file, so
  /// saving one can never damage the take it replaces or an upload in flight.
  static String takeFileName(String lineId) =>
      '$lineId-${const Uuid().v4()}.m4a';

  /// Prefix of files still being recorded. Leftovers are safe to delete at
  /// startup.
  static const partialPrefix = '.partial-';

  static String partialFileName(String lineId) =>
      '$partialPrefix$lineId-${const Uuid().v4()}.m4a';
}
