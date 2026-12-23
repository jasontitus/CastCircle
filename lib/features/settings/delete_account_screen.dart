import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:go_router/go_router.dart';

import '../../core/responsive.dart';
import '../../core/toast.dart';
import '../../data/models/production_models.dart';
import '../../data/models/script_sync_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/demo_production_service.dart';
import '../../data/services/supabase_service.dart';
import '../../providers/production_providers.dart';
import '../auth/auth_screen.dart'
    show deletionUnconfirmedProvider, supportEmail;
import '../cast_manager/share_production.dart';
import 'sign_out.dart';

/// A deletion is running, so the app must not leave the account by itself.
final deletingAccountProvider = StateProvider<bool>((ref) => false);

/// Settings > Account > Delete account. Shows what goes, asks twice, deletes.
class DeleteAccountScreen extends ConsumerStatefulWidget {
  const DeleteAccountScreen({
    super.key,
    @visibleForTesting this.loadImpact,
    @visibleForTesting this.deleteAccount,
  });

  /// Stand in for the server calls in tests.
  final Future<List<AccountDeletionImpact>> Function()? loadImpact;
  final Future<void> Function()? deleteAccount;

  @override
  ConsumerState<DeleteAccountScreen> createState() =>
      _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends ConsumerState<DeleteAccountScreen> {
  /// Null until the server has said what would be deleted.
  List<AccountDeletionImpact>? _impact;
  String? _error;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _loadImpact();
  }

  Future<void> _loadImpact() async {
    if (_error != null) setState(() => _error = null);
    try {
      final load =
          widget.loadImpact ??
          SupabaseService.instance.fetchAccountDeletionImpact;
      final impact = await load();
      if (mounted) setState(() => _impact = impact);
    } catch (error, stack) {
      _log('Loading what account deletion removes failed', error, stack);
      if (!mounted) return;
      setState(
        () => _error = _notSupported(error)
            ? _notSupportedMessage
            : 'Couldn\'t check what would be deleted. Check your connection '
                  'and try again. If it keeps failing, email $supportEmail '
                  'and we\'ll delete your account for you.',
      );
    }
  }

  static void _log(String message, Object error, StackTrace stack) =>
      DebugLogService.instance.logError(
        LogCategory.error,
        message,
        error,
        stack,
      );

  /// The server has not been given this feature yet.
  static bool _notSupported(Object error) => error is ServerTooOldException;

  static const _notSupportedMessage =
      'You can\'t delete your account in the app yet. Email $supportEmail '
      'from the address you signed up with and we\'ll delete it for you.';

  /// Productions nobody else has a copy of. They belong to this account on
  /// this device, so they could not be opened again after it is gone.
  List<Production> get _onThisDeviceOnly => [
    for (final production in ref.read(productionsProvider))
      if (isOnThisDeviceOnly(production) &&
          !DemoProductionService.isDemo(production))
        production,
  ];

  Future<void> _confirmAndDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete your account for good?'),
        content: const Text(
          'Everything listed here is deleted straight away. Nobody can bring '
          'it back.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep my account'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete for good'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    ref.read(deletionUnconfirmedProvider.notifier).state = false;
    final running = ref.read(deletingAccountProvider.notifier);
    running.state = true;
    try {
      await _delete();
    } finally {
      if (running.mounted) running.state = false;
    }
  }

  Future<void> _delete() async {
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      final delete =
          widget.deleteAccount ?? SupabaseService.instance.deleteAccount;
      await delete();
    } catch (error, stack) {
      _log('Account deletion failed', error, stack);
      if (!mounted) return;
      ref.read(deletionUnconfirmedProvider.notifier).state = !_notSupported(
        error,
      );
      setState(() {
        _deleting = false;
        _error = _notSupported(error)
            ? _notSupportedMessage
            : 'We couldn\'t confirm that your account was deleted. Check your '
                  'connection and try again. If it keeps failing, email '
                  '$supportEmail and we\'ll delete it for you.';
      });
      return;
    }
    // Back is held while deleting, so this State outlives the request.
    if (!mounted) return;
    final productions = ref.read(productionsProvider.notifier);
    final account = ref.read(activeAccountNamespaceProvider);
    for (final production in [...ref.read(productionsProvider)]) {
      try {
        await productions.remove(
          production.id,
          forEveryone:
              production.organizerId == account ||
              isOnThisDeviceOnly(production),
        );
      } catch (error, stack) {
        _log('Removing a deleted account\'s production failed', error, stack);
      }
    }
    if (!mounted) return;
    // The account is gone, so a server refusing to close its session is not
    // worth reporting.
    await signOutOfAccount(ref);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showAutoToast(
      const SnackBar(content: Text('Your account has been deleted.')),
    );
    context.go('/auth');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final impact = _impact;
    final deviceOnly = _onThisDeviceOnly;
    return PopScope(
      canPop: !_deleting,
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: 'Back',
            onPressed: _deleting
                ? null
                : () => context.canPop() ? context.pop() : context.go('/'),
          ),
          title: const Text('Delete account'),
        ),
        body: _deleting
            ? const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Deleting your account…'),
                  ],
                ),
              )
            : ContentConstraint(
                maxWidth: 560,
                child: ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    if (impact != null) ...[
                      Text(
                        'This deletes your account, your recordings and your '
                        'place in every cast.',
                        style: theme.textTheme.bodyLarge,
                      ),
                      if (impact.isNotEmpty) ...[
                        const SizedBox(height: 24),
                        Text(
                          'Deleted for everyone',
                          style: theme.textTheme.titleMedium,
                        ),
                        const Text(
                          'You run these productions. Their scripts and '
                          'recordings go for the whole cast.',
                        ),
                        for (final production in impact)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.theater_comedy),
                            title: Text(production.title),
                            subtitle: Text(switch (production.castCount) {
                              0 => 'Nobody else has joined',
                              1 => '1 other person will lose it',
                              final count => '$count other people will lose it',
                            }),
                          ),
                      ],
                      if (deviceOnly.isNotEmpty) ...[
                        const SizedBox(height: 24),
                        Text(
                          'Deleted from this device',
                          style: theme.textTheme.titleMedium,
                        ),
                        const Text(
                          'These were never shared, so there is no other copy.',
                        ),
                        for (final production in deviceOnly)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.phone_android),
                            title: Text(production.title),
                          ),
                      ],
                      const SizedBox(height: 24),
                    ] else if (_error == null)
                      const Padding(
                        padding: EdgeInsets.all(32),
                        child: Center(child: CircularProgressIndicator()),
                      ),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 24),
                        child: Semantics(
                          liveRegion: true,
                          child: SelectableText(
                            _error!,
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                      ),
                    if (impact != null)
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.colorScheme.error,
                          foregroundColor: theme.colorScheme.onError,
                          minimumSize: const Size.fromHeight(48),
                        ),
                        onPressed: _confirmAndDelete,
                        child: const Text('Delete my account'),
                      )
                    else if (_error != null && _error != _notSupportedMessage)
                      OutlinedButton(
                        onPressed: _loadImpact,
                        child: const Text('Try again'),
                      ),
                  ],
                ),
              ),
      ),
    );
  }
}
