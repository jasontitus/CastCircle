import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:go_router/go_router.dart';

import '../../core/responsive.dart';
import '../../core/toast.dart';
import '../../data/services/account_deletion_service.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/supabase_service.dart';
import '../../main.dart';
import '../../providers/production_providers.dart';
import '../auth/auth_screen.dart' show deletionUnconfirmedProvider;
import 'account_deletion_flow.dart';

/// A deletion is running, so the app must not leave the account by itself.
final deletingAccountProvider = StateProvider<bool>((ref) => false);

/// Clears the device once the server has deleted the account. Returns false
/// when some local data could not be removed.
typedef AccountFinalizer =
    Future<bool> Function(
      ProviderContainer container, {
      required String userId,
    });

/// Confirms and performs account deletion.
///
/// Until the server confirms, the account is intact and the user stays
/// signed in with the reason on screen. Once it does, this screen clears the
/// device and goes to sign-in itself — everything it needs is captured
/// before the request is sent, so the cleanup still runs if the route has
/// changed underneath it by then.
class DeleteAccountScreen extends ConsumerStatefulWidget {
  const DeleteAccountScreen({
    super.key,
    this.service,
    this.email,
    this.localProductions,
    this.finalize,
  });

  /// Test hook: replaces the Supabase-backed service.
  @visibleForTesting
  final AccountDeletionService? service;

  /// Test hook: replaces the signed-in account's address.
  @visibleForTesting
  final String? email;

  /// Test hook: this account's productions on this device that were never
  /// uploaded. Defaults to reading the local database.
  @visibleForTesting
  final Future<List<OwnedProduction>> Function(Set<String> onServer)?
  localProductions;

  /// Test hook: replaces [finalizeDeletedAccount].
  @visibleForTesting
  final AccountFinalizer? finalize;

  /// What the user types to arm the button.
  static const confirmationWord = 'DELETE';

  @override
  ConsumerState<DeleteAccountScreen> createState() =>
      _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends ConsumerState<DeleteAccountScreen> {
  final _confirmController = TextEditingController();
  late final AccountDeletionService _service =
      widget.service ?? AccountDeletionService.instance;
  late final String? _email =
      widget.email ?? SupabaseService.instance.currentUser?.email;

  /// Productions the server says this account organizes. Null while loading
  /// and after a failed load.
  List<OwnedProduction>? _owned;

  /// This account's productions that exist only on this device.
  List<OwnedProduction> _localOnly = const [];
  AccountDeletionException? _loadFailure;
  AccountDeletionException? _deleteFailure;
  bool _listChanged = false;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _confirmController.addListener(_onConfirmChanged);
    _loadOwned();
  }

  @override
  void dispose() {
    _confirmController.removeListener(_onConfirmChanged);
    _confirmController.dispose();
    super.dispose();
  }

  void _onConfirmChanged() => setState(() {});

  bool get _confirmed =>
      _confirmController.text.trim().toUpperCase() ==
      DeleteAccountScreen.confirmationWord;

  /// Deleting is offered only once the user has been shown what goes with
  /// the account — including the productions their cast would lose.
  bool get _canDelete => _owned != null && _confirmed && !_deleting;

  /// What would be lost that the server can't list: productions made on this
  /// device (as a guest, or still waiting to upload) and never synced. The
  /// device's copy is the only one.
  Future<List<OwnedProduction>> _readLocalOnly(Set<String> onServer) async {
    final hook = widget.localProductions;
    if (hook != null) return hook(onServer);
    final userId = _service.userId;
    final local = await ref
        .read(productionRepositoryProvider)
        .getAllProductions();
    return [
      for (final production in local)
        if (!onServer.contains(production.id) &&
            (production.organizerId == 'local' ||
                production.organizerId == userId))
          OwnedProduction(id: production.id, title: production.title),
    ];
  }

  /// Fetch both lists. Throws [AccountDeletionException].
  Future<(List<OwnedProduction>, List<OwnedProduction>)> _fetchLists() async {
    final owned = await _service.ownedProductions();
    List<OwnedProduction> localOnly;
    try {
      localOnly = await _readLocalOnly({for (final p in owned) p.id});
    } catch (e) {
      throw AccountDeletionException(
        AccountDeletionFailure.unconfirmed,
        'local list ${e.runtimeType}',
      );
    }
    return (owned, localOnly);
  }

  Future<void> _loadOwned() async {
    setState(() {
      _owned = null;
      _loadFailure = null;
    });
    try {
      final (owned, localOnly) = await _fetchLists();
      if (!mounted) return;
      setState(() {
        _owned = owned;
        _localOnly = localOnly;
      });
    } on AccountDeletionException catch (e) {
      if (!mounted) return;
      setState(() => _loadFailure = e);
    }
  }

  static Set<String> _ids(List<OwnedProduction> list) => {
    for (final production in list) production.id,
  };

  Future<void> _delete() async {
    if (!_canDelete) return;
    // Held by the notifiers, not `ref`: this screen may be gone by the end.
    final running = ref.read(deletingAccountProvider.notifier);
    ref.read(deletionUnconfirmedProvider.notifier).state = false;
    running.state = true;
    try {
      await _deleteAccount();
    } finally {
      if (running.mounted) running.state = false;
    }
  }

  Future<void> _deleteAccount() async {
    final userId = _service.userId;
    if (userId == null) {
      setState(() {
        _deleteFailure = const AccountDeletionException(
          AccountDeletionFailure.notSignedIn,
        );
      });
      return;
    }
    FocusScope.of(context).unfocus();

    // Everything the cleanup needs, taken now: once the server has deleted
    // the account the cleanup must run even if this screen is gone.
    final container = ProviderScope.containerOf(context, listen: false);
    final router = GoRouter.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final preferences = ref.read(sharedPreferencesProvider);
    final finalize = widget.finalize ?? finalizeDeletedAccount;
    final unconfirmed = ref.read(deletionUnconfirmedProvider.notifier);

    setState(() {
      _deleting = true;
      _deleteFailure = null;
      _listChanged = false;
    });

    // The list on screen is what the user agreed to. If it has changed (a
    // production created on another device, an upload that just finished),
    // show the new one and ask again rather than delete something unnamed.
    try {
      final (owned, localOnly) = await _fetchLists();
      final changed =
          !_sameIds(_ids(owned), _ids(_owned!)) ||
          !_sameIds(_ids(localOnly), _ids(_localOnly));
      if (changed) {
        if (!mounted) return;
        setState(() {
          _owned = owned;
          _localOnly = localOnly;
          _listChanged = true;
          _deleting = false;
        });
        return;
      }
    } on AccountDeletionException catch (e) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _deleteFailure = e;
      });
      return;
    }

    await preferences.setString(accountDeletionMarkerKey, userId);
    final AccountDeletionResult result;
    try {
      result = await _service.deleteAccount();
    } on AccountDeletionException catch (e) {
      // "Unconfirmed" keeps the marker: the request may have landed, and the
      // next launch will find out. Anything else means the account exists.
      if (e.failure != AccountDeletionFailure.unconfirmed) {
        await preferences.remove(accountDeletionMarkerKey);
      } else if (unconfirmed.mounted) {
        // Should the session end too, the sign-in screen must not claim that
        // everything is still here.
        unconfirmed.state = true;
      }
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _deleteFailure = e;
      });
      return;
    }

    // The account is gone. From here on nothing depends on this widget.
    AnalyticsService.instance.logAccountDeleted();
    final deviceCleared = await finalize(container, userId: userId);
    messenger.showAutoToast(
      SnackBar(
        content: Text(_doneMessage(result, deviceCleared)),
        duration: const Duration(seconds: 8),
      ),
    );
    router.go('/auth');
  }

  static bool _sameIds(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static String _doneMessage(AccountDeletionResult result, bool deviceCleared) {
    if (result.recordingsPending > 0) {
      return 'Your account was deleted. Some recordings are still being '
          'removed from our servers.';
    }
    if (!deviceCleared) {
      return 'Your account was deleted, but some files on this device '
          "couldn't be removed. Deleting the app removes them.";
    }
    return 'Your account was deleted.';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return PopScope(
      // The request finishes either way; staying put means the user sees
      // how it ended.
      canPop: !_deleting,
      child: Scaffold(
        appBar: AppBar(title: const Text('Delete account')),
        body: SafeArea(
          child: ContentConstraint(
            maxWidth: 640,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _email == null
                        ? 'This permanently deletes your CastCircle account.'
                        : 'This permanently deletes the CastCircle account '
                              'for $_email.',
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.4),
                  ),
                  const SizedBox(height: 20),
                  Text('What gets deleted', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  _bullet(theme, 'Your sign-in and profile.'),
                  _bullet(
                    theme,
                    'Every production you organize — for the whole cast, '
                    'including the recordings your cast made for it.',
                  ),
                  _buildOwned(theme),
                  if (_localOnly.isNotEmpty) _buildLocalOnly(theme),
                  _bullet(
                    theme,
                    'Your recordings and your place in productions other '
                    'people organize.',
                  ),
                  _bullet(
                    theme,
                    'Feedback and diagnostic logs you sent from this account.',
                  ),
                  _bullet(
                    theme,
                    'The copies of your productions on this device. Other '
                    'devices keep theirs until the app is removed there.',
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'This can’t be undone.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 20),
                  TextField(
                    key: const Key('delete-account-confirm'),
                    controller: _confirmController,
                    enabled: !_deleting,
                    autocorrect: false,
                    enableSuggestions: false,
                    textCapitalization: TextCapitalization.characters,
                    decoration: const InputDecoration(
                      labelText:
                          'Type ${DeleteAccountScreen.confirmationWord} '
                          'to confirm',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (_listChanged) ...[
                    const SizedBox(height: 16),
                    Text(
                      'Your productions changed since this screen opened. '
                      'Check the list above, then press delete again.',
                      key: const Key('delete-account-list-changed'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.error,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                  if (_deleteFailure != null) ...[
                    const SizedBox(height: 16),
                    _buildFailure(theme, _deleteFailure!),
                  ],
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    key: const Key('delete-account-submit'),
                    onPressed: _canDelete ? _delete : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: scheme.error,
                      foregroundColor: scheme.onError,
                    ),
                    icon: _deleting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.delete_forever),
                    label: Text(_deleting ? 'Deleting…' : 'Delete my account'),
                  ),
                  if (_deleting) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Deleting your account and removing your recordings. '
                      'Keep the app open.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The productions that go with the account, named — or the reason they
  /// can't be shown, which blocks deletion until it can.
  Widget _buildOwned(ThemeData theme) {
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    const indent = EdgeInsets.only(left: 22, bottom: 8);

    if (_loadFailure != null) {
      return Padding(
        padding: indent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              "Couldn't check which productions you organize, so deleting "
              'is unavailable for now. ${_loadFailure!.userMessage}',
              key: const Key('delete-account-load-failed'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            TextButton(onPressed: _loadOwned, child: const Text('Try again')),
          ],
        ),
      );
    }
    final owned = _owned;
    if (owned == null) {
      return Padding(
        padding: indent,
        child: Text(
          'Checking which productions you organize…',
          style: theme.textTheme.bodyMedium?.copyWith(color: muted),
        ),
      );
    }
    if (owned.isEmpty) {
      return Padding(
        padding: indent,
        child: Text(
          _localOnly.isEmpty
              ? 'You don’t organize any productions.'
              : 'You don’t organize any productions on our servers.',
          style: theme.textTheme.bodyMedium?.copyWith(color: muted),
        ),
      );
    }
    return Padding(
      padding: indent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            owned.length == 1
                ? 'You organize 1 production:'
                : 'You organize ${owned.length} productions:',
            style: theme.textTheme.bodyMedium,
          ),
          for (final production in owned)
            Text(
              '“${production.title.isEmpty ? 'Untitled' : production.title}”',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      ),
    );
  }

  /// Productions that exist only here: this device's copy is the only one,
  /// so "the copies on this device" would undersell what is lost.
  Widget _buildLocalOnly(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(left: 22, bottom: 8),
      child: Column(
        key: const Key('delete-account-local-only'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _localOnly.length == 1
                ? 'This one was never uploaded — this device has the only '
                      'copy, and it will be deleted:'
                : 'These were never uploaded — this device has the only '
                      'copies, and they will be deleted:',
            style: theme.textTheme.bodyMedium,
          ),
          for (final production in _localOnly)
            Text(
              '“${production.title.isEmpty ? 'Untitled' : production.title}”',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      ),
    );
  }

  Widget _bullet(ThemeData theme, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(width: 22, child: Text('•')),
          Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }

  Widget _buildFailure(ThemeData theme, AccountDeletionException failure) {
    final onError = theme.colorScheme.onErrorContainer;
    return Card(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              failure.failure == AccountDeletionFailure.unconfirmed
                  ? 'Couldn’t confirm'
                  : 'Account not deleted',
              style: theme.textTheme.titleSmall?.copyWith(
                color: onError,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              failure.userMessage,
              style: theme.textTheme.bodyMedium?.copyWith(color: onError),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('delete-account-feedback'),
              onPressed: () => context.push('/feedback'),
              style: OutlinedButton.styleFrom(foregroundColor: onError),
              icon: const Icon(Icons.feedback_outlined),
              label: const Text('Tell us it failed'),
            ),
          ],
        ),
      ),
    );
  }
}
