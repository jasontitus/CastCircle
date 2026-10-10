import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/app_version.dart';
import '../../core/responsive.dart';
import '../../core/share_origin.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/local_account_purge.dart';
import '../../data/services/recording_sync_service.dart';
import '../../data/models/production_models.dart';
import '../../data/models/script_models.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/demo_production_service.dart';
import '../../features/onboarding/model_setup_screen.dart';
import '../../features/onboarding/welcome_screen.dart';
import '../../main.dart' show rootScaffoldMessengerKey;
import '../../providers/production_providers.dart';
import '../../core/toast.dart';

/// FutureProvider that loads the saved character name for a production.
final savedCharacterProvider = FutureProvider.family<String?, String>((
  ref,
  productionId,
) async {
  final prefs = await SharedPreferences.getInstance();
  return prefs.getString('rehearsal_character_$productionId');
});

bool shouldReuseLoadedScript({
  required String? currentProductionId,
  required String targetProductionId,
  required ParsedScript? currentScript,
}) {
  return currentProductionId == targetProductionId &&
      currentScript != null &&
      currentScript.lines.isNotEmpty;
}

bool productionInvitesAvailable(String? cloudCreationStatus) =>
    cloudCreationStatus == null;

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key, this.createProduction});

  /// Test hook: called instead of local persistence so dialog-navigation
  /// tests can force a specific persistence outcome.
  @visibleForTesting
  final Future<void> Function(Production production)? createProduction;

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  bool _submittingProduction = false;
  bool _loadingDemo = false;

  @override
  void initState() {
    super.initState();
    // Background: pull productions this user belongs to that aren't on this
    // device (reinstall / new device used to show an empty home forever).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(restoreCloudProductions(ref));
      // New-user flow, in order: the walkthrough (what this app is), THEN
      // the skippable "download all the AI models" step. Sequenced, not fired
      // together — side by side, the model sheet lands on top of page one.
      if (mounted) {
        unawaited(() async {
          await WelcomeScreen.maybeOffer(context);
          if (mounted) await ModelSetupScreen.maybeOffer(context);
        }());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final productions = ref.watch(productionsProvider);
    final cloudCreationStatuses = {
      for (final entry in ref.watch(productionCloudCreationProvider).entries)
        entry.key: entry.value.status,
    };

    return Scaffold(
      appBar: AppBar(
        title: const Text('CastCircle'),
        actions: [
          // First in the row, and the only one that isn't navigation chrome:
          // during the beta, telling us what broke is a primary action.
          IconButton(
            icon: const Icon(Icons.feedback_outlined),
            tooltip: 'Send feedback',
            onPressed: () => context.push('/feedback'),
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Settings',
            onPressed: () => context.push('/settings'),
          ),
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'About',
            onPressed: () => _showAbout(context),
          ),
        ],
      ),
      body: productions.isEmpty
          ? _buildEmptyState(context)
          : _buildProductionList(
              context,
              ref,
              productions,
              cloudCreationStatuses,
            ),
      floatingActionButton: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          FloatingActionButton.extended(
            heroTag: 'join',
            onPressed: () => context.push('/join'),
            icon: const Icon(Icons.vpn_key),
            label: const Text('Join Production'),
            backgroundColor: Theme.of(context).colorScheme.secondaryContainer,
            foregroundColor: Theme.of(context).colorScheme.onSecondaryContainer,
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'create',
            onPressed: () => _createProduction(context, ref),
            icon: const Icon(Icons.add),
            label: const Text('New Production'),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.theater_comedy,
              size: 80,
              color: Theme.of(
                context,
              ).colorScheme.primary.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 24),
            Text(
              'No productions yet',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              'Create a production and import a script\nto start learning your lines.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
            const SizedBox(height: 28),
            // Somewhere to go for anyone who doesn't have a script in hand.
            // Wrap, not Row: at 400pt with large text these two buttons
            // overflow side by side.
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _loadingDemo ? null : _openDemo,
                  icon: _loadingDemo
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_circle_outline),
                  label: Text(_loadingDemo ? 'Opening…' : 'Try the demo'),
                ),
                TextButton.icon(
                  onPressed: () => context.push('/welcome'),
                  icon: const Icon(Icons.help_outline),
                  label: const Text('How it works'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Open (or create) the bundled demo production and jump into it.
  ///
  /// Uses the State's own context deliberately: taking a BuildContext
  /// parameter here shadows it, and then the `mounted` guard below is
  /// checking a different object than the context it protects.
  Future<void> _openDemo() async {
    setState(() => _loadingDemo = true);
    try {
      await DemoProductionService.instance.load(ref);
      AnalyticsService.instance.logDemoOpened();
      if (!mounted) return;
      context.push('/production');
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Loading the demo failed',
        e,
        stack,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text("Couldn't open the demo: $e"),
          duration: const Duration(seconds: 6),
        ),
      );
    } finally {
      if (mounted) setState(() => _loadingDemo = false);
    }
  }

  Widget _buildProductionList(
    BuildContext context,
    WidgetRef ref,
    List<Production> productions,
    Map<String, String> cloudCreationStatuses,
  ) {
    // On tablets, use a 2-column grid
    if (Responsive.isWide(context)) {
      return GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: Responsive.isExpanded(context) ? 3 : 2,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 1.6,
        ),
        itemCount: productions.length,
        itemBuilder: (context, index) {
          final production = productions[index];
          final savedChar = ref.watch(savedCharacterProvider(production.id));
          return _ProductionCard(
            production: production,
            savedCharacterName: savedChar.value,
            cloudCreationStatus: cloudCreationStatuses[production.id],
            onRetryCloudCreate: () => _retryCloudCreation(production.id),
            onRehearse: () => _openProduction(context, ref, production),
            onSetUp: () => _openProductionForSetup(context, ref, production),
            onMenuAction: (action) =>
                _handleMenuAction(context, ref, production, action),
            onDelete: () async {
              final confirmed = await _confirmDeleteProduction(
                context,
                production,
              );
              if (confirmed == true) {
                if (!context.mounted) return;
                await _deleteProduction(context, ref, production);
              }
            },
          );
        },
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: productions.length,
      itemBuilder: (context, index) {
        final production = productions[index];
        final savedChar = ref.watch(savedCharacterProvider(production.id));

        return _ProductionCard(
          production: production,
          savedCharacterName: savedChar.value,
          cloudCreationStatus: cloudCreationStatuses[production.id],
          onRetryCloudCreate: () => _retryCloudCreation(production.id),
          onRehearse: () => _openProduction(context, ref, production),
          onSetUp: () => _openProductionForSetup(context, ref, production),
          onMenuAction: (action) =>
              _handleMenuAction(context, ref, production, action),
          onDelete: () async {
            final confirmed = await _confirmDeleteProduction(
              context,
              production,
            );
            if (confirmed == true) {
              if (!context.mounted) return;
              await _deleteProduction(context, ref, production);
            }
          },
        );
      },
    );
  }

  Future<void> _openProduction(
    BuildContext context,
    WidgetRef ref,
    Production production,
  ) async {
    final previousProduction = ref.read(currentProductionProvider);
    if (previousProduction?.id != production.id) {
      ref.read(currentScriptProvider.notifier).state = null;
      ref.read(understudyRecordingsProvider.notifier).clear();
    }

    ref.read(currentProductionProvider.notifier).state = production;
    ref.read(rehearsalCharacterProvider.notifier).state = null;
    ref.read(selectedSceneProvider.notifier).state = null;
    ref.read(recordingsProvider.notifier).loadForProduction(production.id);
    ref.read(castMembersProvider.notifier).loadForProduction(production.id);

    // Recording sync (upload local + download others' + realtime) is started by
    // the production hub's init, so it covers opening AND joining a production.

    final savedScript = await loadPersistedScript(ref, production.id);

    if (savedScript != null) {
      final script = ParsedScript(
        title: production.title,
        lines: savedScript.lines,
        characters: savedScript.characters,
        scenes: savedScript.scenes,
        rawText: savedScript.rawText,
      );

      ref.read(currentScriptProvider.notifier).state = script;
      if (!context.mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      context.push('/production');
      // We used the cached local script for an instant open, but the organizer
      // may have edited the script since this castmate joined. Pull the latest
      // shared version in the background and adopt it if it changed (stable line
      // IDs keep recordings matched). Never blocks the open.
      unawaited(_refreshScriptFromCloud(ref, production, messenger));
      return;
    }

    // No local script. Navigate to import immediately so the tap is instant,
    // then check the cloud in the background — a slow Supabase round-trip must
    // not block opening the production. If a cloud script exists (e.g. imported
    // on another device), load it and let the user reopen to rehearse.
    final messenger = ScaffoldMessenger.of(context);
    if (context.mounted) context.push('/import');
    unawaited(_reconcileCloudScript(ref, production, messenger));
  }

  /// Background: pull a script from the cloud (if any) and persist it locally.
  /// Runs after navigation so it never blocks opening a production.
  Future<void> _reconcileCloudScript(
    WidgetRef ref,
    Production production,
    ScaffoldMessengerState messenger,
  ) async {
    try {
      final cloudLines = await fetchCloudScriptLines(production.id);
      if (cloudLines == null || cloudLines.isEmpty) return;
      final script = await buildParsedScriptWithCloudScenes(
        production.title,
        cloudLines,
        production.id,
      );

      // Persist under the production we FETCHED for, never "whatever is
      // current now": the user can open another production while this is in
      // flight, and saveScriptLines replaces that production's lines wholesale
      // — this used to overwrite B's script with A's (and push it to B's cloud
      // on the next save).
      await persistScriptLocally(ref, production.id, script);

      // Only swap the on-screen script if we're still on this production.
      if (ref.read(currentProductionProvider)?.id != production.id) return;
      ref.read(currentScriptProvider.notifier).state = script;
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'Loaded ${cloudLines.length} lines from cloud — reopen to rehearse',
          ),
          duration: const Duration(seconds: 4),
        ),
      );
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Cloud script fetch failed',
        e,
      );
    }
  }

  /// Background: pull the latest shared script from the cloud and adopt it
  /// locally if it differs from the cached copy — so a castmate who already
  /// joined picks up the organizer's later edits (typo fixes, OCR cleanup,
  /// added/removed lines). pushScriptToCloud preserves line IDs, so adopting the
  /// cloud copy keeps existing recordings matched. Saves locally only (does NOT
  /// push back — the cloud is the source). Skipped for the organizer, whose own
  /// local copy is authoritative.
  Future<void> _refreshScriptFromCloud(
    WidgetRef ref,
    Production production,
    ScaffoldMessengerState messenger,
  ) async {
    try {
      final myUserId = SupabaseService.instance.currentUser?.id;
      if (myUserId != null && production.organizerId == myUserId) return;

      final cloudLines = await fetchCloudScriptLines(production.id);
      if (cloudLines == null || cloudLines.isEmpty) return;

      final local = ref.read(currentScriptProvider);
      if (local != null && _sameLines(local.lines, cloudLines))
        return; // already current

      // The cloud push is a non-atomic delete+insert; a push that died halfway
      // leaves a truncated cloud script. Adopting it here would propagate that
      // truncation to this castmate (and everyone else). Refuse suspiciously
      // large shrinkage — the organizer's next successful push heals the cloud.
      if (local != null &&
          local.lines.length >= 20 &&
          cloudLines.length < local.lines.length ~/ 2) {
        DebugLogService.instance.logError(
          LogCategory.network,
          'Cloud script for ${production.id} has ${cloudLines.length} lines '
          'but local has ${local.lines.length} — looks like a truncated push; '
          'keeping the local copy',
        );
        return;
      }

      final updated = await buildParsedScriptWithCloudScenes(
        production.title,
        cloudLines,
        production.id,
      );
      await persistScriptLocally(ref, production.id, updated);

      // Only swap the in-memory script if we're still on this production.
      if (ref.read(currentProductionProvider)?.id == production.id) {
        ref.read(currentScriptProvider.notifier).state = updated;
      }
      DebugLogService.instance.log(
        LogCategory.general,
        'Script re-synced from cloud: ${cloudLines.length} lines '
        '(was ${local?.lines.length ?? 0})',
      );
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'Script updated from the cast (${cloudLines.length} lines)',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Script cloud refresh failed',
        e,
      );
    }
  }

  /// Cheap structural equality: same count, and same id/text/character per line.
  bool _sameLines(List<ScriptLine> a, List<ScriptLine> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id ||
          a[i].text != b[i].text ||
          a[i].character != b[i].character) {
        return false;
      }
    }
    return true;
  }

  Future<void> _openProductionForSetup(
    BuildContext context,
    WidgetRef ref,
    Production production,
  ) async {
    final previousProduction = ref.read(currentProductionProvider);
    if (previousProduction?.id != production.id) {
      ref.read(currentScriptProvider.notifier).state = null;
      ref.read(understudyRecordingsProvider.notifier).clear();
    }

    ref.read(currentProductionProvider.notifier).state = production;
    ref.read(rehearsalCharacterProvider.notifier).state = null;
    ref.read(selectedSceneProvider.notifier).state = null;
    ref.read(recordingsProvider.notifier).loadForProduction(production.id);
    ref.read(castMembersProvider.notifier).loadForProduction(production.id);

    if (context.mounted) context.push('/import');
  }

  void _handleMenuAction(
    BuildContext context,
    WidgetRef ref,
    Production production,
    String action,
  ) {
    if (action == 'cast' &&
        ref.read(productionCloudCreationProvider).containsKey(production.id)) {
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text(
            'Invites stay unavailable until this production is created online.',
          ),
        ),
      );
      return;
    }
    final previousProduction = ref.read(currentProductionProvider);
    if (previousProduction?.id != production.id) {
      ref.read(currentScriptProvider.notifier).state = null;
      ref.read(understudyRecordingsProvider.notifier).clear();
    }

    // Set as current production first
    ref.read(currentProductionProvider.notifier).state = production;
    ref.read(recordingsProvider.notifier).loadForProduction(production.id);
    ref.read(castMembersProvider.notifier).loadForProduction(production.id);

    // Load script in background for routes that need it
    _ensureScriptLoaded(ref, production);

    switch (action) {
      case 'editor':
        context.push('/editor');
      case 'characters':
        context.push('/characters');
      case 'cast':
        context.push('/cast');
      case 'voice-config':
        context.push('/voice-config');
      case 'record':
        context.push('/record');
      case 'history':
        context.push('/history');
      case 'ai-models':
        context.push('/ai-models');
      case 'settings':
        context.push('/settings');
      case 'web-editor':
        final email = SupabaseService.instance.currentUser?.email ?? '';
        final prodTitle = production.title;
        final url =
            'https://castcircle-app.web.app?production=${production.id}';
        final text =
            'Edit "$prodTitle" on the web:\n'
            '$url'
            '${email.isNotEmpty ? '\n\nSign in with: $email' : ''}';
        Share.share(
          text,
          subject: 'CastCircle: Edit $prodTitle',
          sharePositionOrigin: shareOriginOf(context),
        );
    }
  }

  Future<void> _retryCloudCreation(String productionId) async {
    final synced = await ref
        .read(productionCloudCreationProvider.notifier)
        .retry(productionId);
    if (!mounted) return;
    if (!synced) {
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text(
            'Still unable to create this production online. Check your '
            'connection and retry.',
          ),
          duration: Duration(seconds: 6),
        ),
      );
    }
  }

  Future<void> _ensureScriptLoaded(WidgetRef ref, Production production) async {
    final currentProduction = ref.read(currentProductionProvider);
    final current = ref.read(currentScriptProvider);
    if (shouldReuseLoadedScript(
      currentProductionId: currentProduction?.id,
      targetProductionId: production.id,
      currentScript: current,
    )) {
      return;
    }

    final saved = await loadPersistedScript(ref, production.id);
    if (saved != null) {
      ref.read(currentScriptProvider.notifier).state = ParsedScript(
        title: production.title,
        lines: saved.lines,
        characters: saved.characters,
        scenes: saved.scenes,
        rawText: saved.rawText,
      );
    }
  }

  Future<void> _deleteProduction(
    BuildContext context,
    WidgetRef ref,
    Production production,
  ) async {
    // Cloud step FIRST — a local-only delete boomerangs back on the next
    // cloud restore (the membership/production still exists in Supabase).
    final supa = SupabaseService.instance;
    final mine = isOwnProduction(production);
    final cloudBacked =
        production.organizerId.isNotEmpty && production.organizerId != 'local';
    if (cloudBacked && !(supa.isInitialized && supa.isSignedIn)) {
      // Deleting locally while the cloud row survives guarantees the
      // production reappears on the next restore — refuse instead of
      // pretending it worked.
      DebugLogService.instance.log(
        LogCategory.network,
        'Production delete/leave refused — cloud unavailable '
        '(initialized=${supa.isInitialized} signedIn=${supa.isSignedIn})',
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: Text(
              mine
                  ? "Can't delete \"${production.title}\" while offline — it "
                        'would come back on the next sync. Try again when connected.'
                  : "Can't leave \"${production.title}\" while offline — try "
                        'again when connected.',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }
      return;
    }
    if (supa.isInitialized && supa.isSignedIn) {
      final productionsNotifier = ref.read(productionsProvider.notifier);
      await productionsNotifier.prepareForDeletion(production.id);
      try {
        if (mine) {
          await supa.deleteProductionEverywhere(production.id);
        } else {
          await supa.leaveProduction(production.id);
        }
      } catch (error, stack) {
        await productionsNotifier.cancelPreparedDeletion(production.id);
        DebugLogService.instance.logError(
          LogCategory.network,
          'Production delete/leave failed',
          error,
          stack,
        );
        if (context.mounted) {
          ScaffoldMessenger.of(context).showAutoToast(
            SnackBar(
              content: Text(
                mine
                    ? 'Couldn\'t delete "${production.title}" from the cloud — '
                          'check your connection and try again. (Nothing was '
                          'removed, or it would reappear on the next sync.)'
                    : 'Couldn\'t leave "${production.title}" — check your '
                          'connection and try again.',
              ),
              duration: const Duration(seconds: 6),
            ),
          );
        }
        return; // keep local state consistent with the cloud
      }
      await productionsNotifier.cloudDeletionCommitted(production.id);
    }

    // Stop realtime for this production BEFORE clearing its cache, or an
    // in-flight download re-creates the directory and manifest rows.
    if (ref.read(currentProductionProvider)?.id == production.id) {
      RecordingSyncService.instance.unsubscribe();
    }
    await ref.read(productionsProvider.notifier).remove(production.id);
    try {
      await RecordingSyncService.instance.clearCache(production.id);
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Deleted production recording cache cleanup failed',
        error,
        stack,
      );
    }
    try {
      // Everything the production keeps outside the database: its settings
      // (script_backup_<id> is a full copy of the script), the imported
      // PDF, and the cloned-voice cache. Shared with account deletion.
      Directory? documents;
      try {
        documents = await getApplicationDocumentsDirectory();
      } catch (_) {
        documents = null;
      }
      await removeProductionLocalExtras(
        production.id,
        preferences: await SharedPreferences.getInstance(),
        documents: documents,
      );
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Deleted production preferences cleanup failed',
        error,
        stack,
      );
    }

    final currentProduction = ref.read(currentProductionProvider);
    if (currentProduction?.id == production.id) {
      ref.read(currentProductionProvider.notifier).state = null;
      ref.read(currentScriptProvider.notifier).state = null;
      ref.read(recordingsProvider.notifier).clear();
      ref.read(understudyRecordingsProvider.notifier).clear();
      ref.read(castMembersProvider.notifier).clear();
      ref.read(rehearsalCharacterProvider.notifier).state = null;
      ref.read(selectedSceneProvider.notifier).state = null;
    }

    if (context.mounted) {
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(
            mine
                ? 'Deleted "${production.title}" for the whole cast'
                : 'Left "${production.title}"',
          ),
        ),
      );
    }
  }

  void _createProduction(BuildContext context, WidgetRef ref) {
    final controller = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New Production'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Production title',
            hintText: 'e.g., Pride and Prejudice',
          ),
          onSubmitted: (_) => _submitProduction(context, ref, controller),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => _submitProduction(context, ref, controller),
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }

  Future<void> _submitProduction(
    BuildContext context,
    WidgetRef ref,
    TextEditingController controller,
  ) async {
    final dlog = DebugLogService.instance;
    final title = controller.text.trim();
    if (title.isEmpty) return;
    if (_submittingProduction) {
      dlog.log(
        LogCategory.general,
        '_submitProduction: blocked by submit guard',
      );
      return;
    }
    _submittingProduction = true;
    dlog.log(LogCategory.general, '_submitProduction: starting');

    // Capture the router NOW, while the dialog's context is still valid. We
    // pop the dialog below (invalidating its context), so navigating later with
    // that context would crash in GoRouter.of. The router itself is stable.
    final router = GoRouter.of(context);

    // Close dialog immediately to prevent any double-trigger.
    controller.clear();
    if (context.mounted) Navigator.pop(context);

    final supa = SupabaseService.instance;
    final productionId = const Uuid().v4();
    final organizerId = supa.isSignedIn ? supa.currentUser!.id : 'local';
    final joinCode = SupabaseService.generateJoinCode();

    final production = Production(
      id: productionId,
      title: title,
      organizerId: organizerId,
      createdAt: DateTime.now(),
      status: ProductionStatus.draft,
      joinCode: joinCode,
    );

    // Persist the local row and, when signed in, its cloud-create outbox
    // atomically before navigating. The outbox owns retries across restarts
    // and preserves this exact id/join code until Supabase confirms both.
    dlog.log(
      LogCategory.general,
      '_submitProduction: persisting production id=$productionId',
    );
    try {
      final createProduction = widget.createProduction;
      if (createProduction != null) {
        await createProduction(production);
      } else {
        final notifier = ref.read(productionsProvider.notifier);
        if (supa.isSignedIn) {
          await notifier.addPendingCloudCreation(production);
        } else {
          await notifier.add(production);
        }
      }
      ref.read(currentProductionProvider.notifier).state = production;
      AnalyticsService.instance.logProductionCreated();
    } catch (error, stack) {
      dlog.logError(
        LogCategory.error,
        '_submitProduction: local persistence failed',
        error,
        stack,
      );
      rootScaffoldMessengerKey.currentState?.showAutoToast(
        const SnackBar(
          content: Text(
            'The production could not be saved. Your previous productions '
            'were not changed.',
          ),
          duration: Duration(seconds: 6),
        ),
      );
      return;
    } finally {
      _submittingProduction = false;
    }

    dlog.log(
      LogCategory.general,
      '_submitProduction: saved, navigating to import',
    );
    router.push('/import');
  }

  Future<bool?> _confirmDeleteProduction(
    BuildContext context,
    Production production,
  ) {
    final mine = isOwnProduction(production);
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(mine ? 'Delete Production' : 'Leave Production'),
        content: Text(
          mine
              ? 'Delete "${production.title}" for the ENTIRE cast? This '
                    'removes the cloud copy — the script, shared recordings, '
                    'and every member\'s access. This cannot be undone.'
              : '"${production.title}" was created by someone else — you '
                    'joined it. Leaving removes it from your devices only; '
                    'the organizer\'s production is not affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(mine ? 'Delete everywhere' : 'Leave'),
          ),
        ],
      ),
    );
  }

  Future<void> _showAbout(BuildContext context) async {
    // The real build, not a literal: this is the number a tester reads out
    // when reporting a problem, and a hardcoded '0.1.0' stayed put while the
    // real build moved on.
    final version = await AppVersion.load();
    if (!context.mounted) return;
    showAboutDialog(
      context: context,
      applicationName: 'CastCircle',
      applicationVersion: 'Beta ${version.display}',
      children: [
        const Text(
          'Help actors learn their lines by rehearsing with '
          'real cast recordings or text-to-speech.',
        ),
        const SizedBox(height: 16),
        // The walkthrough is shown once on first launch; this is how anyone
        // gets back to it — including the person who skipped it.
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () {
              Navigator.of(context).pop();
              context.push('/welcome');
            },
            icon: const Icon(Icons.help_outline),
            label: const Text('How it works'),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () {
              Navigator.of(context).pop();
              context.push('/feedback');
            },
            icon: const Icon(Icons.feedback_outlined),
            label: const Text('Send feedback'),
          ),
        ),
      ],
    );
  }
}

/// Rich production card with Rehearse button and overflow menu.
/// True when the signed-in user created [production] (or it was created
/// offline on this device). Joined productions belong to someone else.
bool isOwnProduction(Production production) {
  final uid = SupabaseService.instance.currentUser?.id;
  if (production.organizerId.isEmpty || production.organizerId == 'local') {
    return true; // created on this device before/without sign-in
  }
  return uid != null && production.organizerId == uid;
}

class _ProductionCard extends StatelessWidget {
  final Production production;
  final String? savedCharacterName;
  final String? cloudCreationStatus;
  final VoidCallback onRetryCloudCreate;
  final VoidCallback onRehearse;
  final VoidCallback onSetUp;
  final void Function(String action) onMenuAction;
  final VoidCallback onDelete;

  const _ProductionCard({
    required this.production,
    this.savedCharacterName,
    this.cloudCreationStatus,
    required this.onRetryCloudCreate,
    required this.onRehearse,
    required this.onSetUp,
    required this.onMenuAction,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final invitesAvailable = productionInvitesAvailable(cloudCreationStatus);
    final hasCharacter =
        savedCharacterName != null && savedCharacterName!.isNotEmpty;
    final mine = isOwnProduction(production);

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onRehearse,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(
                Icons.theater_comedy,
                color: theme.colorScheme.primary,
                size: 32,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      production.title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (hasCharacter) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Playing: $savedCharacterName',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 4),
                    // Ownership at a glance — so you know whose production
                    // you're about to delete BEFORE you delete it. The demo
                    // is neither yours nor shared, so it says so instead.
                    Row(
                      children: [
                        Icon(
                          DemoProductionService.isDemo(production)
                              ? Icons.play_circle_outline
                              : mine
                              ? Icons.verified_user
                              : Icons.group,
                          size: 12,
                          color: mine
                              ? theme.colorScheme.primary.withValues(alpha: 0.7)
                              : theme.colorScheme.tertiary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          DemoProductionService.isDemo(production)
                              ? 'Demo — sample script, stays on this device'
                              : mine
                              ? 'Created by you'
                              : 'Joined — someone else\'s',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: mine
                                ? theme.colorScheme.onSurface.withValues(
                                    alpha: 0.5,
                                  )
                                : theme.colorScheme.tertiary,
                          ),
                        ),
                      ],
                    ),
                    if (cloudCreationStatus != null) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          if (cloudCreationStatus == 'pending')
                            const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          else
                            Icon(
                              Icons.cloud_off,
                              size: 14,
                              color: theme.colorScheme.error,
                            ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              cloudCreationStatus == 'pending'
                                  ? 'Creating online… Invites unavailable'
                                  : 'Online creation failed — invites unavailable',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: cloudCreationStatus == 'pending'
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.error,
                              ),
                            ),
                          ),
                          if (cloudCreationStatus == 'failed')
                            TextButton(
                              onPressed: onRetryCloudCreate,
                              child: const Text('Retry'),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              PopupMenuButton<String>(
                icon: Icon(
                  Icons.more_vert,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                ),
                onSelected: (action) {
                  if (action == 'delete') {
                    onDelete();
                  } else {
                    onMenuAction(action);
                  }
                },
                itemBuilder: (context) => [
                  const PopupMenuItem(
                    value: 'editor',
                    child: ListTile(
                      leading: Icon(Icons.edit_note),
                      title: Text('Edit Script'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'characters',
                    child: ListTile(
                      leading: Icon(Icons.person_search),
                      title: Text('Characters'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'cast',
                    enabled: invitesAvailable,
                    child: ListTile(
                      leading: const Icon(Icons.people_outline),
                      title: Text(
                        invitesAvailable
                            ? 'Cast'
                            : 'Cast — invites unavailable',
                      ),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'voice-config',
                    child: ListTile(
                      leading: Icon(Icons.record_voice_over),
                      title: Text('Voice Config'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'record',
                    child: ListTile(
                      leading: Icon(Icons.mic),
                      title: Text('Record Lines'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'history',
                    child: ListTile(
                      leading: Icon(Icons.history),
                      title: Text('History'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'ai-models',
                    child: ListTile(
                      leading: Icon(Icons.smart_toy),
                      title: Text('AI Models'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'settings',
                    child: ListTile(
                      leading: Icon(Icons.settings),
                      title: Text('Settings'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'web-editor',
                    child: ListTile(
                      leading: Icon(Icons.language),
                      title: Text('Edit on Web'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuDivider(),
                  PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      leading: Icon(
                        mine ? Icons.delete_forever : Icons.logout,
                        color: theme.colorScheme.error,
                      ),
                      title: Text(
                        mine ? 'Delete' : 'Leave',
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
