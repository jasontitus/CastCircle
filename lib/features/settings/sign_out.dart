import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../main.dart';
import '../../providers/production_providers.dart';
import '../auth/auth_screen.dart';
import 'account_deletion_flow.dart' show accountDeletionMarkerKey;

/// What went wrong while signing out. This device is signed out either way.
enum SignOutProblem { serverUnreachable, localCleanup }

/// End the session and clear this account's state from the app. The caller
/// goes to `/auth` afterwards.
Future<SignOutProblem?> signOutOfAccount(WidgetRef ref) async {
  final signingOut = ref.read(signingOutProvider.notifier);
  signingOut.state = true;
  try {
    return await _signOut(ref);
  } finally {
    signingOut.state = false;
  }
}

Future<SignOutProblem?> _signOut(WidgetRef ref) async {
  // Capture provider state before the first async gap. The calling route can
  // be popped while remote sign-out is in flight, disposing its WidgetRef.
  final preferences = ref.read(sharedPreferencesProvider);
  final authState = ref.read(authStateProvider.notifier);
  final authGate = ref.read(authGatePassedProvider.notifier);
  SignOutProblem? problem;

  // Start account teardown while the WidgetRef is definitely alive. The
  // coordinator captures all providers synchronously before its first await;
  // awaiting its completion below therefore cannot touch a disposed ref.
  final accountTeardown = teardownAccountState(
    ProviderScope.containerOf(ref.context, listen: false),
  );

  // Clear persisted skip-auth flag. Awaited: fire-and-forget raced the
  // navigation, and an app kill before the flush meant next launch still
  // read auth_skipped=true and skipped straight past sign-in.
  await preferences.remove('auth_skipped');
  // Nothing more can be learned about a pending deletion once the session is
  // gone; settleAccountDeletionBeforeSignOut asked while it could be.
  await preferences.remove(accountDeletionMarkerKey);

  // Sign out of Supabase if there's an active session.
  if (SupabaseService.instance.isInitialized &&
      SupabaseService.instance.isSignedIn) {
    try {
      await SupabaseService.instance.signOut();
    } catch (e, stack) {
      // An AuthException here used to be an unhandled async error: the local
      // state was never cleared, the session token stayed on the device, and
      // the user was told nothing. Clear locally and say the session may
      // still be live on the server.
      DebugLogService.instance.logError(
        LogCategory.error,
        'Sign-out failed',
        e,
        stack,
      );
      problem = SignOutProblem.serverUnreachable;
    }
  }

  try {
    await accountTeardown;
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.error,
      'Account teardown did not fully complete',
      error,
      stack,
    );
    problem ??= SignOutProblem.localCleanup;
  }

  // Reset in-memory auth state without reading a disposed WidgetRef.
  authState.state = false;
  authGate.state = false;
  return problem;
}
