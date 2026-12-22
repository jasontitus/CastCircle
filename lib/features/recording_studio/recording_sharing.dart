import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../data/models/production_models.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/sync_queue.dart';
import '../../providers/production_providers.dart';
import '../../providers/script_saver.dart';

/// The app's upload queue, as a provider so tests can stand in for it.
final recordingUploadQueueProvider = Provider<SyncQueue>(
  (ref) => ref.watch(syncQueueProvider),
);

/// Whether uploads can run at all, i.e. somebody is signed in.
final recordingUploadsReadyProvider = Provider<bool Function()>((ref) {
  final supa = SupabaseService.instance;
  return () => supa.isInitialized && supa.isSignedIn;
});

/// Whether takes in [production] are meant to reach a cast. Productions made
/// while signed out, and the built-in demo, live on this device only.
bool isSharedProduction(Production? production) =>
    production != null &&
    production.organizerId.isNotEmpty &&
    production.organizerId != 'local' &&
    shouldSyncRecordingsForProduction(production.id);

/// Line the studio should open on, set by "Re-record" in the recordings list.
/// The studio takes it once and clears it.
final recordingStudioLineProvider = StateProvider<String?>((ref) => null);
