import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Delete the imported PDF of a production, and every export: those are copies
/// made for the share sheet, named after the title and not the production.
Future<void> deleteScriptFiles(String productionId) async {
  final docs = await getApplicationDocumentsDirectory();
  final pdf = File(p.join(docs.path, 'scripts', '$productionId.pdf'));
  if (await pdf.exists()) await pdf.delete();
  final exports = Directory(p.join(docs.path, 'exports'));
  if (await exports.exists()) await exports.delete(recursive: true);
}
