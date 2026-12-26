import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:go_router/go_router.dart';

import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthException, AuthRetryableFetchException, OtpType, User;

import '../../app.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/deep_link_service.dart';
import '../../data/services/supabase_service.dart';
import '../../main.dart';
import '../../providers/production_providers.dart';
import '../../core/toast.dart';
import '../../core/invite_text.dart';

/// Auth state provider — tracks whether user is signed in.
final authStateProvider = StateProvider<bool>((ref) {
  return SupabaseService.instance.isSignedIn;
});

/// Whether a real account is signed in. [authStateProvider] is also true
/// for a guest ("Continue without account"), so anything only an account
/// can do — deleting it, for one — keys on this instead.
final hasAccountProvider = Provider<bool>((ref) {
  ref.watch(authStateProvider);
  return SupabaseService.instance.currentUser != null;
});

/// True when a sign-up "succeeded" for an address that already has an account.
///
/// With email confirmation on, Supabase will not say an address is taken (that
/// would let anyone probe for accounts). It answers with a placeholder user
/// that has no session and an EMPTY identity list, and sends no email. Taken at
/// face value that reads as "check your inbox" for a message that never comes.
/// A genuinely new sign-up carries one identity; a null list is an older server
/// shape we can't judge, so it is treated as new.
@visibleForTesting
bool signUpHitExistingAccount(User? user) {
  final identities = user?.identities;
  return identities != null && identities.isEmpty;
}

/// The server ended the session, so the sign-in screen has to say why it is
/// there. True until the next sign-in or choice to go on without an account.
final sessionEndedProvider = StateProvider<bool>((ref) => false);

/// The server's answer to deleting the account was lost. Takes the place of
/// "still here" when the session ends as well.
final deletionUnconfirmedProvider = StateProvider<bool>((ref) => false);

/// Where people can ask for their account to be deleted.
const supportEmail = 'jason@tiltastech.com';

/// True while the person is signing out on purpose.
final signingOutProvider = StateProvider<bool>((ref) => false);

/// Leave guest mode for the sign-in screen. The router only shows it while the
/// auth gate is closed.
void openSignIn(BuildContext context, WidgetRef ref) {
  ref.read(authGatePassedProvider.notifier).state = false;
  context.go('/auth');
}

class AuthScreen extends ConsumerStatefulWidget {
  const AuthScreen({super.key});

  @override
  ConsumerState<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends ConsumerState<AuthScreen> {
  static const _minimumPasswordLength = 12;
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();

  /// Null until the person chooses. Most people with an invite are new, so an
  /// invite starts them on "Create account".
  bool? _chosenSignUp;
  bool get _isSignUp => _chosenSignUp ?? ref.read(pendingJoinProvider) != null;
  bool _isLoading = false;
  bool _showPassword = false;
  String? _error;

  /// Good news to show in place of an error, such as "reset link sent".
  String? _notice;

  /// Set once a signup succeeds but returns no session (email confirmation
  /// required), or a sign-in is rejected for an unconfirmed address. Drives
  /// the "check your inbox" panel instead of dropping the user into the app
  /// without a session.
  String? _awaitingConfirmationFor;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pendingJoin = ref.watch(pendingJoinProvider);

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Pending invite banner
                  if (pendingJoin != null) ...[
                    Card(
                      color: Theme.of(context).colorScheme.primaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Row(
                          children: [
                            Icon(
                              Icons.mail_outline,
                              color: Theme.of(
                                context,
                              ).colorScheme.onPrimaryContainer,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    pendingJoin.characterName != null
                                        ? 'You\'re invited to '
                                              '${inviteVerb(pendingJoin.role)} '
                                              '${pendingJoin.characterName}'
                                        : 'You\'re joining a production',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onPrimaryContainer,
                                          fontWeight: FontWeight.bold,
                                        ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'Create an account or sign in to join. '
                                    'We\'ve kept your code: '
                                    '${pendingJoin.code}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onPrimaryContainer,
                                        ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close),
                              tooltip: 'Remove invite',
                              color: Theme.of(
                                context,
                              ).colorScheme.onPrimaryContainer,
                              onPressed: _isLoading ? null : _dismissInvite,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  if (ref.watch(sessionEndedProvider)) ...[
                    Card(
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            ref.watch(deletionUnconfirmedProvider)
                                ? 'You\'ve been signed out, but we couldn\'t '
                                      'confirm that your account was deleted. '
                                      'If you can still sign in, try again. '
                                      'If it keeps failing, email '
                                      '$supportEmail and we\'ll delete it for '
                                      'you.'
                                : 'You\'ve been signed out. Sign in again to '
                                      'see your productions. Everything on '
                                      'this device is still here.',
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  // Logo area
                  Icon(
                    Icons.theater_comedy,
                    size: 72,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'CastCircle',
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Your scene partner in your pocket',
                    style: Theme.of(
                      context,
                    ).textTheme.bodyMedium?.copyWith(color: Colors.grey[400]),
                  ),
                  const SizedBox(height: 48),
                  // Email field
                  AutofillGroup(
                    child: Column(
                      children: [
                        TextField(
                          controller: _emailController,
                          keyboardType: TextInputType.emailAddress,
                          autofillHints: const [AutofillHints.email],
                          textInputAction: TextInputAction.next,
                          decoration: const InputDecoration(
                            labelText: 'Email',
                            border: OutlineInputBorder(),
                            prefixIcon: Icon(Icons.email_outlined),
                          ),
                        ),
                        const SizedBox(height: 16),
                        // Password field
                        TextField(
                          controller: _passwordController,
                          obscureText: !_showPassword,
                          autofillHints: _isSignUp
                              ? const [AutofillHints.newPassword]
                              : const [AutofillHints.password],
                          textInputAction: TextInputAction.done,
                          decoration: InputDecoration(
                            labelText: 'Password',
                            helperText: _isSignUp
                                ? 'Use at least $_minimumPasswordLength characters; '
                                      'a passphrase works well.'
                                : null,
                            border: const OutlineInputBorder(),
                            helperMaxLines: 3,
                            prefixIcon: const Icon(Icons.lock_outlined),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _showPassword
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                              tooltip: _showPassword
                                  ? 'Hide password'
                                  : 'Show password',
                              onPressed: () => setState(
                                () => _showPassword = !_showPassword,
                              ),
                            ),
                          ),
                          onSubmitted: (_) => _submit(),
                        ),
                      ],
                    ),
                  ),
                  if (!_isSignUp)
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: _isLoading ? null : _sendPasswordReset,
                        child: const Text('Forgot password?'),
                      ),
                    ),
                  // Signup succeeded but the account needs email confirmation
                  // before it has a session — say so instead of silently
                  // doing nothing when the button is tapped.
                  if (_awaitingConfirmationFor != null) ...[
                    const SizedBox(height: 16),
                    Card(
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          children: [
                            Icon(
                              Icons.mark_email_unread_outlined,
                              size: 36,
                              color: Theme.of(
                                context,
                              ).colorScheme.onSecondaryContainer,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'Confirm your email',
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSecondaryContainer,
                                    fontWeight: FontWeight.bold,
                                  ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'We sent a link to $_awaitingConfirmationFor. '
                              'Tap it, then come back and sign in.',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSecondaryContainer
                                        .withValues(alpha: 0.85),
                                  ),
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              alignment: WrapAlignment.center,
                              spacing: 8,
                              children: [
                                TextButton.icon(
                                  onPressed: _isLoading
                                      ? null
                                      : _resendConfirmation,
                                  icon: const Icon(Icons.refresh, size: 18),
                                  label: const Text('Resend email'),
                                ),
                                TextButton(
                                  onPressed: _isLoading
                                      ? null
                                      : () => setState(() {
                                          _awaitingConfirmationFor = null;
                                          _chosenSignUp = false;
                                          _error = null;
                                        }),
                                  child: const Text('I confirmed — sign in'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                  if (_notice != null) ...[
                    const SizedBox(height: 12),
                    Semantics(liveRegion: true, child: Text(_notice!)),
                  ],
                  const SizedBox(height: 24),
                  // Submit button
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _isLoading ? null : _submit,
                      child: _isLoading
                          ? const SizedBox(
                              height: 20,
                              width: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(_isSignUp ? 'Create Account' : 'Sign In'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  // Toggle sign in / sign up
                  TextButton(
                    onPressed: () => setState(() {
                      _chosenSignUp = !_isSignUp;
                      _error = null;
                      _notice = null;
                    }),
                    child: Text(
                      _isSignUp
                          ? 'Already have an account? Sign in'
                          : 'New here? Create an account',
                    ),
                  ),
                  const SizedBox(height: 24),
                  // Skip auth for local-only usage
                  OutlinedButton(
                    onPressed: _skipAuth,
                    child: const Text('Continue without account'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    // The invite stays put, so this is not a dead end.
                    pendingJoin != null
                        ? 'Joining needs an account. Your code will be waiting '
                              'under Join Production.'
                        : 'You can sign in later to sync with your cast',
                    textAlign: TextAlign.center,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.grey[400]),
                  ),
                  const SizedBox(height: 16),
                  // The one place a tester who can't get in can tell us —
                  // every other feedback entry point is behind this screen.
                  TextButton(
                    onPressed: () => context.push('/feedback'),
                    child: const Text('Trouble signing in? Tell us'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _dismissInvite() {
    // The invite decides which form is shown first; keep the one on screen.
    _chosenSignUp = _isSignUp;
    ref.read(pendingJoinProvider.notifier).state = null;
    DeepLinkService.instance.clearPending();
  }

  /// Sign in with the password as typed. Earlier versions removed spaces
  /// around a new password, so those accounts only accept it without them.
  Future<void> _signIn(String email, String password) async {
    try {
      await SupabaseService.instance.signInWithEmail(email, password);
    } catch (error) {
      final trimmed = password.trim();
      if (!_isWrongPassword(error) || trimmed == password || trimmed.isEmpty) {
        rethrow;
      }
      await SupabaseService.instance.signInWithEmail(email, trimmed);
    }
  }

  static bool _isWrongPassword(Object e) =>
      e.toString().toLowerCase().contains('invalid login credentials');

  static const _maybeExistingAccount =
      'You may already have an account. Sign in, or use Forgot password.';

  Future<void> _submit() async {
    final email = _emailController.text.trim();
    final password = _passwordController.text;

    if (email.isEmpty || password.isEmpty) {
      setState(() => _error = 'Please enter email and password');
      return;
    }
    if (_isSignUp && password.length < _minimumPasswordLength) {
      setState(
        () => _error =
            'Use a password of at least $_minimumPasswordLength characters.',
      );
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
      _notice = null;
    });

    try {
      if (_isSignUp) {
        final res = await SupabaseService.instance.signUpWithEmail(
          email,
          password,
        );
        if (res.session == null && signUpHitExistingAccount(res.user)) {
          if (mounted) {
            setState(() {
              _chosenSignUp = false;
              _awaitingConfirmationFor = null;
              _error = _maybeExistingAccount;
            });
          }
          return;
        }
        // With email confirmation enabled the server returns a user but NO
        // session — the account isn't usable until the link is clicked. The
        // old code navigated straight into the app, leaving the user
        // "signed in" with no session and every cloud call failing.
        if (res.session == null) {
          if (mounted) {
            setState(() {
              _awaitingConfirmationFor = email;
              _isLoading = false;
            });
          }
          return;
        }
      } else {
        await _signIn(email, password);
      }
      TextInput.finishAutofillContext();
      if (mounted) {
        ref.read(authStateProvider.notifier).state = true;
        ref.read(authGatePassedProvider.notifier).state = true;

        // If there's a pending join, go straight to join screen
        final pendingJoin = ref.read(pendingJoinProvider);
        if (pendingJoin != null) {
          context.go('/join');
        } else {
          context.go('/');
        }
      }
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Sign-in or sign-up failed',
        e,
        stack,
      );
      if (mounted) {
        setState(() => _error = _friendlyAuthError(e, email));
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  /// Raw Supabase errors are unhelpful to actors ("AuthApiException(message:
  /// Email not confirmed, statusCode: 400)"). Translate the ones users
  /// actually hit.
  String _friendlyAuthError(Object e, String email) {
    final text = e.toString().toLowerCase();
    if (text.contains('not confirmed')) {
      _awaitingConfirmationFor = email;
      return 'Confirm your email first — check your inbox for the link '
          'we sent to $email.';
    }
    if (_isWrongPassword(e)) {
      return 'Wrong email or password.';
    }
    if (text.contains('already registered') ||
        text.contains('already been registered')) {
      _chosenSignUp = false;
      return _maybeExistingAccount;
    }
    if (text.contains('password') && text.contains('characters')) {
      return 'Use a password of at least $_minimumPasswordLength characters.';
    }
    if (_isBadEmail(e)) return _badEmailMessage;
    if (e is AuthException && e.statusCode == '429') {
      return 'Too many tries. Wait a few minutes, then try again.';
    }
    if (_neverReachedServer(e)) return _offlineMessage;
    return _isSignUp
        ? 'Couldn\'t create your account. Please try again.'
        : 'Couldn\'t sign you in. Please try again.';
  }

  static const _badEmailMessage = 'Check your email address and try again.';
  static const _offlineMessage =
      'Couldn\'t reach the server. Check your connection and try again.';

  static bool _isBadEmail(Object e) =>
      e is AuthException &&
      (e.code == 'validation_failed' || e.code == 'email_address_invalid');

  static bool _neverReachedServer(Object e) =>
      e is! AuthException || e is AuthRetryableFetchException;

  Future<void> _sendPasswordReset() async {
    final email = _emailController.text.trim();
    if (!email.contains('@')) {
      setState(() {
        _notice = null;
        _error = 'Enter your email address above, then tap "Forgot password?"';
      });
      return;
    }
    setState(() {
      _isLoading = true;
      _error = null;
      _notice = null;
    });
    String? error;
    try {
      await SupabaseService.instance.sendPasswordReset(email);
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Password reset request failed',
        e,
        stack,
      );
      // Anything else the server says, such as "you asked a minute ago", only
      // happens for a real account. Repeating it here would tell a stranger
      // who has one.
      error = _isBadEmail(e)
          ? _badEmailMessage
          : _neverReachedServer(e)
          ? _offlineMessage
          : null;
    }
    if (!mounted) return;
    setState(() {
      _isLoading = false;
      _error = error;
      if (error == null) {
        _notice =
            'If that email has an account, we\'ve sent a reset link. Open it '
            'to choose a new password, then sign in here.';
      }
    });
  }

  Future<void> _resendConfirmation() async {
    final email = _awaitingConfirmationFor;
    if (email == null) return;
    setState(() => _isLoading = true);
    try {
      await SupabaseService.instance.client.auth.resend(
        type: OtpType.signup,
        email: email,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(content: Text('Confirmation email re-sent to $email')),
        );
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Resend confirmation failed',
        e,
      );
      if (mounted) {
        setState(
          () => _error =
              'Couldn\'t resend the email. Wait a minute, then try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _skipAuth() {
    // Guest mode is a SUPPORTED product state (confirmed 2026-07-30): the
    // whole local experience works without an account; an email/sign-in is
    // required only to join or share productions, and every cloud entry
    // point (join screen, share/sync paths) independently checks
    // isSignedIn. The flag below is therefore a UX convenience, not a
    // security boundary — a spuriously-restored flag grants nothing that
    // tapping "skip" wouldn't.
    // Persist the skip choice so the user isn't asked again on next launch.
    ref.read(sharedPreferencesProvider).setBool('auth_skipped', true);
    ref.read(authStateProvider.notifier).state = true;
    ref.read(sessionEndedProvider.notifier).state = false;
    ref.read(deletionUnconfirmedProvider.notifier).state = false;
    ref.read(authGatePassedProvider.notifier).state = true;
    context.go('/');
  }
}
