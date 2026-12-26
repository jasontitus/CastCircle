import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';

import '../../core/invite_text.dart';
import '../../core/responsive.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/cast_member_model.dart';
import '../../data/models/script_models.dart';
import '../../data/services/contact_picker_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../providers/production_providers.dart';
import '../../core/toast.dart';
import 'invite_text.dart';
import 'share_production.dart';

/// Bulk cast setup: single scrollable form for assigning actors to characters.
/// Fill in as many or as few as you want, then save.
class BulkCastSetupScreen extends ConsumerStatefulWidget {
  const BulkCastSetupScreen({super.key});

  @override
  ConsumerState<BulkCastSetupScreen> createState() =>
      _BulkCastSetupScreenState();
}

class _BulkCastSetupScreenState extends ConsumerState<BulkCastSetupScreen> {
  final Map<String, TextEditingController> _nameControllers = {};
  final Map<String, TextEditingController> _contactControllers = {};

  bool _saving = false;

  @override
  void dispose() {
    _filledTick.dispose();
    for (final c in _nameControllers.values) {
      c.dispose();
    }
    for (final c in _contactControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _nameFor(String charName) {
    return _nameControllers.putIfAbsent(
      charName,
      () => TextEditingController(),
    );
  }

  TextEditingController _contactFor(String charName) {
    return _contactControllers.putIfAbsent(
      charName,
      () => TextEditingController(),
    );
  }

  /// Characters without a primary actor. A name saved earlier belongs to a
  /// character that has left this list, so it is not saved again.
  List<ScriptCharacter> get _openCharacters {
    final taken = {
      for (final m in ref.read(castMembersProvider))
        if (m.role == CastRole.primary) m.characterName,
    };
    return [
      for (final char
          in ref.read(currentScriptProvider)?.characters ??
              const <ScriptCharacter>[])
        if (!taken.contains(char.name)) char,
    ];
  }

  int get _filledCount => _openCharacters
      .where((c) => _nameFor(c.name).text.trim().isNotEmpty)
      .length;

  /// Rebuild scope for keystrokes: only the summary bar and Save buttons
  /// depend on the name texts, so typing bumps this notifier instead of
  /// setState on the screen root (which re-filtered the whole cast and
  /// re-laid-out every character card per keystroke).
  final ValueNotifier<int> _filledTick = ValueNotifier(0);

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);
    ref.watch(castMembersProvider);
    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Set Up Cast')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    final unassigned = _openCharacters;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Set Up Cast'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.canPop() ? context.pop() : context.go('/'),
        ),
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: _filledTick,
            builder: (context, _, __) =>
                unassigned.every((c) => _nameFor(c.name).text.trim().isEmpty)
                ? const SizedBox.shrink()
                : TextButton.icon(
                    onPressed: _saving ? null : _saveAndShowInvites,
                    icon: const Icon(Icons.check),
                    label: const Text('Save'),
                  ),
          ),
        ],
      ),
      body: unassigned.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    size: 64,
                    color: Colors.green.withValues(alpha: 0.5),
                  ),
                  const SizedBox(height: 16),
                  const Text('All characters have actors assigned!'),
                ],
              ),
            )
          : ContentConstraint(
              maxWidth: 720,
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
                itemCount: unassigned.length + 1, // +1 for header
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        'Fill in as many as you like, then save.',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(
                            context,
                          ).colorScheme.onSurface.withValues(alpha: 0.6),
                        ),
                      ),
                    );
                  }
                  final char = unassigned[index - 1];
                  final color = AppTheme.colorForCharacter(char.colorIndex);
                  return _buildCharacterCard(char, color);
                },
              ),
            ),
      bottomNavigationBar: unassigned.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    ValueListenableBuilder<int>(
                      valueListenable: _filledTick,
                      builder: (context, _, __) => Text(
                        '$_filledCount of ${unassigned.length} filled in',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      onPressed: _saving ? null : _saveAndShowInvites,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save),
                      label: const Text('Save'),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildCharacterCard(ScriptCharacter char, Color color) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: color,
                  radius: 14,
                  child: Text(
                    char.name.isEmpty ? '?' : char.name[0],
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${char.name}  (${char.lineCount} lines)',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _nameFor(char.name),
              decoration: InputDecoration(
                labelText: 'Actor name',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: IconButton(
                  icon: const Icon(Icons.person_add, size: 20),
                  tooltip: 'Pick from contacts',
                  onPressed: () => _pickContact(char.name),
                ),
              ),
              textInputAction: TextInputAction.next,
              onChanged: (_) => _filledTick.value++,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _contactFor(char.name),
              decoration: const InputDecoration(
                labelText: 'Phone or email (for invite)',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              // The phone keypad has no letters, so an address could not be
              // typed. This one has digits as well.
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickContact(String charName) async {
    try {
      final contact = await ContactPickerService.instance.pickContact();
      if (!mounted || contact == null) return;

      final name = _nameFor(charName);
      final phoneOrEmail = _contactFor(charName);
      phoneOrEmail.text = contact.phoneOrEmail(
        name: name.text,
        contact: phoneOrEmail.text,
      );
      name.text = contact.displayName;
      setState(() {});
    } catch (_, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Contact picker failed',
        null,
        stack,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(contactPickerFailedMessage);
    }
  }

  /// Characters whose cloud invitation remains in the durable retry outbox.
  /// These survive restarts and retry automatically after connectivity.
  final List<String> _failedCloudInvites = [];

  Future<List<CastMemberModel>> _saveCastAssignments() async {
    final production = ref.read(currentProductionProvider);
    if (production == null) return const [];
    final notifier = ref.read(castMembersProvider.notifier);
    _failedCloudInvites.clear();

    final localMembers = <CastMemberModel>[];
    for (final char in _openCharacters) {
      final name = _nameFor(char.name).text.trim();
      if (name.isEmpty) continue;
      final contact = _contactFor(char.name).text.trim();
      localMembers.add(
        CastMemberModel(
          id: const Uuid().v4(),
          productionId: production.id,
          characterName: char.name,
          displayName: name,
          contactInfo: contact.isEmpty ? null : contact,
          role: CastRole.primary,
          invitedAt: DateTime.now(),
        ),
      );
    }

    if (isOnThisDeviceOnly(production)) {
      // The server has never heard of it. Sharing sends the invitations.
      for (final member in localMembers) {
        await notifier.save(member);
      }
      return localMembers;
    }

    // One transaction persists local members and stable-id retry owners. The
    // app-scoped pending-invitation notifier performs bounded cloud retries on
    // startup and connectivity, so this screen never races a second sender.
    await notifier.savePendingInvitations(localMembers);
    // Saving has started sending them. Say "still sending" only when that did
    // not work out.
    if (!ref.read(productionCloudCreationProvider).containsKey(production.id)) {
      await ref
          .read(pendingCastInvitationProvider.notifier)
          .retryAll()
          .timeout(const Duration(seconds: 10), onTimeout: () {});
    }
    final pending = await notifier.pendingInvitations();
    _failedCloudInvites.addAll(
      pending.map((invitation) => invitation.characterName),
    );
    return localMembers;
  }

  Future<void> _saveAndShowInvites() async {
    FocusScope.of(context).unfocus();
    final saved = _filledCount;
    if (saved == 0) {
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text('No actors to save (fill in at least one name)'),
        ),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final actors = await _saveCastAssignments();
      if (!mounted) return;
      final production = ref.read(currentProductionProvider);
      if (production != null && isOnThisDeviceOnly(production)) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              'Your cast is saved. To invite them, share this production '
              'from Cast & Roles.',
            ),
            duration: Duration(seconds: 6),
          ),
        );
        return;
      }
      if (ref
          .read(productionCloudCreationProvider)
          .containsKey(production?.id)) {
        // Until the server knows the production, its code opens nothing.
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              'Your cast is saved. This production isn\'t online yet. Once it '
              'is, invite them from Cast & Roles.',
            ),
            duration: Duration(seconds: 6),
          ),
        );
        return;
      }
      if (_failedCloudInvites.isNotEmpty) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: Text(
              SupabaseService.instance.isSignedIn
                  ? 'Your cast is saved. Still sending invitations for '
                        '${_failedCloudInvites.join(', ')}. This finishes by '
                        'itself when you\'re online.'
                  : 'Your cast is saved. Sign in to send the invitations for '
                        '${_failedCloudInvites.join(', ')}.',
            ),
            duration: const Duration(seconds: 8),
          ),
        );
      } else {
        ScaffoldMessenger.of(
          context,
        ).showAutoToast(const SnackBar(content: Text('Your cast is saved')));
      }
      _showInviteLinksSheet(actors);
    } catch (_, stack) {
      if (!mounted) return;
      DebugLogService.instance.logError(
        LogCategory.general,
        'Bulk cast save failed',
        null,
        stack,
      );
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(content: Text('Actors could not be saved. Try again.')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showInviteLinksSheet(List<CastMemberModel> actors) {
    final production = ref.read(currentProductionProvider);
    final joinCode = production?.joinCode ?? '';
    final title = production?.title ?? 'a production';
    if (joinCode.isEmpty) {
      // Every link would be castcircle://join?code= — rejected by the join
      // screen. Better no sheet than a sheet of dead links.
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text(
            'This production isn\'t online yet, so nobody can join. Try '
            'again in a moment.',
          ),
          duration: Duration(seconds: 6),
        ),
      );
      return;
    }

    if (actors.isEmpty) return;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.5,
        minChildSize: 0.3,
        maxChildSize: 0.85,
        expand: false,
        builder: (ctx, scrollController) => Column(
          children: [
            Container(
              margin: const EdgeInsets.symmetric(vertical: 8),
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey[600],
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Send Invites',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      context.pop(); // back to cast manager
                    },
                    child: const Text('Done'),
                  ),
                ],
              ),
            ),
            const Divider(),
            Expanded(
              child: ListView.builder(
                controller: scrollController,
                itemCount: actors.length,
                itemBuilder: (context, index) {
                  final charName = actors[index].characterName;
                  final actorName = actors[index].displayName;
                  final text = InviteText.forCharacter(
                    productionTitle: title,
                    joinCode: joinCode,
                    characterName: charName,
                    actorName: actorName,
                    role: CastRole.primary,
                  );

                  return ListTile(
                    title: Text(actorName),
                    subtitle: Text('as $charName'),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.copy, size: 20),
                          tooltip: 'Copy invite',
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: text));
                            ScaffoldMessenger.of(context).showAutoToast(
                              SnackBar(
                                content: Text('Invite for $actorName copied'),
                                duration: const Duration(seconds: 1),
                              ),
                            );
                          },
                        ),
                        Builder(
                          builder: (btnContext) => IconButton(
                            icon: const Icon(Icons.share, size: 20),
                            tooltip: 'Share invite',
                            onPressed: () {
                              final box =
                                  btnContext.findRenderObject() as RenderBox?;
                              final origin = box != null
                                  ? box.localToGlobal(Offset.zero) & box.size
                                  : null;
                              Share.share(
                                text,
                                subject: 'CastCircle: $charName',
                                sharePositionOrigin: origin,
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
