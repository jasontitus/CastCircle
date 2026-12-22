import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../data/models/production_models.dart';
import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../providers/production_providers.dart';

/// What we know about the shared copy of a production's script.
enum CloudScriptState {
  checking,
  loaded,

  /// The server answered: nobody has added a script yet.
  none,

  /// We could not find out, so do not blame the director.
  failed,
}

/// Outcome of the latest [pullCloudScript], by production id. Null until one
/// has run.
final cloudScriptStateProvider =
    StateProvider.family<CloudScriptState?, String>((ref, id) => null);

/// The copy of [production]'s script kept on this device, or null.
Future<ParsedScript?> loadSavedScript(
  WidgetRef ref,
  Production production,
) async {
  final saved = await loadPersistedScript(ref, production.id);
  if (saved == null) return null;
  return ParsedScript(
    title: production.title,
    lines: saved.lines,
    characters: saved.characters,
    scenes: saved.scenes,
    rawText: saved.rawText,
  );
}

/// The shared script's lines, empty when nobody has added a script. Throws when
/// that could not be found out.
Future<List<ScriptLine>> readSharedScript(String productionId) async {
  final lines = await fetchCloudScriptLines(productionId);
  if (lines != null) return lines;
  // Null covers both "none" and "the request failed". Only a direct read,
  // which throws on failure, tells them apart.
  final supa = SupabaseService.instance;
  if (!supa.isSignedIn) throw StateError('Not signed in');
  return (await supa.fetchScriptLines(productionId)).isEmpty
      ? const []
      : throw StateError('The shared script could not be read');
}

/// Download [production]'s shared script, save it on this device and show it
/// if that production is still open. Never throws.
Future<CloudScriptState> pullCloudScript(
  WidgetRef ref,
  Production production,
) async {
  final status = ref.read(cloudScriptStateProvider(production.id).notifier);
  status.state = CloudScriptState.checking;
  try {
    final lines = await readSharedScript(production.id);
    if (lines.isEmpty) return status.state = CloudScriptState.none;
    final script = await buildParsedScriptWithCloudScenes(
      production.title,
      lines,
      production.id,
    );
    // Local only: this copy came from the cloud, so there is nothing to push.
    // Saved under the production it was fetched for, whichever is open now.
    await persistScriptLocally(ref, production.id, script);
    if (ref.read(currentProductionProvider)?.id == production.id) {
      ref.read(currentScriptProvider.notifier).state = script;
    }
    return status.state = CloudScriptState.loaded;
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.network,
      'Loading the shared script failed',
      error,
      stack,
    );
    return status.state = CloudScriptState.failed;
  }
}
