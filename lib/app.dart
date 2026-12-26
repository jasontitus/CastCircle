import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:flutter/material.dart';
import 'main.dart'
    show firebaseAvailable, rootScaffoldMessengerKey, sharedPreferencesProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'core/theme/app_theme.dart';
import 'core/toast.dart';
import 'core/work_pages.dart';
import 'data/repositories/production_repository.dart'
    show guestAccountNamespace;
import 'data/services/debug_log_service.dart';
import 'data/services/deep_link_service.dart';
import 'data/services/pending_join_store.dart';
import 'data/services/supabase_service.dart';
import 'features/auth/auth_screen.dart';
import 'features/cast_manager/bulk_cast_setup_screen.dart';
import 'features/home/home_screen.dart';
import 'features/production_hub/production_hub_screen.dart';
import 'features/script_import/script_import_screen.dart';
import 'features/script_editor/script_editor_screen.dart';
import 'features/script_editor/character_manager_screen.dart';
import 'features/script_editor/scene_editor_screen.dart';
import 'features/cast_manager/cast_manager_screen.dart';
import 'features/cast_manager/voice_config_screen.dart';
import 'features/feedback/feedback_screen.dart';
import 'features/join/join_production_screen.dart';
import 'features/recording_studio/recording_character_screen.dart';
import 'features/recording_studio/recording_studio_screen.dart';
import 'features/recording_studio/recordings_browser_screen.dart';
import 'features/rehearsal/rehearsal_history_screen.dart';
import 'features/rehearsal/rehearsal_screen.dart';
import 'features/onboarding/model_setup_screen.dart';
import 'features/onboarding/welcome_screen.dart';
import 'features/settings/ai_models_screen.dart';
import 'features/settings/account_deletion_flow.dart';
import 'features/settings/delete_account_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/settings/kokoro_debug_screen.dart';
import 'features/settings/debug_log_screen.dart';
import 'providers/production_providers.dart';

/// Whether the user has passed the auth gate (signed in or skipped).
/// Initialized from the persisted Supabase session or saved skip preference.
final authGatePassedProvider = StateProvider<bool>((ref) {
  final supabase = SupabaseService.instance;
  // If Supabase is initialized and has a valid session, restore login.
  if (supabase.isInitialized && supabase.isSignedIn) return true;
  return false;
});

/// Whether Supabase is initialized and ready for authenticated cloud work.
///
/// This is reactive because initialization may complete after the app shell
/// and persisted auth gate have already been built.
final supabaseReadyProvider = StateProvider<bool>(
  (ref) => SupabaseService.instance.isInitialized,
);

/// Human-readable screen names for analytics.
const _screenNames = {
  '/': 'Home',
  '/auth': 'Sign In',
  '/production': 'Production Hub',
  '/import': 'Import Script',
  '/editor': 'Script Editor',
  '/characters': 'Characters',
  '/scenes': 'Scenes',
  '/cast': 'Cast Manager',
  '/cast-setup': 'Cast Setup',
  '/join': 'Join Production',
  '/voice-config': 'Voice Config',
  '/record': 'Record Lines',
  '/recording-studio': 'Recording Studio',
  '/recordings': 'Recordings',
  '/rehearsal': 'Rehearsal',
  '/history': 'History',
  '/settings': 'Settings',
  '/delete-account': 'Delete Account',
  '/ai-models': 'AI Models',
  '/setup-models': 'AI Setup',
  '/debug-log': 'Debug Log',
  '/feedback': 'Send Feedback',
  '/kokoro-debug': 'Kokoro Debug',
};

/// Routes reachable before the auth gate is passed.
@visibleForTesting
bool isOpenRoute(String path) => path == '/feedback';

GoRouter _buildRouter(Ref ref) => GoRouter(
  initialLocation: '/',
  observers: [AnalyticsRouteObserver(), rehearsalCoveredObserver],
  redirect: (context, state) {
    final authed = ref.read(authGatePassedProvider);
    final onAuth = state.uri.toString() == '/auth';
    // Someone who can't get past sign-in is exactly who needs to be able to
    // say so: feedback sits outside the gate. The developer log screen does
    // not — the feedback form shows the attached log itself.
    if (!authed && isOpenRoute(state.uri.path)) return null;
    if (!authed && !onAuth) return '/auth';
    if (authed && onAuth) return '/';
    return null;
  },
  routes: [
    GoRoute(
      name: '/auth',
      path: '/auth',
      builder: (context, state) => const AuthScreen(),
    ),
    GoRoute(
      name: '/',
      path: '/',
      builder: (context, state) => const HomeScreen(),
    ),
    GoRoute(
      name: '/welcome',
      path: '/welcome',
      builder: (context, state) => const WelcomeScreen(),
    ),
    GoRoute(
      name: '/settings',
      path: '/settings',
      builder: (context, state) => const SettingsScreen(),
    ),
    GoRoute(
      name: '/delete-account',
      path: '/delete-account',
      builder: (context, state) => const DeleteAccountScreen(),
    ),
    GoRoute(
      name: '/production',
      path: '/production',
      builder: (context, state) => const ProductionHubScreen(),
    ),
    GoRoute(
      name: '/import',
      path: '/import',
      builder: (context, state) => const ScriptImportScreen(),
    ),
    GoRoute(
      name: '/editor',
      path: '/editor',
      builder: (context, state) => const ScriptEditorScreen(),
    ),
    GoRoute(
      name: '/characters',
      path: '/characters',
      builder: (context, state) => const CharacterManagerScreen(),
    ),
    GoRoute(
      name: '/scenes',
      path: '/scenes',
      builder: (context, state) => const SceneEditorScreen(),
    ),
    GoRoute(
      name: '/cast',
      path: '/cast',
      builder: (context, state) => const CastManagerScreen(),
    ),
    GoRoute(
      name: '/cast-setup',
      path: '/cast-setup',
      builder: (context, state) => const BulkCastSetupScreen(),
    ),
    GoRoute(
      name: '/join',
      path: '/join',
      builder: (context, state) => const JoinProductionScreen(),
    ),
    GoRoute(
      name: '/voice-config',
      path: '/voice-config',
      builder: (context, state) => const VoiceConfigScreen(),
    ),
    GoRoute(
      name: '/record',
      path: '/record',
      builder: (context, state) => const RecordingCharacterScreen(),
    ),
    GoRoute(
      name: '/recording-studio',
      path: '/recording-studio',
      builder: (context, state) => const RecordingStudioScreen(),
    ),
    GoRoute(
      name: '/recordings',
      path: '/recordings',
      builder: (context, state) => const RecordingsBrowserScreen(),
    ),
    GoRoute(
      name: '/rehearsal',
      path: '/rehearsal',
      builder: (context, state) => const RehearsalScreen(),
    ),
    GoRoute(
      name: '/history',
      path: '/history',
      builder: (context, state) => const RehearsalHistoryScreen(),
    ),
    GoRoute(
      name: '/ai-models',
      path: '/ai-models',
      builder: (context, state) => const AiModelsScreen(),
    ),
    GoRoute(
      name: '/setup-models',
      path: '/setup-models',
      builder: (context, state) => const ModelSetupScreen(),
    ),
    GoRoute(
      name: '/kokoro-debug',
      path: '/kokoro-debug',
      builder: (context, state) => const KokoroDebugScreen(),
    ),
    GoRoute(
      name: '/debug-log',
      path: '/debug-log',
      builder: (context, state) => const DebugLogScreen(),
    ),
    GoRoute(
      name: '/feedback',
      path: '/feedback',
      builder: (context, state) => const FeedbackScreen(),
    ),
  ],
);

final _routerProvider = Provider<GoRouter>((ref) => _buildRouter(ref));

class CastCircleApp extends ConsumerStatefulWidget {
  const CastCircleApp({super.key});

  @override
  ConsumerState<CastCircleApp> createState() => _CastCircleAppState();
}

class _CastCircleAppState extends ConsumerState<CastCircleApp>
    with WidgetsBindingObserver {
  StreamSubscription<PendingJoin>? _deepLinkSub;
  StreamSubscription<AuthState>? _authSub;

  /// Whose session it was, known before that account's data has been read.
  String? _sessionUserId;
  String? _routedUserId;
  String? _restoringUserId;
  String? _restoredUserId;
  int _productionEpoch = 0;

  /// The production whose recordings are being synced, as its epoch.
  int? _syncingEpoch;
  bool _syncAgain = false;

  /// The app was away or offline since the last sync began.
  bool _missedEvents = false;
  DateTime? _syncedAt;
  static const _syncStaysFresh = Duration(seconds: 30);
  bool _wasAway = false;
  StreamSubscription<List<ConnectivityResult>>? _networkSub;

  /// The server ended the session and the app has not left the account yet.
  bool _sessionEnded = false;

  /// The restored session's account has not been applied yet, so the active
  /// namespace says nothing about who was signed in.
  bool _settlingDeletion = false;
  Timer? _leaveAccountTimer;
  late final GoRouterDelegate _pages;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _networkSub = ref
        .read(connectivityChangesProvider)
        .listen(_onNetworkChanged);
    _pages = ref.read(_routerProvider).routerDelegate
      ..addListener(_leaveEndedSessionSoon);
    ref.listenManual(pendingJoinProvider, (_, next) {
      final prefs = ref.read(sharedPreferencesProvider);
      unawaited(PendingJoinStore(prefs).save(next));
    });
    ref.listenManual(deletingAccountProvider, (_, _) {
      _leaveEndedSessionSoon();
    });
    _setupDeepLinks();
    unawaited(_watchSupabaseAuth());
  }

  Future<void> _watchSupabaseAuth() async {
    final supabase = SupabaseService.instance;
    final initialized = await supabase.initializationResult;
    if (!mounted) return;

    ref.read(supabaseReadyProvider.notifier).state = initialized;
    if (!initialized) {
      await _applyAccountIdentity(null);
      return;
    }

    // Subscribe before sampling currentUser so an auth event cannot slip
    // between the restored-session check and listener installation.
    _authSub = supabase.authStateChanges.listen(
      (state) {
        final userId = state.session?.user.id;
        final hadSession = _sessionUserId != null;
        _sessionUserId = userId;
        if (userId == null && hadSession && !ref.read(signingOutProvider)) {
          _onSessionEnded();
          return;
        }
        if (userId != null) _sessionEnded = false;
        if (!_sessionEnded) unawaited(_applyAccountIdentity(userId));
      },
      // A failed token refresh or a stale email link arrives here. It does not
      // end the session: when the session really is gone, a signed-out event
      // follows.
      onError: (Object error, StackTrace stack) =>
          DebugLogService.instance.logError(
            LogCategory.network,
            'Sign-in state stream reported an error',
            error,
            stack,
          ),
    );
    _sessionUserId ??= supabase.currentUser?.id;
    _settlingDeletion = true;
    try {
      await _settlePendingAccountDeletion();
    } finally {
      _settlingDeletion = false;
    }
    // While that asked the server, the session may have ended with work open;
    // _leaveEndedSession then decides when the account is left.
    if (!mounted || _sessionEnded) return;
    final userId = supabase.currentUser?.id;
    // Ended just now: the event that says so is on its way and does the rest.
    // Switching to the guest here would make it look like a chosen sign-out.
    if (userId == null && _sessionUserId != null) return;
    await _applyAccountIdentity(userId);
  }

  /// If an account deletion was started on this device and never seen to
  /// finish (the app was closed, the server stopped answering), find out now
  /// and finish clearing the device. See [resumeInterruptedAccountDeletion].
  Future<void> _settlePendingAccountDeletion() async {
    final InterruptedDeletion outcome;
    try {
      outcome = await resumeInterruptedAccountDeletion(
        ProviderScope.containerOf(context, listen: false),
      );
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Settling a pending account deletion failed',
        e,
        stack,
      );
      return;
    }
    if (outcome != InterruptedDeletion.finalized || !mounted) return;
    rootScaffoldMessengerKey.currentState?.showAutoToast(
      const SnackBar(
        content: Text('Your account was deleted.'),
        duration: Duration(seconds: 6),
      ),
    );
    ref.read(_routerProvider).go('/auth');
  }

  /// The refresh token was refused, for example after a password reset on
  /// another device. Everything stays as it is until no work is open.
  void _onSessionEnded() {
    DebugLogService.instance.log(
      LogCategory.network,
      'The server ended the session',
    );
    _sessionEnded = true;
    _routedUserId = null;
    _restoredUserId = null;
    ref.read(authStateProvider.notifier).state = false;
    _leaveEndedSession();
  }

  /// A page that closes may still be saving its last take.
  void _leaveEndedSessionSoon() {
    if (!_sessionEnded) return;
    _leaveAccountTimer?.cancel();
    _leaveAccountTimer = Timer(const Duration(seconds: 1), _leaveEndedSession);
  }

  void _leaveEndedSession() {
    if (!mounted || !_sessionEnded) return;
    if (_settlingDeletion) {
      // Asking about an earlier deletion will get no answer now, so the
      // sign-in screen must not promise that everything is still here.
      final pending = ref
          .read(sharedPreferencesProvider)
          .containsKey(accountDeletionMarkerKey);
      if (pending) ref.read(deletionUnconfirmedProvider.notifier).state = true;
    } else if (ref.read(activeAccountNamespaceProvider) ==
        guestAccountNamespace) {
      _sessionEnded = false; // signed out on purpose in the meantime
      return;
    }
    if (ref.read(deletingAccountProvider) || openWorkPage(_pages) != null) {
      return;
    }
    _sessionEnded = false;
    final invite = ref.read(pendingJoinProvider);
    ref.read(sessionEndedProvider.notifier).state = true;
    ref.read(authGatePassedProvider.notifier).state = false;
    ref.read(_routerProvider).go('/auth');
    // Clears the screens only. What is unsent stays stored for the account.
    unawaited(
      teardownAccountState(
        ProviderScope.containerOf(context, listen: false),
      ).catchError(
        (Object error, StackTrace stack) => DebugLogService.instance.logError(
          LogCategory.error,
          'Account teardown did not fully complete',
          error,
          stack,
        ),
      ),
    );
    ref.read(pendingJoinProvider.notifier).state = invite;
  }

  Future<void> _applyAccountIdentity(String? userId) async {
    try {
      await setAccountIdentity(ref, userId);
      if (!mounted) return;
      if (userId != null) {
        // Productions made before signing in belong to the account only once
        // the call above has finished, so read the list again.
        await ref.read(productionsProvider.notifier).addAll(const []);
      }
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Switching local account data failed',
        e,
        stack,
      );
      return;
    }

    if (!mounted || SupabaseService.instance.currentUser?.id != userId) return;
    ref.read(authStateProvider.notifier).state = userId != null;
    if (userId == null) {
      _routedUserId = null;
      _restoredUserId = null;
      return;
    }
    await _handleSignedIn(userId);
  }

  Future<void> _handleSignedIn(String userId) async {
    if (!mounted) return;

    // Auth streams emit again for token refreshes. Only the first transition
    // for this user may consume/navigation-route a pending invite.
    if (_routedUserId != userId) {
      _routedUserId = userId;
      _passAuthGate();
    }

    if (_restoredUserId == userId || _restoringUserId == userId) return;
    _restoringUserId = userId;
    try {
      // A real session supersedes guest mode. Leaving this preference set
      // makes a later failed initialization silently reopen the guest gate.
      await ref.read(sharedPreferencesProvider).remove('auth_skipped');
      if (!mounted || SupabaseService.instance.currentUser?.id != userId) {
        return;
      }
      await restoreCloudProductions(ref);
      if (mounted && SupabaseService.instance.currentUser?.id == userId) {
        _restoredUserId = userId;
      }
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Restoring cloud productions after sign-in failed',
        e,
        stack,
      );
    } finally {
      if (_restoringUserId == userId) _restoringUserId = null;
    }
  }

  void _passAuthGate() {
    if (!mounted) return;

    final wasPassed = ref.read(authGatePassedProvider);
    if (!wasPassed) {
      ref.read(authGatePassedProvider.notifier).state = true;
    }
    ref.read(sessionEndedProvider.notifier).state = false;
    ref.read(deletionUnconfirmedProvider.notifier).state = false;

    final router = ref.read(_routerProvider);
    if (ref.read(pendingJoinProvider) != null) {
      // Going there would close the work of a guest whose session arrives late.
      if (wasPassed && openWorkPage(_pages) != null) {
        _openJoin();
        return;
      }
      // Restored sessions and email-confirmation auth events do not pass
      // through AuthScreen's submit handler, but must honor the same pending
      // deep link instead of falling back to Home.
      router.go('/join');
    } else if (!wasPassed) {
      // GoRouter's redirect reads Riverpod state, so explicitly refresh it
      // when late Supabase initialization restores a persisted session.
      router.refresh();
    }
  }

  /// Realtime events that arrive while the app is suspended or offline are
  /// lost, so afterwards the whole list has to be compared again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _wasAway = true;
    } else if (state == AppLifecycleState.resumed && _wasAway) {
      _wasAway = false;
      _missedEvents = true;
      unawaited(_syncRecordings(quiet: true));
    }
  }

  void _onNetworkChanged(List<ConnectivityResult> results) {
    if (results.every((result) => result == ConnectivityResult.none)) {
      _missedEvents = true;
    } else {
      unawaited(_syncRecordings(quiet: true));
    }
  }

  /// Sync the recordings of the open production, unless that was done just
  /// now. While it is going on, a second wish means: again, if this one fails
  /// or may have read the list too early.
  Future<void> _syncRecordings({bool quiet = false}) async {
    final id = ref.read(currentProductionProvider)?.id;
    if (id == null) return;
    final epoch = _productionEpoch;
    if (_syncingEpoch == epoch) {
      _syncAgain = true;
      return;
    }
    final last = _syncedAt;
    if (last != null &&
        !_missedEvents &&
        DateTime.now().difference(last) < _syncStaysFresh) {
      return;
    }
    _syncingEpoch = epoch;
    _syncAgain = false;
    _missedEvents = false;
    final runToken = activateRecordingProduction(id);
    var complete = false;
    // Load this production's local recordings BEFORE the cloud sync runs, or
    // the sync mistakes not-yet-loaded recordings for missing ones (re-
    // downloading them and skipping their uploads).
    try {
      await ref.read(recordingsProvider.notifier).loadForProduction(id);
      // A rapid switch may finish an older database read after the newer
      // selection. Only the latest transition may install global callbacks
      // or launch reconciliation for its production.
      if (!mounted || epoch != _productionEpoch) return;
      complete = await launchRecordingSync(ref, id, runToken, quiet: quiet);
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Loading local recordings for $id failed',
        e,
      );
    }
    if (!mounted || epoch != _productionEpoch) return;
    _syncingEpoch = null;
    _syncedAt = complete ? DateTime.now() : null;
    if (_syncAgain && (_missedEvents || !complete)) {
      unawaited(_syncRecordings(quiet: true));
    }
  }

  Future<void> _setupDeepLinks() async {
    final deepLinks = DeepLinkService.instance;

    try {
      await deepLinks.init();
    } catch (e) {
      // Invite links silently doing nothing is undiagnosable without this.
      DebugLogService.instance.logError(
        LogCategory.error,
        'Deep link init failed',
        e,
      );
    }

    // Handle initial link (cold start)
    if (deepLinks.latestPendingJoin != null) {
      _handlePendingJoin(deepLinks.latestPendingJoin!);
    }

    // Handle links while running
    _deepLinkSub = deepLinks.onPendingJoin.listen(_handlePendingJoin);
  }

  void _handlePendingJoin(PendingJoin pending) {
    ref.read(pendingJoinProvider.notifier).state = pending;
    // If already authed, navigate to join. Otherwise the auth screen will see
    // the pending join and show a banner, then navigate after sign-in.
    if (ref.read(authGatePassedProvider)) _openJoin();
  }

  /// Show the join screen above what is open. One that is already open picks a
  /// new invite up itself.
  void _openJoin() {
    final pages = _pages.currentConfiguration;
    if (pages.isNotEmpty && pages.last.matchedLocation == '/join') return;
    ref.read(_routerProvider).push('/join');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _networkSub?.cancel();
    _pages.removeListener(_leaveEndedSessionSoon);
    _leaveAccountTimer?.cancel();
    _deepLinkSub?.cancel();
    _authSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Whenever the current production changes — whether opened from home,
    // joined via a code/link, or switched — (re)start recording sync from this
    // app-root ref (stable for the app's lifetime, so the global sync callbacks
    // never capture a disposed widget ref). Loads this production's local
    // recordings and clears the previous production's downloaded cache first.
    // Opening the open one again, from Home, asks through the provider below.
    ref.listen(currentProductionProvider, (prev, next) {
      final isOpen = next?.id == prev?.id;
      // Sharing a production changes its organizer. Only then is there a cloud
      // copy whose recordings to follow.
      if (isOpen && next?.organizerId == prev?.organizerId) return;

      _productionEpoch++;
      _syncingEpoch = null;
      _syncedAt = null;
      // Invalidate callbacks and work from the previous production
      // immediately; waiting for the new production's Drift load would leave
      // the old run active throughout a slow database read.
      activateRecordingProduction(next?.id);
      if (next == null) return;

      if (!isOpen) ref.read(understudyRecordingsProvider.notifier).clear();
      unawaited(_syncRecordings());
    });
    ref.listen(recordingSyncRequestsProvider, (_, _) {
      unawaited(_syncRecordings());
    });

    final router = ref.watch(_routerProvider);
    return MaterialApp.router(
      scaffoldMessengerKey: rootScaffoldMessengerKey,
      title: 'CastCircle',
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: ThemeMode.dark,
      routerConfig: router,
      debugShowCheckedModeBanner: false,
    );
  }
}

/// Logs screen views to Firebase Analytics with human-readable names.
///
/// `logScreenView` means "the user is now on this screen" — it sets the screen
/// that subsequent events and engagement time are attributed to. So a pop logs
/// the route being *returned to*, never the one being left: logging the popped
/// route would count every page twice (once on push, once on pop) and leave
/// attribution pointing at a screen the user already abandoned.
///
/// Only [PageRoute]s count. Dialogs and modal sheets push routes too, and
/// without this filter closing one would re-log its host screen on every
/// dismissal. Filtering on the route type rather than relying on dialog routes
/// having a null `settings.name` keeps that true even if a dialog is ever given
/// explicit `routeSettings`.
class AnalyticsRouteObserver extends NavigatorObserver {
  /// [logScreenView] is the sink for resolved screen names; it defaults to
  /// Firebase and is overridden in tests, which is the only way to assert the
  /// push/pop bookkeeping without a live Firebase instance.
  AnalyticsRouteObserver({void Function(String screenName)? logScreenView})
    : _logScreenView = logScreenView ?? _sendToFirebase;

  final void Function(String screenName) _logScreenView;

  static String? _pendingScreenName;

  static void _sendToFirebase(String screenName) {
    if (!firebaseAvailable) {
      // Keep the latest route: if auth restoration redirects before Firebase
      // is ready, analytics should replay the screen the user actually sees.
      _pendingScreenName = screenName;
      return;
    }
    // A route observed after Firebase became available supersedes anything
    // buffered during startup; flushing the old route later would regress the
    // analytics screen attribution.
    _pendingScreenName = null;
    _recordScreenView(screenName);
  }

  /// Replay the latest route observed during asynchronous Firebase startup.
  static void flushPendingScreenView() {
    if (!firebaseAvailable) return;
    final screenName = _pendingScreenName;
    if (screenName == null) return;
    _pendingScreenName = null;
    _recordScreenView(screenName);
  }

  static void _recordScreenView(String screenName) {
    unawaited(
      FirebaseAnalytics.instance
          .logScreenView(screenName: screenName)
          .catchError((Object error) {
            _pendingScreenName = screenName;
            DebugLogService.instance.logError(
              LogCategory.firebase,
              'Firebase screen-view logging failed',
              error,
            );
          }),
    );
  }

  @override
  void didPush(Route route, Route? previousRoute) {
    if (route is PageRoute) _logScreen(route);
  }

  @override
  void didPop(Route route, Route? previousRoute) {
    if (route is PageRoute && previousRoute is PageRoute) {
      _logScreen(previousRoute);
    }
  }

  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    if (newRoute is PageRoute) _logScreen(newRoute);
  }

  void _logScreen(Route route) {
    final path = route.settings.name;
    if (path == null) return;
    _logScreenView(_screenNames[path] ?? path);
  }
}
