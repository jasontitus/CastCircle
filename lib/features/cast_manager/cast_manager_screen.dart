import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';

import '../../core/invite_text.dart';
import '../../core/responsive.dart';
import '../../core/share_origin.dart';
import '../../core/theme/app_theme.dart';
import '../../data/database/app_database.dart' show PendingCastInvitationRow;
import '../../data/models/cast_member_model.dart';
import '../../data/models/production_models.dart';
import '../../data/models/script_models.dart';
import '../../data/models/script_sync_models.dart' show ServerTooOldException;
import '../../data/models/voice_preset.dart';
import '../../data/services/contact_picker_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/voice_config_service.dart';
import '../../providers/production_providers.dart';
import '../../core/toast.dart';
import '../auth/auth_screen.dart' show openSignIn;
import '../home/home_screen.dart' show isOwnProduction;
import 'cloud_cast.dart';
import 'invite_text.dart';
import '../script_editor/script_edit.dart' show canEditScriptProvider;
import 'share_production.dart';

class CastManagerScreen extends ConsumerStatefulWidget {
  const CastManagerScreen({super.key});

  @override
  ConsumerState<CastManagerScreen> createState() => _CastManagerScreenState();
}

class _CastManagerScreenState extends ConsumerState<CastManagerScreen> {
  // assignVoicesFromScript memo: a full script walk + graph coloring whose
  // inputs change rarely, but the screen rebuilds on every cast/recording
  // change.
  Map<String, String>? _assignmentCache;
  Object? _assignmentKey;

  // linesByChar depends only on the script, but this screen rebuilds on
  // every castMembers/recordings sync — a background recording arriving
  // re-walked a multi-thousand-line script for nothing.
  Map<String, List<ScriptLine>>? _linesByCharCache;
  List<ScriptLine>? _linesByCharKey;

  Map<String, List<ScriptLine>> _memoLinesByChar(ParsedScript script) {
    if (_linesByCharCache != null && identical(_linesByCharKey, script.lines)) {
      return _linesByCharCache!;
    }
    // Mirrors isForCharacter: character match OR multiCharacters membership.
    final linesByChar = <String, List<ScriptLine>>{};
    for (final l in script.lines) {
      if (l.lineType != LineType.dialogue) continue;
      if (l.character.isNotEmpty) (linesByChar[l.character] ??= []).add(l);
      for (final c in l.multiCharacters) {
        if (c != l.character) (linesByChar[c] ??= []).add(l);
      }
    }
    _linesByCharKey = script.lines;
    return _linesByCharCache = linesByChar;
  }

  Map<String, String> _memoAssignment(ParsedScript script) {
    final key = Object.hash(
      identityHashCode(script),
      _currentPreset,
      _genderOverrides.toString(),
    );
    if (_assignmentCache != null && _assignmentKey == key) {
      return _assignmentCache!;
    }
    _assignmentKey = key;
    return _assignmentCache = VoiceConfigService.assignVoicesFromScript(
      lines: script.lines,
      characters: script.characters,
      femaleVoices: _currentPreset.femaleVoices,
      maleVoices: _currentPreset.maleVoices,
      genderOverrides: _genderOverrides,
    );
  }

  final _voiceConfig = VoiceConfigService.instance;
  VoicePreset _currentPreset = VoicePresets.modernAmerican;
  Map<String, CharacterVoiceConfig> _voiceOverrides = {};
  Map<String, CharacterGender> _genderOverrides = {};
  bool _castSyncing = false;
  bool _castSyncFailed = false;
  int _castSyncGeneration = 0;
  bool _voiceConfigCorrupt = false;
  bool _changingCode = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final production = ref.read(currentProductionProvider);
      if (production != null) {
        ref.read(castMembersProvider.notifier).loadForProduction(production.id);
        _loadVoiceConfig(production.id);
        _syncCastFromCloud(
          production.id,
          cloudBacked: !isOnThisDeviceOnly(production),
        );
      }
    });
  }

  /// Sync cast member statuses from Supabase so we see who has joined.
  Future<void> _syncCastFromCloud(
    String productionId, {
    required bool cloudBacked,
  }) async {
    final supa = SupabaseService.instance;
    if (!mounted || !cloudBacked) return;
    if (!supa.isSignedIn) {
      setState(() {
        _castSyncFailed = true;
        _castSyncing = false;
      });
      return;
    }

    unawaited(
      refreshJoinCode(
        ProviderScope.containerOf(context, listen: false),
        productionId,
      ),
    );
    final generation = ++_castSyncGeneration;
    setState(() => _castSyncing = true);

    try {
      final notifier = ref.read(castMembersProvider.notifier);
      final repository = ref.read(productionRepositoryProvider);
      Future<Set<String>> unsent() async => {
        for (final row in await repository.getPendingCastInvitations(
          productionId: productionId,
        ))
          row.localMemberId,
      };
      // Only what was here before asking: a row added meanwhile is not in the
      // answer either.
      final known = await repository.getCastMembers(productionId);
      final cloudMembers = await supa.fetchCastMembers(productionId);
      if (!mounted || generation != _castSyncGeneration) return;
      final cloudIds = <String>{};
      final cloudPlaces = <(String, CastRole)>{};

      for (final cm in cloudMembers) {
        final member = castMemberFromCloud(productionId, cm);
        cloudIds.add(member.id);
        cloudPlaces.add((member.characterName, member.role));
        await notifier.save(member);
        if (!mounted || generation != _castSyncGeneration) return;
      }

      // The roster is complete, so whoever had joined and is missing has left,
      // deleted their account or was removed. An invitation that is missing may
      // never have been sent (build 168 did not queue them): it stays, for the
      // organizer to send or remove, unless its place has been given away.
      final waiting = await unsent();
      for (final member in known) {
        if (cloudIds.contains(member.id) || waiting.contains(member.id)) {
          continue;
        }
        if (!member.hasJoined &&
            !cloudPlaces.contains((member.characterName, member.role))) {
          continue;
        }
        if (!mounted || generation != _castSyncGeneration) return;
        await notifier.remove(member.id);
      }
      if (!mounted || generation != _castSyncGeneration) return;

      setState(() => _castSyncFailed = false);
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Cast cloud sync failed productionId=$productionId',
        error,
        stack,
      );
      if (!mounted || generation != _castSyncGeneration) return;
      setState(() => _castSyncFailed = true);
    } finally {
      if (mounted && generation == _castSyncGeneration) {
        setState(() => _castSyncing = false);
      }
    }
  }

  Future<void> _loadVoiceConfig(String productionId) async {
    try {
      final preset = await _voiceConfig.getPreset(productionId);
      final overrides = await _voiceConfig.getOverrides(productionId);
      final genders = await _voiceConfig.getGenders(productionId);
      if (!mounted) return;
      setState(() {
        _currentPreset = preset;
        _voiceOverrides = overrides;
        _genderOverrides = genders;
        _voiceConfigCorrupt = false;
      });
    } on VoiceOverridesCorruptException {
      if (!mounted) return;
      setState(() => _voiceConfigCorrupt = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);
    final production = ref.watch(currentProductionProvider);
    final castMembers = ref.watch(castMembersProvider);
    final recordings = ref.watch(recordingsProvider);
    final pendingInvitations = ref.watch(pendingCastInvitationProvider);
    final cloudCreations = ref.watch(productionCloudCreationProvider);
    // Invitations made before the production reached the server were refused
    // there. Send them as soon as it exists.
    ref.listen(productionCloudCreationProvider, (previous, next) {
      if (production == null) return;
      if ((previous?.containsKey(production.id) ?? false) &&
          !next.containsKey(production.id)) {
        ref.read(pendingCastInvitationProvider.notifier).retryAll();
      }
    });

    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Cast Manager')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    final canManage = production != null && isOwnProduction(production);
    final deviceOnly = production != null && isOnThisDeviceOnly(production);
    final cloudCreation = cloudCreations[production?.id];
    // Until the server knows the production, its code opens nothing.
    final joinCode = deviceOnly || cloudCreation != null
        ? null
        : production?.joinCode;
    final pendingForProduction = production == null
        ? const <PendingCastInvitationRow>[]
        : pendingInvitations
              .where((row) => row.productionId == production.id)
              .toList();
    final failedInvitationCount = pendingForProduction
        .where((row) => row.lastError != null)
        .length;
    // Parts, not people: one person may play several.
    final joinedParts = {
      for (final m in castMembers)
        if (m.hasJoined && m.role == CastRole.primary) m.characterName,
    };
    final joinedCount = script.characters
        .where((char) => joinedParts.contains(char.name))
        .length;

    // Adjacency-aware voice assignment — memoized on its actual inputs
    // (script identity, preset, overrides): the full script walk + coloring
    // used to rerun on every castMembers/recordings rebuild that can't
    // change the assignment. Gender overrides included so the voice shown
    // here matches what rehearsal actually plays.
    final autoAssignment = _memoAssignment(script);
    final totalRecordedLines = recordings.length;
    final totalLines = script.lines
        .where((l) => l.lineType == LineType.dialogue)
        .length;
    final progressPct = totalLines > 0
        ? (totalRecordedLines / totalLines * 100).round()
        : 0;

    // Per-build indexes: the card builder used to do a linear scan over
    // castMembers (primaryFor/understudyFor) and a full-script
    // linesForCharacter walk PER CARD — O(chars × members + chars × lines)
    // per rebuild, and this screen rebuilds on every cast/recording change.
    final primaryByChar = <String, CastMemberModel>{};
    final understudyByChar = <String, CastMemberModel>{};
    for (final m in castMembers) {
      if (m.role == CastRole.primary) {
        primaryByChar.putIfAbsent(m.characterName, () => m);
      } else if (m.role == CastRole.understudy) {
        understudyByChar.putIfAbsent(m.characterName, () => m);
      }
    }
    final linesByChar = _memoLinesByChar(script);

    // Everyone no card below shows: no part yet, a part that has left the
    // script, or a second actor for the same place.
    final shown = {
      for (final char in script.characters) ...[
        primaryByChar[char.name]?.id,
        understudyByChar[char.name]?.id,
      ],
    };
    final cast = {
      for (final m in castMembers)
        if (m.characterName.isNotEmpty) ?m.userId,
    };
    final others = [
      for (final m in castMembers)
        if (m.role != CastRole.organizer &&
            !shown.contains(m.id) &&
            // The entry left from joining, before they got their part.
            !(m.characterName.isEmpty && cast.contains(m.userId)))
          m,
    ];

    // Check if any characters still need actors assigned
    final unassignedCount = script.characters
        .where((char) => !primaryByChar.containsKey(char.name))
        .length;

    // Scrolls with the list: pinned, these filled a small or sideways screen.
    final header = Column(
      children: [
        if (_castSyncing && !_castSyncFailed) const LinearProgressIndicator(),
        if (_castSyncFailed)
          MaterialBanner(
            content: const Text(
              'This cast list may be out of date. The latest one couldn\'t '
              'be loaded.',
            ),
            actions: [
              TextButton(
                onPressed: _castSyncing || production == null
                    ? null
                    : () async {
                        await _syncCastFromCloud(
                          production.id,
                          cloudBacked: !isOnThisDeviceOnly(production),
                        );
                      },
                child: Text(_castSyncing ? 'Retrying…' : 'Retry'),
              ),
            ],
          ),
        if (pendingForProduction.isNotEmpty)
          MaterialBanner(
            content: Text(
              failedInvitationCount == 0
                  ? 'Invitations waiting to be sent: '
                        '${pendingForProduction.length}.'
                  : 'Invitations not sent yet: '
                        '$failedInvitationCount. They will be tried again '
                        'when you\'re online.',
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  await ref
                      .read(pendingCastInvitationProvider.notifier)
                      .retryAll();
                },
                child: const Text('Retry'),
              ),
            ],
          ),
        if (_voiceConfigCorrupt)
          MaterialBanner(
            content: const Text(
              'Your saved voice choices couldn\'t be read, so voices can\'t '
              'be changed right now. Nothing has been lost.',
            ),
            actions: [
              TextButton(
                onPressed: production == null
                    ? null
                    : () async {
                        await _loadVoiceConfig(production.id);
                      },
                child: const Text('Retry'),
              ),
            ],
          ),
        if (production != null && canShareWithCast(production))
          _buildShareBanner(context, production),
        if (cloudCreation != null)
          MaterialBanner(
            content: Text(
              cloudCreation.status == 'failed'
                  ? 'This production isn\'t online yet, so nobody can join. '
                        'Check your connection and try again.'
                  : 'Putting this production online. You can invite people '
                        'once it\'s done.',
            ),
            actions: [
              TextButton(
                onPressed: () => ref
                    .read(productionCloudCreationProvider.notifier)
                    .retry(cloudCreation.productionId),
                child: const Text('Retry'),
              ),
            ],
          ),
        // -- Join code banner --
        if (joinCode != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Theme.of(context).colorScheme.primaryContainer,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Join Code',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(
                            context,
                          ).colorScheme.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        joinCode,
                        style: Theme.of(context).textTheme.headlineMedium
                            ?.copyWith(
                              fontWeight: FontWeight.bold,
                              letterSpacing: 4,
                              color: Theme.of(
                                context,
                              ).colorScheme.onPrimaryContainer,
                            ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.copy),
                  tooltip: 'Copy code',
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: joinCode));
                    ScaffoldMessenger.of(context).showAutoToast(
                      const SnackBar(
                        content: Text('Join code copied'),
                        duration: Duration(seconds: 1),
                      ),
                    );
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.share),
                  tooltip: 'Share code',
                  onPressed: () => _shareJoinCode(joinCode),
                ),
                if (canManage)
                  IconButton(
                    icon: const Icon(Icons.autorenew),
                    tooltip: 'Change code',
                    onPressed: _changingCode
                        ? null
                        : () => _changeJoinCode(production),
                  ),
              ],
            ),
          ),
        // -- Bulk setup banner --
        if (canManage && unassignedCount > 0)
          InkWell(
            onTap: () => context.push('/cast-setup'),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              color: Theme.of(context).colorScheme.tertiaryContainer,
              child: Row(
                children: [
                  Icon(
                    Icons.group_add,
                    color: Theme.of(context).colorScheme.onTertiaryContainer,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '$unassignedCount characters need actors — Set up cast',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(
                          context,
                        ).colorScheme.onTertiaryContainer,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.arrow_forward_ios,
                    size: 14,
                    color: Theme.of(
                      context,
                    ).colorScheme.onTertiaryContainer.withValues(alpha: 0.5),
                  ),
                ],
              ),
            ),
          ),
        // -- Summary bar --
        Container(
          padding: const EdgeInsets.all(16),
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: Column(
            children: [
              Row(
                children: [
                  Icon(
                    Icons.people,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '$joinedCount of ${script.characters.length} parts joined'
                      ' · $totalRecordedLines/$totalLines lines recorded ($progressPct%)',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              if (totalLines > 0) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: totalRecordedLines / totalLines,
                  backgroundColor: Theme.of(
                    context,
                  ).colorScheme.primary.withValues(alpha: 0.1),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
      ],
    );

    return Scaffold(
      appBar: AppBar(
        title: const Text('Cast & Roles'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.canPop() ? context.pop() : context.go('/'),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.record_voice_over),
            tooltip: 'Voice settings',
            onPressed: () => context.push('/voice-config'),
          ),
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: 'Share cast list',
            onPressed: () => _shareCastList(script, castMembers),
          ),
        ],
      ),
      body: ListView.builder(
        padding: const EdgeInsets.only(bottom: 16),
        itemCount: script.characters.length + 2,
        itemBuilder: (context, index) {
          if (index == 0) return header;
          // First, because the organizer has something to do here.
          if (index == 1) {
            return others.isEmpty
                ? const SizedBox.shrink()
                : _buildOthers(context, others, script, canManage: canManage);
          }
          final char = script.characters[index - 2];
          final color = AppTheme.colorForCharacter(char.colorIndex);
          final primary = primaryByChar[char.name];
          final understudy = understudyByChar[char.name];

          // Recording progress for this character
          final charLines = linesByChar[char.name] ?? const [];
          final recordedCount = charLines
              .where((l) => recordings.containsKey(l.id))
              .length;
          final recordProgress = charLines.isEmpty
              ? 0.0
              : recordedCount / charLines.length;

          return ContentConstraint(
            maxWidth: 720,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: _buildCharacterCard(
                context,
                char,
                primary,
                understudy,
                color,
                recordProgress,
                recordedCount,
                charLines.length,
                autoAssignment,
                canManage: canManage,
                canInvite: canManage && joinCode != null,
              ),
            ),
          );
        },
      ),
    );
  }

  /// Cast members without a place of their own in the list of characters.
  Widget _buildOthers(
    BuildContext context,
    List<CastMemberModel> others,
    ParsedScript script, {
    required bool canManage,
  }) {
    final theme = Theme.of(context);
    final names = {for (final char in script.characters) char.name};
    return ContentConstraint(
      maxWidth: 720,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Other members', style: theme.textTheme.titleMedium),
                for (final member in others) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(_nameOf(member)),
                                _statusBadge(member),
                              ],
                            ),
                            Text(
                              _placeOf(member, names),
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      if (canManage)
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          tooltip: 'Remove ${_nameOf(member)}',
                          onPressed: () => _confirmUnassign(member),
                        ),
                    ],
                  ),
                  if (canManage && !names.contains(member.characterName))
                    OutlinedButton.icon(
                      onPressed: () => _givePart(member),
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('Give a part'),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _placeOf(CastMemberModel member, Set<String> names) {
    final part = member.characterName;
    if (part.isEmpty) return 'No part yet';
    if (!names.contains(part)) return '$part is no longer in the script';
    return member.role == CastRole.understudy
        ? 'Also understudies $part'
        : 'Also plays $part';
  }

  /// Give [member] a character whose place is still free.
  Future<void> _givePart(CastMemberModel member) async {
    final production = ref.read(currentProductionProvider);
    final script = ref.read(currentScriptProvider);
    if (production == null || script == null) return;
    final taken = {
      for (final m in ref.read(castMembersProvider))
        if (m.role == member.role) m.characterName,
    };
    final free = [
      for (final char in script.characters)
        if (!taken.contains(char.name)) char.name,
    ];
    final messenger = ScaffoldMessenger.of(context);
    if (free.isEmpty) {
      messenger.showAutoToast(
        const SnackBar(
          content: Text(
            'Every part is taken. Remove someone from a part first.',
          ),
        ),
      );
      return;
    }
    final cast = ref.read(castMembersProvider.notifier);
    final invitations = ref.read(pendingCastInvitationProvider.notifier);
    final repository = ref.read(productionRepositoryProvider);
    final who = _nameOf(member);
    final part = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('Which part does $who play?'),
        children: [
          for (final name in free)
            SimpleDialogOption(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              onPressed: () => Navigator.pop(context, name),
              child: Text(name),
            ),
        ],
      ),
    );
    if (part == null) return;
    try {
      var current = member;
      if (!isOnThisDeviceOnly(production)) {
        if (invitations.isPending(member.id)) {
          // The server does not know them yet.
          await invitations.retry(member.id);
          if (invitations.isPending(member.id)) {
            throw StateError('The invitation could not be sent');
          }
          current = (await repository.getCastMembers(
            production.id,
          )).firstWhere((m) => m.id == member.id);
        }
        await SupabaseService.instance.renameCastCharacter(
          castMemberId: member.id,
          characterName: part,
        );
      }
      await cast.save(current.copyWith(characterName: part));
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Giving a cast member a part failed',
        error,
        stack,
      );
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'Couldn\'t give $who the part. Check your connection and try '
            'again.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  Widget _buildCharacterCard(
    BuildContext context,
    ScriptCharacter char,
    CastMemberModel? primary,
    CastMemberModel? understudy,
    Color color,
    double recordProgress,
    int recordedCount,
    int totalLines,
    Map<String, String> autoAssignment, {
    required bool canManage,
    required bool canInvite,
  }) {
    final override = _voiceOverrides[char.name];
    final presetVoice = autoAssignment[char.name] ?? 'af_heart';
    final activeVoice = override?.voiceId ?? presetVoice;
    final activeSpeed = override?.speed ?? _currentPreset.defaultSpeed;
    final voiceLabel = VoicePresets.voiceLabels[activeVoice] ?? activeVoice;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Character header
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: color,
                  radius: 20,
                  child: Text(
                    char.name.isEmpty ? '?' : char.name[0],
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        char.name,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      Text(
                        '${char.lineCount} lines',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                // Gender toggle
                IconButton(
                  icon: Icon(
                    _genderIcon(char.gender),
                    color: _genderColor(char.gender),
                    size: 22,
                  ),
                  tooltip: '${_genderLabel(char.gender)} voice, tap to change',
                  onPressed: () => _toggleGender(char),
                ),
                if (canInvite)
                  IconButton(
                    icon: const Icon(Icons.person_add_outlined),
                    tooltip: 'Invite actor to play ${char.name}',
                    // The place that is still free, the primary first.
                    onPressed: () => _inviteActor(
                      char.name,
                      role:
                          primary?.hasJoined == true &&
                              understudy != null &&
                              !understudy.hasJoined
                          ? CastRole.understudy
                          : CastRole.primary,
                    ),
                  ),
              ],
            ),
            // Voice config row
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(
                  width: 80,
                  child: Text(
                    'Voice',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.grey[400]),
                  ),
                ),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _voiceConfigCorrupt
                        ? null
                        : () => _showVoiceSheet(char, activeVoice, activeSpeed),
                    icon: const Icon(Icons.record_voice_over, size: 16),
                    label: Text(
                      '$voiceLabel  ${activeSpeed.toStringAsFixed(1)}x',
                      overflow: TextOverflow.ellipsis,
                    ),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(64, 48),
                      textStyle: const TextStyle(fontSize: 12),
                      foregroundColor: override != null
                          ? Theme.of(context).colorScheme.primary
                          : null,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // Primary assignment
            _buildRoleRow(
              context,
              label: 'Primary',
              member: primary,
              color: color,
              canManage: canManage,
              canInvite: canInvite,
              onAssign: () => _assignRole(char.name, CastRole.primary),
            ),
            const SizedBox(height: 8),
            // Understudy assignment
            _buildRoleRow(
              context,
              label: 'Understudy',
              member: understudy,
              color: color,
              canManage: canManage,
              canInvite: canInvite,
              onAssign: () => _assignRole(char.name, CastRole.understudy),
            ),
            // Recording progress
            if (totalLines > 0) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: LinearProgressIndicator(
                      value: recordProgress,
                      backgroundColor: color.withValues(alpha: 0.1),
                      color: color,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$recordedCount/$totalLines',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.mic, size: 14, color: Colors.grey[400]),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildRoleRow(
    BuildContext context, {
    required String label,
    required CastMemberModel? member,
    required Color color,
    required bool canManage,
    required bool canInvite,
    required VoidCallback onAssign,
  }) {
    final otherParts = member == null ? const <String>[] : _otherParts(member);
    return Row(
      children: [
        SizedBox(
          width: 80,
          child: Text(
            label,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: Colors.grey[400]),
          ),
        ),
        if (member != null) ...[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: color.withValues(alpha: 0.3)),
                  ),
                  child: Wrap(
                    spacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        _nameOf(member),
                        style: TextStyle(color: color, fontSize: 13),
                      ),
                      _statusBadge(member),
                    ],
                  ),
                ),
                if (otherParts.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: 10, top: 2),
                    child: Text(
                      'Also plays ${otherParts.join(', ')}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ),
          // Nudge button if invited but not joined
          if (canInvite && !member.hasJoined)
            IconButton(
              icon: Icon(
                Icons.notifications_active,
                size: 20,
                color: Colors.orange[400],
              ),
              tooltip: 'Send ${_nameOf(member)} a reminder',
              onPressed: () => _nudge(member),
            ),
          if (canManage)
            IconButton(
              icon: Icon(Icons.close, size: 20, color: Colors.grey[400]),
              tooltip: 'Remove ${_nameOf(member)} from role',
              onPressed: () => _confirmUnassign(member),
            ),
        ] else if (canManage)
          Flexible(
            child: OutlinedButton.icon(
              onPressed: onAssign,
              icon: const Icon(Icons.add, size: 16),
              label: Text('Assign $label'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(64, 48),
                textStyle: const TextStyle(fontSize: 12),
              ),
            ),
          )
        else
          Text('Open', style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }

  static String _nameOf(CastMemberModel member) => member.displayName.isNotEmpty
      ? member.displayName
      : member.hasJoined &&
            member.userId == SupabaseService.instance.currentUser?.id
      ? 'Me'
      : 'Unnamed';

  /// The other characters the same person plays or is invited to play.
  List<String> _otherParts(CastMemberModel member) => {
    for (final other in ref.read(castMembersProvider))
      if (other.characterName.isNotEmpty &&
          other.characterName != member.characterName &&
          isSamePerson(member, other))
        other.characterName,
  }.toList();

  Widget _buildShareBanner(BuildContext context, Production production) {
    final signedIn = SupabaseService.instance.isSignedIn;
    final colors = Theme.of(context).colorScheme;
    return Container(
      color: colors.primaryContainer,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            signedIn
                ? 'This production is only on this device. Share it to invite '
                      'your cast. The script will be uploaded.'
                : 'This production is only on this device. Sign in to share it '
                      'and invite your cast.',
            style: TextStyle(color: colors.onPrimaryContainer),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: signedIn
                ? () => offerToShareWithCast(context, ref, production)
                : () => openSignIn(context, ref),
            icon: Icon(signedIn ? Icons.group_add : Icons.login),
            label: Text(signedIn ? 'Share with a cast' : 'Sign in to share'),
          ),
        ],
      ),
    );
  }

  Widget _statusBadge(CastMemberModel member) {
    final joined = member.hasJoined;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: (joined ? Colors.green : Colors.orange).withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        joined ? 'Joined' : 'Invited',
        style: TextStyle(
          fontSize: 10,
          color: joined ? Colors.green : Colors.orange,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  void _assignRole(String characterName, CastRole role) {
    final nameController = TextEditingController();
    final contactController = TextEditingController();
    // The Assign handler awaits (local save, cloud invitation, share sheet)
    // before the dialog closes — a second tap in that window minted a second
    // cast member with its own id, its own cloud invitation and its own live
    // invite link.
    var isSubmitting = false;
    final production = ref.read(currentProductionProvider);
    if (production == null) return;
    final shared = !isOnThisDeviceOnly(production);
    final canTakeItMyself =
        shared &&
        SupabaseService.instance.isSignedIn &&
        !partsHeldBy(
          SupabaseService.instance.currentUser?.id,
          ref.read(castMembersProvider),
        ).contains(characterName);
    // Doubling is normal in a small cast: offer the people already in it.
    final people = <CastMemberModel>[];
    for (final member in ref.read(castMembersProvider)) {
      if (member.displayName.trim().isEmpty) continue;
      if (member.userId != null &&
          member.userId == SupabaseService.instance.currentUser?.id) {
        continue;
      }
      if (!people.any((known) => isSamePerson(known, member))) {
        people.add(member);
      }
    }

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text('Assign ${role.name} for $characterName'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (people.isNotEmpty || canTakeItMyself) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    if (canTakeItMyself)
                      ActionChip(
                        avatar: const Icon(Icons.person, size: 18),
                        label: const Text('I\'m playing this'),
                        onPressed: isSubmitting
                            ? null
                            : () {
                                Navigator.pop(dialogContext);
                                _takePartMyself(
                                  production,
                                  characterName,
                                  role,
                                );
                              },
                      ),
                    for (final person in people)
                      ActionChip(
                        label: Text(person.displayName),
                        tooltip: 'Already in the cast',
                        onPressed: isSubmitting
                            ? null
                            : () {
                                nameController.text = person.displayName;
                                contactController.text =
                                    person.contactInfo ?? '';
                              },
                      ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: nameController,
                      decoration: const InputDecoration(
                        labelText: 'Actor name',
                        border: OutlineInputBorder(),
                        hintText: 'Enter actor name',
                      ),
                      autofocus: people.isEmpty && !canTakeItMyself,
                      textCapitalization: TextCapitalization.words,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.contacts),
                    tooltip: 'Pick from contacts',
                    onPressed: () async {
                      try {
                        final contact = await ContactPickerService.instance
                            .pickContact();
                        if (contact == null) return;
                        contactController.text = contact.phoneOrEmail(
                          name: nameController.text,
                          contact: contactController.text,
                        );
                        nameController.text = contact.displayName;
                        setDialogState(() {});
                      } catch (e) {
                        // A denied Contacts permission threw here silently —
                        // the button just looked dead.
                        DebugLogService.instance.logError(
                          LogCategory.general,
                          'Contact pick failed',
                          e,
                        );
                        if (!mounted) return;
                        ScaffoldMessenger.of(
                          context,
                        ).showAutoToast(contactPickerFailedMessage);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: contactController,
                decoration: const InputDecoration(
                  labelText: 'Phone or email (optional)',
                  border: OutlineInputBorder(),
                  hintText: 'For sending join code',
                ),
                // The phone keypad has no letters, so an address could not be
                // typed. This one has digits as well.
                keyboardType: TextInputType.emailAddress,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: isSubmitting
                  ? null
                  : () async {
                      final name = nameController.text.trim();
                      if (name.isEmpty) return;

                      setDialogState(() => isSubmitting = true);

                      final contact = contactController.text.trim();
                      final member = CastMemberModel(
                        id: const Uuid().v4(),
                        productionId: production.id,
                        characterName: characterName,
                        displayName: name,
                        contactInfo: contact.isNotEmpty ? contact : null,
                        role: role,
                        invitedAt: DateTime.now(),
                      );
                      final sent = await _saveInvitation(
                        member,
                        shared: shared,
                      );

                      if (dialogContext.mounted) {
                        Navigator.pop(dialogContext);
                        // Dismiss keyboard before sharing
                        FocusScope.of(context).unfocus();
                      }
                      if (!mounted) return;
                      if (sent != true) {
                        ScaffoldMessenger.of(context).showAutoToast(
                          SnackBar(
                            content: Text(switch (sent) {
                              null => 'Couldn\'t save $name. Please try again.',
                              _ when !shared =>
                                '$name is down for $characterName. Share this '
                                    'production to invite them.',
                              _ =>
                                '$name is down for $characterName. The invite '
                                    'will be sent when you\'re back online. '
                                    'Send them the link after that.',
                            }),
                            duration: const Duration(seconds: 6),
                          ),
                        );
                        return;
                      }

                      // Delay to let dialog and keyboard fully dismiss
                      await Future.delayed(const Duration(milliseconds: 400));

                      // Open share sheet with the invite
                      if (mounted) {
                        _inviteActor(
                          characterName,
                          actorName: name,
                          role: role,
                        );
                      }
                    },
              child: isSubmitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Assign'),
            ),
          ],
        ),
      ),
    );
  }

  /// Save an assignment. Returns true when its invitation is on the server,
  /// false when it is saved here and still has to get there, and null when it
  /// could not be saved at all.
  ///
  /// The invitation goes through the durable queue, like bulk setup: a failed
  /// one is retried by itself instead of being forgotten.
  Future<bool?> _saveInvitation(
    CastMemberModel member, {
    required bool shared,
  }) => _storeInvitation(
    member,
    shared: shared,
    cast: ref.read(castMembersProvider.notifier),
    invitations: ref.read(pendingCastInvitationProvider.notifier),
  );

  /// [_saveInvitation] for when this screen may be closed.
  static Future<bool?> _storeInvitation(
    CastMemberModel member, {
    required bool shared,
    required CastMembersNotifier cast,
    required PendingCastInvitationNotifier invitations,
  }) async {
    try {
      if (!shared) {
        await cast.save(member);
        return false;
      }
      await cast.savePendingInvitations([member]);
      return await invitations.retry(member.id);
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Saving a cast assignment failed',
        error,
        stack,
      );
      return null;
    }
  }

  /// The organizer is often in the show too.
  Future<void> _takePartMyself(
    Production production,
    String characterName,
    CastRole role,
  ) async {
    final supa = SupabaseService.instance;
    final userId = supa.currentUser?.id;
    final joinCode = production.joinCode;
    if (userId == null || joinCode == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final name =
        ref
            .read(castMembersProvider)
            .where((m) => m.userId == userId && m.displayName.isNotEmpty)
            .map((m) => m.displayName)
            .firstOrNull ??
        await _askMyName();
    if (name == null || !mounted) return;

    // Joining always makes a primary, so claim an invitation of one's own,
    // which carries the role.
    final id = const Uuid().v4();
    var got = false;
    var onePartEach = false;
    try {
      await supa.createCastInvitation(
        id: id,
        productionId: production.id,
        characterName: characterName,
        displayName: name,
        role: role.toSupabaseString(),
      );
      await supa.claimInvitation(castMemberId: id, joinCode: joinCode);
      got = true;
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Organizer taking a part failed',
        error,
        stack,
      );
      // A server from before one person could hold several parts.
      onePartEach = error is PostgrestException && error.code == '23505';
      got = await _settleOwnInvitation(production.id, id, userId);
    }
    if (mounted) await _syncCastFromCloud(production.id, cloudBacked: true);
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          got
              ? role == CastRole.understudy
                    ? 'You\'re understudying $characterName.'
                    : 'You\'re playing $characterName.'
              : onePartEach
              ? 'Your part couldn\'t be saved to the cast yet. You can still '
                    'rehearse as $characterName: choose it in the production.'
              : 'Couldn\'t give you $characterName. Check your connection and '
                    'try again.',
        ),
        duration: const Duration(seconds: 5),
      ),
    );
  }

  /// After a failure, find out whether the part was taken all the same because
  /// only the reply got lost. If not, take the invitation away again.
  Future<bool> _settleOwnInvitation(
    String productionId,
    String id,
    String userId,
  ) async {
    final supa = SupabaseService.instance;
    try {
      final roster = await supa.fetchCastMembers(productionId);
      final row = roster.where((row) => row['id'] == id).firstOrNull;
      if (row == null) return false;
      if (row['user_id'] == userId) return true;
      await supa.removeCastMember(id);
    } catch (error, stack) {
      // It then shows in the list as an invitation, which can be removed.
      DebugLogService.instance.logError(
        LogCategory.network,
        'Withdrawing the organizer\'s own invitation failed',
        error,
        stack,
      );
    }
    return false;
  }

  /// The organizer's row starts without a name, and the whole cast sees it.
  Future<String?> _askMyName() {
    var name = '';
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final submit = name.isEmpty
              ? null
              : () => Navigator.pop(dialogContext, name);
          return AlertDialog(
            title: const Text('What\'s your name?'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Your cast will see it next to your part.'),
                const SizedBox(height: 12),
                TextField(
                  autofocus: true,
                  textCapitalization: TextCapitalization.words,
                  autofillHints: const [AutofillHints.name],
                  decoration: const InputDecoration(
                    labelText: 'Your name',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (value) =>
                      setDialogState(() => name = value.trim()),
                  onSubmitted: (_) => submit?.call(),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(onPressed: submit, child: const Text('Take Part')),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmUnassign(CastMemberModel member) async {
    if (!member.hasJoined) {
      // Nothing is lost by withdrawing an invitation, so do it and offer Undo.
      final production = ref.read(currentProductionProvider);
      final shared = production != null && !isOnThisDeviceOnly(production);
      // Undo can be tapped after this screen is closed.
      final messenger = ScaffoldMessenger.of(context);
      final cast = ref.read(castMembersProvider.notifier);
      final invitations = ref.read(pendingCastInvitationProvider.notifier);
      final current = ref.read(currentProductionProvider.notifier);
      Future<void> undo() async {
        final openId = current.state?.id;
        final restored = openId != null && openId != member.productionId
            ? null
            : await _storeInvitation(
                member,
                shared: shared,
                cast: cast,
                invitations: invitations,
              );
        if (restored != null) return;
        messenger.showAutoToast(
          SnackBar(
            content: Text(
              'Couldn\'t bring back ${_nameOf(member)}. Open the cast and '
              'assign ${member.characterName} again.',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }

      // The server changes the join code if they have joined in the meantime.
      final oldCode = production?.joinCode;
      if (!await _unassignRole(member, changeCode: shared) || !mounted) return;
      final code = ref.read(currentProductionProvider)?.joinCode;
      final who = _nameOf(member);
      final withdrawn = member.characterName.isEmpty
          ? '$who is no longer invited.'
          : '$who is no longer invited to play ${member.characterName}.';
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            !shared || code == null
                ? withdrawn
                : code != oldCode
                ? '$withdrawn The join code is now $code.'
                : '$withdrawn If they have the join code, they can still join '
                      'until you change it.',
          ),
          duration: const Duration(seconds: 6),
          action: SnackBarAction(label: 'Undo', onPressed: undo),
        ),
      );
      return;
    }

    final production = ref.read(currentProductionProvider);
    final title = production?.title ?? 'this production';
    // Without a part there is nothing to stop playing.
    final isMe =
        member.characterName.isNotEmpty &&
        member.userId == SupabaseService.instance.currentUser?.id;
    final otherEntries = ref
        .read(castMembersProvider)
        .where(
          (m) =>
              m.id != member.id &&
              m.userId != null &&
              m.userId == member.userId,
        );
    final keepsParts = otherEntries.any((m) => m.characterName.isNotEmpty);
    final stops = member.characterName.isEmpty
        ? ''
        : 'They\'ll no longer play ${member.characterName}. ';
    final who = _nameOf(member);
    final leaves =
        !isMe &&
        otherEntries.isEmpty &&
        production != null &&
        !isOnThisDeviceOnly(production);
    var changeCode = leaves;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(
          isMe
              ? 'Stop playing ${member.characterName}?'
              : 'Remove $who from $title?',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isMe
                  ? 'Someone else can then take the part.'
                  : keepsParts
                  ? '${stops}They keep their other parts.'
                  : otherEntries.isNotEmpty
                  ? '${stops}They stay in the cast without a part.'
                  : 'They\'ll lose access to this production.',
            ),
            if (leaves)
              StatefulBuilder(
                builder: (context, setChoice) => CheckboxListTile(
                  contentPadding: const EdgeInsets.only(top: 8),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('Change the join code'),
                  subtitle: const Text(
                    'With the old one they could join again. Anyone you '
                    'invited who hasn\'t joined yet needs the new code.',
                  ),
                  value: changeCode,
                  onChanged: (value) =>
                      setChoice(() => changeCode = value ?? false),
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final oldCode = production?.joinCode;
    if (!await _unassignRole(member, changeCode: changeCode)) return;
    if (!changeCode || !mounted) return;
    final code = ref.read(currentProductionProvider)?.joinCode;
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          code != null && code != oldCode
              ? '$who was removed. The join code is now $code. Send it to '
                    'anyone who hasn\'t joined yet.'
              : '$who was removed, but the join code is still the same. They '
                    'can join again with it until you change it.',
        ),
        duration: const Duration(seconds: 8),
      ),
    );
  }

  Future<void> _changeJoinCode(Production production) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Change the join code?'),
        content: const Text(
          'The old code stops working, and so do the invitations you have '
          'already sent. Everyone who has joined stays in the cast.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _changingCode = true);
    String message;
    try {
      final code = await SupabaseService.instance.changeJoinCode(production.id);
      await adoptJoinCode(container, production.id, code);
      message = 'The join code is now $code.';
    } on ServerTooOldException catch (error) {
      message = '$error';
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Changing the join code failed',
        error,
        stack,
      );
      // Only the reply may have been lost.
      await refreshJoinCode(container, production.id);
      final code = container.read(currentProductionProvider);
      message =
          code?.id == production.id && code?.joinCode != production.joinCode
          ? 'The join code is now ${code?.joinCode}.'
          : 'Couldn\'t change the join code. Check your connection and try '
                'again.';
    } finally {
      if (mounted) setState(() => _changingCode = false);
    }
    messenger.showAutoToast(
      SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
    );
  }

  /// Returns whether [member] was removed. With [changeCode], the join code
  /// changes too if nothing is left of them in the cast.
  Future<bool> _unassignRole(
    CastMemberModel member, {
    bool changeCode = false,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final who = member.displayName.isNotEmpty ? member.displayName : 'Actor';
    final supa = SupabaseService.instance;
    final production = ref.read(currentProductionProvider);
    final cast = ref.read(castMembersProvider.notifier);
    final invitations = ref.read(pendingCastInvitationProvider.notifier);
    bool queued() => ref
        .read(pendingCastInvitationProvider)
        .any((row) => row.localMemberId == member.id);

    // An invitation still waiting to be sent would come back once it is. Send
    // it now, so there is a row to delete, or else take it off the queue.
    if (queued() && !await invitations.retry(member.id)) {
      if (!mounted) return false;
      if (queued()) {
        await cast.reconcileInvitation(member.id, member);
        await invitations.reload();
      }
      await cast.remove(member.id);
      return true;
    }
    if (!mounted) return false;

    // Delete the cloud row FIRST: _syncCastFromCloud re-saves every cloud row
    // locally, so a local-only removal boomerangs back on the next open — and
    // the invite link would still work in the meantime.
    if (production != null && !isOnThisDeviceOnly(production)) {
      try {
        if (!supa.isSignedIn) throw StateError('Not signed in');
        if (changeCode) {
          final code = await supa.removeFromProduction(
            productionId: production.id,
            castMemberId: member.id,
          );
          if (code != null) {
            await adoptJoinCode(container, production.id, code);
          }
        } else {
          await supa.removeCastMember(member.id);
        }
      } catch (error, stack) {
        DebugLogService.instance.logError(
          LogCategory.network,
          'Cast unassign failed',
          error,
          stack,
        );
        final gone = await _isGoneFromServer(production.id, member.id);
        // They may be gone because only the reply was lost.
        if (gone) await refreshJoinCode(container, production.id);
        if (!mounted) return false;
        if (gone) {
          await cast.remove(member.id);
          return true;
        }
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: Text(
              "Couldn't remove $who from the shared cast — they'd "
              'reappear on the next sync. Check your connection, or ask the '
              'organizer to remove them.',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
        return false;
      }
    }

    await cast.remove(member.id);
    return true;
  }

  /// Deleting a row that is already gone fails like a refusal does. A fresh
  /// roster tells them apart: they may have left, or deleted their account.
  Future<bool> _isGoneFromServer(String productionId, String memberId) async {
    try {
      final roster = await SupabaseService.instance.fetchCastMembers(
        productionId,
      );
      return !roster.any((row) => row['id'] == memberId);
    } catch (_) {
      return false; // already logged by the caller's own failure
    }
  }

  /// Send the invitation for one part through the system share sheet.
  void _inviteActor(String characterName, {String? actorName, CastRole? role}) {
    final production = ref.read(currentProductionProvider);
    final joinCode = production?.joinCode;
    if (production == null || joinCode == null) return;
    _shareWithOrigin(
      InviteText.forCharacter(
        productionTitle: production.title,
        joinCode: joinCode,
        characterName: characterName,
        actorName: actorName,
        role: role,
      ),
      'CastCircle Invitation',
    );
  }

  /// Share text with a position origin (required for iOS share sheet).
  void _shareWithOrigin(String text, String subject) {
    Share.share(
      text,
      subject: subject,
      sharePositionOrigin: shareOriginOf(context),
    );
  }

  void _shareJoinCode(String code) {
    final production = ref.read(currentProductionProvider);
    _shareWithOrigin(
      InviteText.forProduction(
        productionTitle: production?.title ?? 'a production',
        joinCode: code,
      ),
      'CastCircle Join Code',
    );
  }

  void _nudge(CastMemberModel member) {
    final production = ref.read(currentProductionProvider);
    final joinCode = production?.joinCode;
    if (production == null || joinCode == null) return;
    _shareWithOrigin(
      InviteText.forCharacter(
        productionTitle: production.title,
        joinCode: joinCode,
        characterName: member.characterName,
        actorName: member.displayName.isEmpty ? null : member.displayName,
        role: member.role,
        reminder: true,
      ),
      'CastCircle Reminder',
    );
  }

  void _shareCastList(ParsedScript script, List<CastMemberModel> members) {
    final production = ref.read(currentProductionProvider);
    final buffer = StringBuffer();
    buffer.writeln('Cast List: ${production?.title ?? script.title}');
    if (production?.joinCode != null &&
        !isOnThisDeviceOnly(production!) &&
        !ref.read(productionCloudCreationProvider).containsKey(production.id)) {
      buffer.writeln('Join Code: ${production.joinCode}');
      // Whoever this is forwarded to may not have the app yet.
      buffer.writeln(InviteText.installStep);
    }
    buffer.writeln('=' * 30);
    buffer.writeln();

    for (final char in script.characters) {
      buffer.writeln(char.name);
      final primary = members
          .where(
            (m) => m.characterName == char.name && m.role == CastRole.primary,
          )
          .toList();
      if (primary.isNotEmpty) {
        buffer.writeln(
          '  Primary: ${primary.first.displayName}'
          '${primary.first.hasJoined ? " (joined)" : " (invited)"}',
        );
      } else {
        buffer.writeln('  Primary: (unassigned)');
      }
      final understudies = members
          .where(
            (m) =>
                m.characterName == char.name && m.role == CastRole.understudy,
          )
          .toList();
      if (understudies.isNotEmpty) {
        buffer.writeln(
          '  Understudy: ${understudies.first.displayName}'
          '${understudies.first.hasJoined ? " (joined)" : " (invited)"}',
        );
      }
      buffer.writeln('  Lines: ${char.lineCount}');
      buffer.writeln();
    }

    _shareWithOrigin(buffer.toString(), 'Cast List');
  }

  // -- Gender helpers --

  static String _genderLabel(CharacterGender gender) => switch (gender) {
    CharacterGender.female => 'Female',
    CharacterGender.male => 'Male',
    CharacterGender.nonGendered => 'Non-gendered',
  };

  static IconData _genderIcon(CharacterGender gender) => switch (gender) {
    CharacterGender.female => Icons.female,
    CharacterGender.male => Icons.male,
    CharacterGender.nonGendered => Icons.transgender,
  };

  static Color _genderColor(CharacterGender gender) => switch (gender) {
    CharacterGender.female => Colors.pink,
    CharacterGender.male => Colors.blue,
    CharacterGender.nonGendered => Colors.purple,
  };

  void _toggleGender(ScriptCharacter char) {
    final newGender = switch (char.gender) {
      CharacterGender.female => CharacterGender.male,
      CharacterGender.male => CharacterGender.nonGendered,
      CharacterGender.nonGendered => CharacterGender.female,
    };

    final production = ref.read(currentProductionProvider);
    if (production != null) {
      VoiceConfigService.instance.setGender(
        production.id,
        char.name,
        newGender,
      );
    }
    // Keep the in-memory overrides in step so this build's voice assignment
    // reflects the toggle immediately.
    _genderOverrides[char.name] = newGender;

    final script = ref.read(currentScriptProvider);
    if (script != null) {
      final updatedCharacters = script.characters.map((c) {
        if (c.name == char.name) return c.copyWith(gender: newGender);
        return c;
      }).toList();

      ref.read(currentScriptProvider.notifier).state = ParsedScript(
        title: script.title,
        lines: script.lines,
        characters: updatedCharacters,
        scenes: script.scenes,
        rawText: script.rawText,
      );
      // Editor mutations used to live in memory only — an app kill, or
      // simply opening another production, silently discarded them.
      // For a cast member this is only a voice choice, saved above.
      if (ref.read(canEditScriptProvider)) scheduleScriptSave(ref);
    }
  }

  // -- Voice config --

  void _showVoiceSheet(
    ScriptCharacter char,
    String currentVoice,
    double currentSpeed,
  ) {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;

    String selectedVoice = currentVoice;
    double selectedSpeed = currentSpeed;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.3,
          maxChildSize: 0.9,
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
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${char.name} Voice',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    if (_voiceOverrides.containsKey(char.name))
                      TextButton(
                        onPressed: () async {
                          await _voiceConfig.removeOverride(
                            production.id,
                            char.name,
                          );
                          final overrides = await _voiceConfig.getOverrides(
                            production.id,
                          );
                          if (mounted) {
                            setState(() => _voiceOverrides = overrides);
                          }
                          if (ctx.mounted) Navigator.pop(ctx);
                        },
                        child: const Text('Reset'),
                      ),
                    FilledButton(
                      onPressed: () async {
                        await _voiceConfig.setOverride(
                          production.id,
                          CharacterVoiceConfig(
                            characterName: char.name,
                            voiceId: selectedVoice,
                            speed: selectedSpeed,
                          ),
                        );
                        final overrides = await _voiceConfig.getOverrides(
                          production.id,
                        );
                        if (mounted) {
                          setState(() => _voiceOverrides = overrides);
                        }
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                      child: const Text('Save'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    const Text('Speed', style: TextStyle(fontSize: 13)),
                    Expanded(
                      child: Slider(
                        value: selectedSpeed,
                        min: 0.5,
                        max: 2.0,
                        divisions: 15,
                        label: '${selectedSpeed.toStringAsFixed(1)}x',
                        onChanged: (v) =>
                            setSheetState(() => selectedSpeed = v),
                      ),
                    ),
                    Text(
                      '${selectedSpeed.toStringAsFixed(1)}x',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  children: VoicePresets.voiceLabels.entries.map((entry) {
                    return RadioListTile<String>(
                      value: entry.key,
                      groupValue: selectedVoice,
                      title: Text(entry.value),
                      dense: true,
                      onChanged: (v) {
                        if (v != null) {
                          setSheetState(() => selectedVoice = v);
                        }
                      },
                    );
                  }).toList(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
