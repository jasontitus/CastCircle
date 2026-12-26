import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/responsive.dart';
import '../../core/work_pages.dart';
import '../../data/models/cast_member_model.dart';
import '../../data/models/production_models.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/deep_link_service.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/voice_config_service.dart';
import '../../providers/production_providers.dart';
import '../../providers/script_saver.dart';
import '../../core/toast.dart';
import '../auth/auth_screen.dart';
import '../cast_manager/cloud_cast.dart';
import '../cast_manager/invite_text.dart';
import '../production_hub/cloud_script.dart';

class JoinProductionScreen extends ConsumerStatefulWidget {
  const JoinProductionScreen({super.key});

  @override
  ConsumerState<JoinProductionScreen> createState() =>
      _JoinProductionScreenState();
}

class _JoinProductionScreenState extends ConsumerState<JoinProductionScreen> {
  final _codeController = TextEditingController();
  final _nameController = TextEditingController();
  bool _loading = false;
  bool _goingBack = false;
  String? _error;

  // After lookup
  Map<String, dynamic>? _foundProduction;
  List<Map<String, dynamic>> _roster = const [];

  /// Cast row ids the joiner has ticked. More than one when doubling.
  final Set<String> _selectedRoles = {};
  bool _joinWithoutRole = false;

  // Deep link pre-fill
  String? _prefilledCharacter;
  CastRole? _prefilledRole;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkPendingJoin();
    });
  }

  /// Fill the form from a waiting invite and look it up.
  ///
  /// The invite stays pending until the server has answered. Someone who still
  /// has to sign in, or is offline, finds it here again afterwards.
  void _checkPendingJoin() {
    final pending = ref.read(pendingJoinProvider);
    if (pending == null || _loading || _goingBack) return;
    setState(() {
      _startOver();
      _codeController.text = pending.code;
      _prefilledCharacter = pending.characterName;
      _prefilledRole = pending.role;
      if (pending.actorName != null) {
        _nameController.text = pending.actorName!;
      }
    });
    if (SupabaseService.instance.isSignedIn) _lookupCode();
  }

  void _startOver() {
    _foundProduction = null;
    _roster = const [];
    _selectedRoles.clear();
    _joinWithoutRole = false;
    _error = null;
  }

  /// The server has answered for [code], so that invite has done its job. A
  /// newer one that arrived meanwhile is left alone.
  void _consumePendingJoin(String code) {
    if (ref.read(pendingJoinProvider)?.code != code) return;
    ref.read(pendingJoinProvider.notifier).state = null;
    DeepLinkService.instance.clearPending();
  }

  /// The person does not want the waiting invite.
  void _dismissInvite() {
    setState(() {
      _startOver();
      _codeController.clear();
      _prefilledCharacter = null;
      _prefilledRole = null;
    });
    ref.read(pendingJoinProvider.notifier).state = null;
    DeepLinkService.instance.clearPending();
  }

  /// Go and sign in, keeping the code (typed or from a link) for afterwards.
  Future<void> _signInToJoin() async {
    if (!_isCode(_codeController.text.trim().toUpperCase())) {
      setState(() => _error = 'Enter the 6-character code');
      return;
    }
    if (!await _mayCloseOpenWork() || !mounted) return;
    _keepInvite();
    openSignIn(context, ref);
  }

  /// Have the code, and what is known about its invite, wait for the next time
  /// this screen opens.
  void _keepInvite() {
    final name = _nameController.text.trim();
    ref.read(pendingJoinProvider.notifier).state = PendingJoin(
      code: _codeController.text.trim().toUpperCase(),
      characterName: _prefilledCharacter,
      actorName: name.isEmpty ? null : name,
      role: _prefilledRole,
    );
  }

  /// A link opens this screen above whatever was open, and going on from here
  /// closes that. Ask first when it may hold something unsaved.
  Future<bool> _mayCloseOpenWork() async {
    final work = openWorkPage(GoRouter.of(context).routerDelegate);
    if (work == null) return true;
    final close = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text('$work is still open'),
        content: const Text(
          'Going on closes it, and anything you have not saved there is '
          'lost.\n\nIf you go back to finish first, your invite is kept: tap '
          '"Join Production" on the Home screen when you are ready.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Close it and go on'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Go back'),
          ),
        ],
      ),
    );
    if (!mounted) return false;
    if (close == false) {
      _goingBack = true;
      _keepInvite();
      _leave();
    }
    return close ?? false;
  }

  static bool _isCode(String code) => RegExp(r'^[A-Z0-9]{6}$').hasMatch(code);

  @override
  void dispose() {
    _codeController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  void _leave() => context.canPop() ? context.pop() : context.go('/');

  @override
  Widget build(BuildContext context) {
    // Rebuild when a session appears or ends while this screen is open.
    ref.watch(authStateProvider);
    ref.listen(pendingJoinProvider, (previous, next) {
      if (next != null) _checkPendingJoin();
    });
    final isSignedIn = SupabaseService.instance.isSignedIn;

    final scaffold = Scaffold(
      appBar: AppBar(
        title: const Text('Join a Production'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: _loading ? null : _leave,
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ContentConstraint(
          maxWidth: 520,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: isSignedIn && _foundProduction != null
                ? _buildConfirmStep(context)
                : _buildCodeStep(context, isSignedIn: isSignedIn),
          ),
        ),
      ),
    );

    // Leaving mid-request would tear this State down while a lookup/join is
    // still in flight; a half-finished join can also create the cloud cast row
    // without ever saving the production locally. Hold the screen (and the
    // swipe/system back it covers) until the request settles.
    return PopScope(
      // As the only page (opened from a link) a system Back goes to Home
      // instead of closing the app.
      canPop: !_loading && context.canPop(),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (!_loading) {
          _leave();
          return;
        }
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text('Still contacting the server — one moment.'),
            duration: Duration(seconds: 2),
          ),
        );
      },
      child: scaffold,
    );
  }

  /// Step 1: the code. Signed out, the code is kept while they sign in.
  List<Widget> _buildCodeStep(
    BuildContext context, {
    required bool isSignedIn,
  }) {
    final theme = Theme.of(context);
    final invitedTo = _prefilledCharacter;
    return [
      if (!isSignedIn)
        Card(
          color: theme.colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Icon(
                  Icons.mail_outline,
                  size: 40,
                  color: theme.colorScheme.onSecondaryContainer,
                ),
                const SizedBox(height: 12),
                Text(
                  invitedTo != null
                      ? 'You\'re invited to ${inviteVerb(_prefilledRole)} '
                            '$invitedTo'
                      : 'Join your cast',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'You need a free account so your cast can share the script '
                  'and recordings with you. We\'ll keep your code while you '
                  'sign in.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
              ],
            ),
          ),
        )
      else
        ExcludeSemantics(
          child: Icon(
            Icons.vpn_key_outlined,
            size: 64,
            color: theme.colorScheme.primary.withValues(alpha: 0.5),
          ),
        ),
      const SizedBox(height: 16),
      Text(
        'Enter the 6-character code\nshared by your director',
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyLarge,
      ),
      const SizedBox(height: 24),
      TextField(
        controller: _codeController,
        textAlign: TextAlign.center,
        textCapitalization: TextCapitalization.characters,
        maxLength: 6,
        style: theme.textTheme.headlineLarge?.copyWith(
          letterSpacing: 8,
          fontWeight: FontWeight.bold,
        ),
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          counterText: '',
          labelText: 'Join code',
          floatingLabelBehavior: FloatingLabelBehavior.always,
          hintText: 'H4MK7P',
          hintStyle: theme.textTheme.headlineLarge?.copyWith(
            letterSpacing: 8,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
          ),
          errorText: _error,
          errorMaxLines: 4,
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => isSignedIn ? _lookupCode() : _signInToJoin(),
      ),
      const SizedBox(height: 24),
      if (isSignedIn)
        FilledButton.icon(
          onPressed: _loading ? null : _lookupCode,
          icon: _loading
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.search),
          label: const Text('Find Production'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        )
      else
        FilledButton(
          onPressed: _signInToJoin,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          child: const Text('Create account or sign in'),
        ),
      if (ref.watch(pendingJoinProvider) != null) ...[
        const SizedBox(height: 12),
        TextButton(
          onPressed: _loading ? null : _dismissInvite,
          child: const Text('Remove this invite'),
        ),
      ],
    ];
  }

  /// Parts this person already has here.
  List<String> get _myParts {
    final userId = SupabaseService.instance.currentUser?.id;
    return partsHeldBy(userId, _rosterMembers);
  }

  Iterable<CastMemberModel> get _rosterMembers => _roster.map(
    (row) => castMemberFromCloud(_foundProduction!['id'] as String, row),
  );

  bool get _alreadyMember {
    final userId = SupabaseService.instance.currentUser?.id;
    return userId != null &&
        (_foundProduction!['organizer_id'] == userId ||
            _roster.any((row) => row['user_id'] == userId));
  }

  /// Invitations nobody has claimed yet: the parts a joiner can take.
  List<Map<String, dynamic>> get _openRoles => [
    for (final row in _roster)
      if (row['is_claimed'] != true &&
          (row['character_name'] as String? ?? '').isNotEmpty)
        row,
  ];

  /// Step 2: confirm the production and pick a part.
  List<Widget> _buildConfirmStep(BuildContext context) {
    final theme = Theme.of(context);
    final openRoles = _openRoles;
    final alreadyMember = _alreadyMember;
    final myParts = _myParts;
    final hasNamedRoles = _roster.any(
      (row) => (row['character_name'] as String? ?? '').isNotEmpty,
    );

    return [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Icon(
                Icons.theater_comedy,
                size: 48,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(height: 12),
              Text(
                _foundProduction!['title'] as String? ?? 'Untitled',
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall,
              ),
              const SizedBox(height: 4),
              Text(
                alreadyMember
                    ? myParts.isEmpty
                          ? 'You\'re already in this production'
                          : 'You already play ${myParts.join(' and ')}'
                    : 'Production found!',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: Colors.green),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      if (!alreadyMember) ...[
        TextField(
          controller: _nameController,
          textCapitalization: TextCapitalization.words,
          autofillHints: const [AutofillHints.name],
          decoration: const InputDecoration(
            labelText: 'Your name',
            border: OutlineInputBorder(),
            hintText: 'How should others see you?',
          ),
        ),
        const SizedBox(height: 16),
      ],
      if (openRoles.isNotEmpty) ...[
        Text(
          alreadyMember ? 'Take another part:' : 'Pick your character:',
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Text(
          'Playing more than one? Tick them all.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        if (_invitedRows.length > 1) ...[
          Text(
            'There is more than one place for $_prefilledCharacter. Tick the '
            'one you were invited for.',
          ),
          const SizedBox(height: 8),
        ],
        for (final row in openRoles) _buildRoleOption(row),
        if (!alreadyMember)
          CheckboxListTile(
            value: _joinWithoutRole,
            title: const Text('Join without a character'),
            subtitle: const Text('You can be assigned one later'),
            onChanged: _loading
                ? null
                : (value) => setState(() {
                    _joinWithoutRole = value ?? false;
                    if (_joinWithoutRole) _selectedRoles.clear();
                    _error = null;
                  }),
          ),
      ] else if (!alreadyMember)
        Card(
          child: ListTile(
            leading: const Icon(Icons.info_outline),
            title: Text(
              hasNamedRoles
                  ? 'All the assigned roles are taken.'
                  : 'Your director hasn\'t assigned roles yet.',
            ),
            subtitle: const Text('Join now and pick yours in the production.'),
          ),
        ),
      const SizedBox(height: 16),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Semantics(
            liveRegion: true,
            child: Text(
              _error!,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        ),
      FilledButton.icon(
        onPressed: _loading ? null : _joinProduction,
        icon: _loading
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.group_add),
        label: Text(
          !alreadyMember
              ? 'Join Production'
              : _selectedRoles.isEmpty
              ? 'Open Production'
              : 'Take Part',
        ),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      ),
      const SizedBox(height: 12),
      TextButton(
        onPressed: _loading ? null : () => setState(_startOver),
        child: const Text('Try a different code'),
      ),
    ];
  }

  Widget _buildRoleOption(Map<String, dynamic> row) {
    final id = row['id'] as String;
    final character = row['character_name'] as String;
    final invitedRows = _invitedRows;
    final matches = invitedRows.contains(row);
    final invited = matches && invitedRows.length == 1;
    final understudy = _roleOf(row) == CastRole.understudy;
    return CheckboxListTile(
      value: _selectedRoles.contains(id),
      title: Text(character),
      subtitle: Text(
        [
          if (understudy) 'Understudy',
          if (invited)
            'You were invited for this role'
          else if (!understudy)
            matches ? 'Primary' : 'Open role',
        ].join('. '),
      ),
      secondary: invited
          ? Icon(Icons.star, color: Theme.of(context).colorScheme.primary)
          : null,
      onChanged: _loading
          ? null
          : (value) => setState(() {
              value == true
                  ? _selectedRoles.add(id)
                  : _selectedRoles.remove(id);
              _joinWithoutRole = false;
              _error = null;
            }),
    );
  }

  static CastRole _roleOf(Map<String, dynamic> row) =>
      CastRole.fromString(row['role'] as String? ?? 'actor');

  /// The open places the invite may mean. Links from before the role was
  /// included can match both the primary and the understudy.
  List<Map<String, dynamic>> get _invitedRows => [
    for (final row in _openRoles)
      if ((row['character_name'] as String).toUpperCase() ==
              _prefilledCharacter?.toUpperCase() &&
          (_prefilledRole == null || _roleOf(row) == _prefilledRole))
        row,
  ];

  Future<void> _lookupCode() async {
    final code = _codeController.text.trim().toUpperCase();
    if (!_isCode(code)) {
      setState(() => _error = 'Enter the 6-character code');
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final supa = SupabaseService.instance;
      final production = await supa.lookupByJoinCode(code);
      if (!mounted) return;

      if (production == null) {
        _consumePendingJoin(code);
        setState(() {
          _error =
              'No production has the code $code. Check it with your director '
              'and try again.';
          _loading = false;
        });
        return;
      }

      // Fetch cast members to show available characters. Pass the code:
      // the caller isn't a member yet, and the v3 RPC authorizes pre-join
      // roster reads by code knowledge only.
      final cast = await supa.fetchCastMembers(
        production['id'] as String,
        joinCode: code,
      );
      if (!mounted) return;

      _consumePendingJoin(code);
      setState(() {
        _foundProduction = production;
        _showRoster(cast);
        _loading = false;
      });
      // An invite that arrived while this one was loading.
      _checkPendingJoin();
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Join lookup failed',
        e,
        stack,
      );
      if (!mounted) return;
      setState(() {
        _error = '$e'.contains('Too many join-code attempts')
            ? 'Too many tries. Wait a few minutes, then try again.'
            : 'Couldn\'t look up that code. Check your connection and try '
                  'again.';
        _loading = false;
      });
    }
  }

  /// Show [cast], with the part the invite named already ticked when there is
  /// no doubt which one that is.
  void _showRoster(List<Map<String, dynamic>> cast) {
    _roster = cast;
    _selectedRoles.clear();
    _joinWithoutRole = false;
    final invited = _invitedRows;
    if (invited.length == 1) _selectedRoles.add(invited.single['id'] as String);
  }

  Future<void> _joinProduction() async {
    final alreadyMember = _alreadyMember;
    final name = _nameController.text.trim();
    if (!alreadyMember && name.isEmpty) {
      setState(
        () => _error = 'Enter your name so your cast knows who you are.',
      );
      return;
    }
    if (!alreadyMember &&
        _openRoles.isNotEmpty &&
        _selectedRoles.isEmpty &&
        !_joinWithoutRole) {
      setState(
        () => _error =
            'Pick your character, or choose "Join without a character".',
      );
      return;
    }

    if (!await _mayCloseOpenWork() || !mounted) return;

    setState(() {
      _loading = true;
      _error = null;
    });

    final dlog = DebugLogService.instance;
    final supa = SupabaseService.instance;
    final user = supa.currentUser;
    if (user == null) {
      // Session lapsed between render (isSignedIn gate) and the tap. Nothing
      // is lost: the code goes back to pending for after sign-in.
      setState(() => _loading = false);
      _keepInvite();
      openSignIn(context, ref);
      return;
    }

    try {
      final productionId = _foundProduction!['id'] as String;
      final code = _codeController.text.trim().toUpperCase();
      final joined = <CastMemberModel>[];
      final refused = <String>[];

      for (final row in _openRoles) {
        if (!_selectedRoles.contains(row['id'])) continue;
        try {
          await supa.claimInvitation(
            castMemberId: row['id'] as String,
            joinCode: code,
          );
          joined.add(
            castMemberFromCloud(productionId, row).copyWith(
              userId: user.id,
              displayName: row['display_name'] as String? ?? name,
              joinedAt: DateTime.now(),
            ),
          );
        } catch (error, stack) {
          dlog.logError(
            LogCategory.network,
            'Join: claiming a role failed',
            error,
            stack,
          );
          refused.add(row['character_name'] as String);
        }
      }
      if (!mounted) return;

      if (joined.isEmpty && refused.isNotEmpty) {
        // Someone may have taken the part since the list was loaded.
        final cast = await supa.fetchCastMembers(productionId, joinCode: code);
        if (!mounted) return;
        // The part may be ours all the same, and only the answer got lost.
        joined.addAll(
          cast
              .where(
                (row) =>
                    row['user_id'] == user.id &&
                    _selectedRoles.contains(row['id']),
              )
              .map((row) => castMemberFromCloud(productionId, row)),
        );
        if (joined.isNotEmpty) {
          await _openJoined(productionId, joined, refused);
          return;
        }
        final stillOpen = cast.any(
          (row) =>
              row['is_claimed'] != true && _selectedRoles.contains(row['id']),
        );
        setState(() {
          // The invite was for the place that is gone, not for another one with
          // the same character.
          if (!stillOpen) _prefilledCharacter = null;
          _showRoster(cast);
          _error = stillOpen
              ? 'Couldn\'t give you ${refused.join(' and ')}. Try again, or '
                    'ask your director.'
              : 'Someone else has taken ${refused.join(' and ')}. Pick '
                    'another part, or ask your director.';
          _loading = false;
        });
        return;
      }

      if (joined.isEmpty && !alreadyMember) {
        final row = await supa.selfJoinProduction(
          productionId: productionId,
          characterName: '',
          displayName: name,
          joinCode: code,
        );
        joined.add(
          CastMemberModel(
            id: row['id'] as String,
            productionId: productionId,
            userId: user.id,
            characterName: '',
            displayName: name,
            role: CastRole.primary,
            joinedAt: DateTime.now(),
          ),
        );
      }

      // The cast row now exists in the cloud. If the screen went away during
      // those calls `ref` is dead, so stop here rather than throwing — the next
      // sync pulls the production down.
      if (!mounted) {
        dlog.log(
          LogCategory.network,
          'Join: screen closed mid-join — cloud row created, local save '
          'deferred to the next sync',
        );
        return;
      }
      await _openJoined(productionId, joined, refused);
    } catch (e, stack) {
      dlog.logError(LogCategory.network, 'Join FAILED', e, stack);
      if (!mounted) return;
      setState(() {
        _error =
            'Couldn\'t join the production. Check your connection and try '
            'again.';
        _loading = false;
      });
    }
  }

  /// Save the joined production on this device and open it.
  Future<void> _openJoined(
    String productionId,
    List<CastMemberModel> joined,
    List<String> refused,
  ) async {
    final found = _foundProduction!;
    final supa = SupabaseService.instance;
    // Opening a production already on this device must not reset what the
    // device knows about it.
    final known = ref
        .read(productionsProvider)
        .where((p) => p.id == productionId)
        .firstOrNull;
    final production =
        known ??
        Production(
          id: productionId,
          title: found['title'] as String? ?? 'Untitled',
          organizerId: found['organizer_id'] as String? ?? '',
          createdAt:
              DateTime.tryParse(found['created_at'] as String? ?? '') ??
              DateTime.now(),
          status: ProductionStatus.draft,
          joinCode: found['join_code'] as String?,
          locale: found['locale'] as String? ?? 'en-US',
        );
    if (known == null) {
      await ref.read(productionsProvider.notifier).add(production);
      if (!mounted) return;
    }

    // Members see the whole roster, with names. Prefer it to what we pieced
    // together: it also has the parts this person already held.
    var members = joined;
    try {
      final rows = await supa.fetchCastMembers(productionId);
      members = [
        for (final row in rows) castMemberFromCloud(productionId, row),
      ];
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Join: roster refresh failed, keeping the claimed rows',
        error,
        stack,
      );
    }
    if (!mounted) return;
    final cast = ref.read(castMembersProvider.notifier);
    // Load first: the notifier may still hold another production's cast.
    await cast.loadForProduction(productionId);
    for (final member in members) {
      if (!mounted) return;
      await cast.save(member);
    }
    if (!mounted) return;
    AnalyticsService.instance.logProductionJoined();

    // Sync organizer's voice preset (from production row or lookup data)
    final voicePreset = found['voice_preset'] as String?;
    if (voicePreset != null) {
      await VoiceConfigService.instance.setPreset(productionId, voicePreset);
      if (!mounted) return;
    }

    // The organizer's own copy may hold edits the cloud does not have yet.
    final saved = production.organizerId == supa.currentUser?.id
        ? await loadSavedScript(ref, production)
        : null;
    if (!mounted) return;
    // With nothing saved this also clears the script of whichever production
    // was open before.
    final reopened = ref.read(currentProductionProvider)?.id == productionId;
    setCurrentProduction(ref, production, script: saved);
    if (reopened) {
      ref.read(recordingSyncRequestsProvider.notifier).state++;
      if (saved != null) {
        unawaited(ref.read(scriptSaverProvider).reopened(productionId));
      }
    }
    ref.read(selectedSceneProvider.notifier).state = null;
    ref.read(rehearsalCharacterProvider.notifier).state = null;
    // The hub says so if there is no script yet, or if this fails.
    if (saved == null) await pullCloudScript(ref, production);
    if (!mounted) return;

    // Navigate to production hub, with Home below it so Back has somewhere to
    // go. Clear _loading first so the screen isn't still holding the back
    // gesture as the router swaps it out.
    setState(() => _loading = false);
    final messenger = ScaffoldMessenger.of(context);
    GoRouter.of(context)
      ..go('/')
      ..push('/production');
    // A part whose claim failed may be ours after all: see the roster.
    final mine = partsHeldBy(supa.currentUser?.id, members);
    final missing = refused.where((part) => !mine.contains(part));
    if (missing.isNotEmpty) {
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'You\'re in, but ${missing.join(' and ')} couldn\'t be added. Ask '
            'your director.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }
}
