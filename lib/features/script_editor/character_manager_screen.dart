import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/responsive.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/script_models.dart';
import '../../data/models/cast_member_model.dart';
import '../../data/models/voice_preset.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/voice_config_service.dart';
import '../../providers/production_providers.dart';
import '../../providers/script_saver.dart';
import '../../core/toast.dart';
import '../cast_manager/cloud_cast.dart';
import '../cast_manager/share_production.dart';
import 'script_edit.dart';

const _localeOptions = {
  null: 'Production Default',
  'en-US': 'American English',
  'en-GB': 'British English',
};

class CharacterManagerScreen extends ConsumerStatefulWidget {
  const CharacterManagerScreen({super.key});

  @override
  ConsumerState<CharacterManagerScreen> createState() =>
      _CharacterManagerScreenState();
}

class _CharacterManagerScreenState
    extends ConsumerState<CharacterManagerScreen> {
  Map<String, String> _charLocales = {};

  @override
  void initState() {
    super.initState();
    _loadLocales();
  }

  @override
  void dispose() {
    // Undo belongs to this screen; don't leave it behind on the next one.
    scheduleMicrotask(ScriptUndo.withdraw);
    super.dispose();
  }

  Future<void> _loadLocales() async {
    final production = ref.read(currentProductionProvider);
    if (production != null) {
      final locales = await VoiceConfigService.instance.getLocales(
        production.id,
      );
      if (mounted) setState(() => _charLocales = locales);
    }
  }

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);

    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Characters')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    // Detect potential issues
    final singleLineChars = script.characters
        .where((c) => c.lineCount == 1)
        .toList();
    final canEdit = ref.watch(canEditScriptProvider);
    final hasIssues = canEdit && singleLineChars.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: Text('Characters (${script.characters.length})'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.pop(),
        ),
      ),
      body: Column(
        children: [
          if (!canEdit) const ScriptReadOnlyNotice(),
          // Warnings
          if (hasIssues)
            Container(
              padding: const EdgeInsets.all(12),
              margin: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orange.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.warning_amber,
                    color: Colors.orange,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${singleLineChars.length} character(s) with only 1 line '
                      '— likely OCR errors. Tap to merge or delete.',
                      style: const TextStyle(
                        fontSize: 13,
                        color: Colors.orange,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          // Character list
          Expanded(
            child: ContentConstraint(
              maxWidth: 720,
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: script.characters.length,
                itemBuilder: (context, index) {
                  final char = script.characters[index];
                  final color = AppTheme.colorForCharacter(char.colorIndex);
                  final isSuspect = char.lineCount <= 1;

                  return Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    color: isSuspect
                        ? Colors.orange.withValues(alpha: 0.05)
                        : null,
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: color,
                        child: Text(
                          char.name[0],
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      title: Text(char.name),
                      subtitle: Text(
                        '${char.lineCount} lines · ${_genderLabel(char.gender)}'
                        '${_charLocales.containsKey(char.name) ? ' · ${_localeOptions[_charLocales[char.name]] ?? _charLocales[char.name]}' : ''}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Gender toggle
                          IconButton(
                            icon: Icon(
                              _genderIcon(char.gender),
                              color: _genderColor(char.gender),
                              size: 22,
                            ),
                            tooltip: 'Change gender',
                            onPressed: () => _toggleGender(ref, char),
                          ),
                          PopupMenuButton<String>(
                            tooltip: 'Character options',
                            onSelected: (action) => _handleAction(
                              context,
                              ref,
                              action,
                              char,
                              script,
                            ),
                            itemBuilder: (context) => [
                              const PopupMenuItem(
                                value: 'locale',
                                child: ListTile(
                                  leading: Icon(Icons.language),
                                  title: Text('Set Dialect'),
                                  dense: true,
                                ),
                              ),
                              if (canEdit)
                                const PopupMenuItem(
                                  value: 'rename',
                                  child: ListTile(
                                    leading: Icon(Icons.edit),
                                    title: Text('Rename'),
                                    dense: true,
                                  ),
                                ),
                              if (canEdit)
                                PopupMenuItem(
                                  value: 'merge',
                                  child: ListTile(
                                    leading: const Icon(Icons.merge_type),
                                    title: Text('Merge into another'),
                                    dense: true,
                                  ),
                                ),
                              if (canEdit && char.lineCount <= 1)
                                const PopupMenuItem(
                                  value: 'delete',
                                  child: ListTile(
                                    leading: Icon(
                                      Icons.delete_outline,
                                      color: Colors.red,
                                    ),
                                    title: Text(
                                      'Delete',
                                      style: TextStyle(color: Colors.red),
                                    ),
                                    dense: true,
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                      onTap: () =>
                          _showCharacterDetail(context, ref, char, script),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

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

  Future<void> _toggleGender(WidgetRef ref, ScriptCharacter char) async {
    final newGender = switch (char.gender) {
      CharacterGender.female => CharacterGender.male,
      CharacterGender.male => CharacterGender.nonGendered,
      CharacterGender.nonGendered => CharacterGender.female,
    };

    final production = ref.read(currentProductionProvider);
    if (production != null) {
      try {
        await VoiceConfigService.instance.setGender(
          production.id,
          char.name,
          newGender,
        );
      } catch (e) {
        DebugLogService.instance.logError(
          LogCategory.general,
          'Gender update failed for "${char.name}"',
          e,
        );
        if (!mounted) return;
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text("Couldn't save the gender change. Please try again."),
          ),
        );
        return;
      }
      if (!mounted) return;
    }

    // Read only now: the script may have been updated during the save.
    final script = ref.read(currentScriptProvider);
    if (script == null) return;
    final updated = ParsedScript(
      title: script.title,
      lines: script.lines,
      characters: [
        for (final c in script.characters)
          c.name == char.name ? c.copyWith(gender: newGender) : c,
      ],
      scenes: script.scenes,
      rawText: script.rawText,
    );
    if (ref.read(canEditScriptProvider)) {
      applyScriptEdit(ref, updated);
    } else {
      // A voice choice for this device, saved above. Not a change to the
      // shared script.
      ref.read(currentScriptProvider.notifier).state = updated;
    }
  }

  void _handleAction(
    BuildContext context,
    WidgetRef ref,
    String action,
    ScriptCharacter char,
    ParsedScript script,
  ) {
    switch (action) {
      case 'locale':
        _setCharacterLocale(context, char);
      case 'rename':
        _renameCharacter(context, ref, char, script);
      case 'merge':
        _mergeCharacter(context, ref, char, script);
      case 'delete':
        _deleteCharacter(context, ref, char, script);
    }
  }

  void _setCharacterLocale(BuildContext context, ScriptCharacter char) {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;
    final currentLocale = _charLocales[char.name];

    showDialog(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('Dialect for ${char.name}'),
        children: _localeOptions.entries.map((e) {
          return RadioListTile<String?>(
            value: e.key,
            groupValue: currentLocale,
            title: Text(e.value),
            onChanged: (value) async {
              try {
                await VoiceConfigService.instance.setLocale(
                  production.id,
                  char.name,
                  value,
                );
              } catch (e) {
                DebugLogService.instance.logError(
                  LogCategory.general,
                  'Dialect update failed for "${char.name}"',
                  e,
                );
                if (!mounted) return;
                ScaffoldMessenger.of(this.context).showAutoToast(
                  const SnackBar(
                    content: Text(
                      "Couldn't save the dialect change. Please try again.",
                    ),
                  ),
                );
                return;
              }
              if (!mounted) return;
              setState(() {
                if (value == null) {
                  _charLocales.remove(char.name);
                } else {
                  _charLocales[char.name] = value;
                }
              });
              if (ctx.mounted) Navigator.pop(ctx);
            },
          );
        }).toList(),
      ),
    );
  }

  void _renameCharacter(
    BuildContext context,
    WidgetRef ref,
    ScriptCharacter char,
    ParsedScript script,
  ) {
    final controller = TextEditingController(text: char.name);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Rename Character'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(
            labelText: 'New name',
            border: OutlineInputBorder(),
          ),
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final newName = controller.text.trim();
              if (newName.isEmpty || newName == char.name) {
                Navigator.pop(context);
                return;
              }
              _applyRename(ref, char.name, newName);
              Navigator.pop(context);
            },
            child: const Text('Rename'),
          ),
        ],
      ),
    );
  }

  void _mergeCharacter(
    BuildContext context,
    WidgetRef ref,
    ScriptCharacter char,
    ParsedScript script,
  ) {
    final targets = script.characters
        .where((c) => c.name != char.name)
        .toList();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Merge "${char.name}" into:'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: targets.length,
            itemBuilder: (context, index) {
              final target = targets[index];
              final color = AppTheme.colorForCharacter(target.colorIndex);
              return ListTile(
                leading: CircleAvatar(
                  backgroundColor: color,
                  radius: 14,
                  child: Text(
                    target.name[0],
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
                title: Text(target.name),
                subtitle: Text('${target.lineCount} lines'),
                onTap: () {
                  _applyRename(ref, char.name, target.name);
                  Navigator.pop(context);
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  void _deleteCharacter(
    BuildContext context,
    WidgetRef ref,
    ScriptCharacter char,
    ParsedScript script,
  ) {
    final sharedCount = script.lines
        .where((line) => line.multiCharacters.contains(char.name))
        .length;
    final removedCount = script.lines
        .where(
          (line) =>
              (line.lineType == LineType.dialogue ||
                  line.lineType == LineType.song) &&
              line.character == char.name &&
              !line.multiCharacters.contains(char.name),
        )
        .length;
    final sharedDetail = sharedCount == 0
        ? ''
        : ' ${char.name} will also be removed from $sharedCount shared '
              'line(s); the other speakers and dialogue will remain.';

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text('Delete "${char.name}"?'),
        content: Text(
          'This will remove $removedCount line(s) attributed only to '
          '${char.name}.$sharedDetail Any cast assignments and saved voice '
          'settings for ${char.name} will also be removed. This cannot be '
          'undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () async {
              Navigator.pop(context);
              await _applyDeleteWithCleanup(ref, char.name);
            },
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  void _showCharacterDetail(
    BuildContext context,
    WidgetRef ref,
    ScriptCharacter char,
    ParsedScript script,
  ) {
    final lines = script.linesForCharacter(char.name);
    final scenes = script.scenesForCharacter(char.name);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.3,
        maxChildSize: 0.9,
        expand: false,
        builder: (context, scrollController) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  CircleAvatar(
                    backgroundColor: AppTheme.colorForCharacter(
                      char.colorIndex,
                    ),
                    child: Text(
                      char.name[0],
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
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
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          '${char.lineCount} lines in ${scenes.length} scenes',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView.builder(
                controller: scrollController,
                padding: const EdgeInsets.all(16),
                itemCount: lines.length,
                itemBuilder: (context, index) {
                  final line = lines[index];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 32,
                          child: Text(
                            '${line.orderIndex}',
                            style: TextStyle(
                              color: Colors.grey[600],
                              fontSize: 11,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            line.text,
                            style: const TextStyle(fontSize: 14),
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

  // ── Mutations ─────────────────────────────────────────

  /// Rename (or merge) a character everywhere it is keyed by NAME.
  ///
  /// Both the rename and the merge path land here: only the script lines used
  /// to be rewritten, so the cast assignment (local + cloud), the voice
  /// override, the dialect and the gender all stayed pinned to a name the
  /// script no longer contains — the actor showed up as unassigned and their
  /// custom voice vanished.
  Future<void> _applyRename(
    WidgetRef ref,
    String oldName,
    String newName,
  ) async {
    // Read only now: the script may have been updated while the dialog was
    // open.
    final script = ref.read(currentScriptProvider);
    if (script == null) return;
    if (!script.characters.any((c) => c.name == oldName)) {
      sayScriptChanged(context);
      return;
    }
    final updatedLines = script.lines.map((l) {
      // Also rename within multiCharacters
      if (l.multiCharacters.contains(oldName)) {
        // A set: merging two people who share a line leaves one of them.
        final updated = {
          for (final c in l.multiCharacters) c == oldName ? newName : c,
        }.toList();
        // Update the combined display name too
        return l.copyWith(
          character: updated.join(', '),
          multiCharacters: updated.length == 1 ? const [] : updated,
        );
      }
      if (l.character == oldName) return l.copyWith(character: newName);
      return l;
    }).toList();

    final merging = script.characters.any((c) => c.name == newName);
    final production = ref.read(currentProductionProvider);
    // Read before anything moves, so that Undo can put it all back.
    final settings = production == null
        ? null
        : _CharacterSettings.read(production.id, [oldName, newName]);
    final migrated = Completer<List<CastMemberModel>>();
    applyScriptEdit(
      ref,
      rebuildScript(
        script,
        updatedLines,
        renamedFrom: oldName,
        renamedTo: newName,
      ),
      undoMessage: merging
          ? '$oldName merged into $newName'
          : '$oldName renamed to $newName',
      onUndo: () async {
        if (production == null) return;
        await _undoMigration(
          production.id,
          await settings!,
          await migrated.future,
          oldName,
        );
      },
    );

    if (production == null) return;

    var moved = const <CastMemberModel>[];
    try {
      await settings;
      await _migrateVoiceConfig(production.id, oldName, newName);
      moved = await _migrateCastMembers(production.id, oldName, newName);
    } finally {
      migrated.complete(moved);
    }
  }

  /// Undo of a rename or merge: give both names their own voice settings back
  /// and return the actors to [oldName].
  Future<void> _undoMigration(
    String productionId,
    _CharacterSettings settings,
    List<CastMemberModel> moved,
    String oldName,
  ) async {
    try {
      await settings.restore(productionId);
      final locales = await VoiceConfigService.instance.getLocales(
        productionId,
      );
      if (mounted) setState(() => _charLocales = locales);
      if (!mounted) return;
      final notifier = ref.read(castMembersProvider.notifier);
      final supa = SupabaseService.instance;
      for (final member in moved) {
        if (supa.isSignedIn) {
          await supa.renameCastCharacter(
            castMemberId: member.id,
            characterName: oldName,
          );
        }
        await notifier.save(member);
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Undoing a rename could not restore everything for "$oldName"',
        e,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(
            'The lines are $oldName\'s again, but the voice settings or the '
            'assigned actor may not be. Check them in Cast & Roles.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  /// Move the persisted voice override, dialect and gender onto [newName].
  Future<void> _migrateVoiceConfig(
    String productionId,
    String oldName,
    String newName,
  ) async {
    try {
      await VoiceConfigService.instance.renameCharacter(
        productionId,
        oldName,
        newName,
      );
      final locales = await VoiceConfigService.instance.getLocales(
        productionId,
      );
      if (mounted) setState(() => _charLocales = locales);
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Voice config rename "$oldName" → "$newName" failed',
        e,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(
            'Renamed the script lines, but $newName\'s voice, dialect and '
            'gender settings could not be moved over — set them again in '
            'Cast & Roles.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  /// Re-point the cast rows (local Drift + cloud) at [newName]. Returns those
  /// that moved, as they were before.
  Future<List<CastMemberModel>> _migrateCastMembers(
    String productionId,
    String oldName,
    String newName,
  ) async {
    final notifier = ref.read(castMembersProvider.notifier);
    final repository = ref.read(productionRepositoryProvider);
    final productionState = ref.read(currentProductionProvider.notifier);
    final messenger = ScaffoldMessenger.of(context);
    final supa = SupabaseService.instance;
    final failures = <String>[];
    final moved = <CastMemberModel>[];
    final production = ref.read(currentProductionProvider);
    final shared = production != null && !isOnThisDeviceOnly(production);
    var rosterRead = true;

    // Reading the cast takes as long as the network does. The director may have
    // left this screen by then, or opened another production.
    bool isOpen() => productionState.state?.id == productionId;
    Future<void> save(CastMemberModel member) =>
        isOpen() ? notifier.save(member) : repository.saveCastMember(member);

    try {
      // Whoever joined since this device last showed Cast & Roles has the part
      // online only.
      if (shared && supa.isSignedIn) {
        try {
          for (final row in await supa.fetchCastMembers(productionId)) {
            final member = castMemberFromCloud(productionId, row);
            if (member.characterName == oldName) await save(member);
          }
        } catch (e) {
          rosterRead = false;
          DebugLogService.instance.logError(
            LogCategory.network,
            'Reading the cast before the rename "$oldName" failed',
            e,
          );
        }
      }
      // This screen never loads the cast itself — without this a rename made
      // before ever opening Cast & Roles would see an empty list and skip the
      // migration entirely.
      if (isOpen()) await notifier.loadForProduction(productionId);
      final affected = (await repository.getCastMembers(
        productionId,
      )).where((m) => m.characterName == oldName).toList();

      for (final member in affected) {
        if (supa.isSignedIn) {
          try {
            await supa.renameCastCharacter(
              castMemberId: member.id,
              characterName: newName,
            );
          } catch (e) {
            // Still rename locally so the UI is coherent, but say so: the
            // cloud row wins on the next sync and will revert this.
            failures.add(
              member.displayName.isNotEmpty ? member.displayName : oldName,
            );
            DebugLogService.instance.logError(
              LogCategory.network,
              'Cloud cast rename "$oldName" → "$newName" failed for '
              '${member.id}',
              e,
            );
          }
        }
        moved.add(member);
        await save(member.copyWith(characterName: newName));
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Cast rename "$oldName" → "$newName" failed',
        e,
      );
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'Renamed the script lines, but the actor assigned to $oldName '
            'could not be moved to $newName — reassign them in Cast & Roles.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
      return moved;
    }

    if (failures.isEmpty && !rosterRead) {
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            'Renamed the script lines, but the cast could not be checked. If '
            'someone plays $oldName, give them $newName in Cast & Roles.',
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
    if (failures.isEmpty) return moved;
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          'Couldn\'t update the cloud cast for ${failures.join(', ')} — the '
          'old character name will come back on the next sync. Check your '
          'connection and rename again.',
        ),
        duration: const Duration(seconds: 6),
      ),
    );
    return moved;
  }

  Future<void> _applyDeleteWithCleanup(WidgetRef ref, String charName) async {
    final production = ref.read(currentProductionProvider);
    if (production == null || ref.read(currentScriptProvider) == null) return;

    final productionState = ref.read(currentProductionProvider.notifier);
    final scriptSaver = ref.read(scriptSaverProvider);
    final castNotifier = ref.read(castMembersProvider.notifier);
    final repository = ref.read(productionRepositoryProvider);
    final supa = SupabaseService.instance;
    final voiceConfig = VoiceConfigService.instance;
    final requiresCloud =
        production.organizerId.isNotEmpty && production.organizerId != 'local';

    if (requiresCloud && !supa.isSignedIn) {
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              'Sign in before deleting this character so shared cast '
              'assignments can be removed safely.',
            ),
          ),
        );
      }
      return;
    }

    late final List<CastMemberModel> assigned;
    late final List<CastMemberModel> remoteAssigned;
    late final _CharacterSettings settings;
    try {
      assigned = (await repository.getCastMembers(
        production.id,
      )).where((member) => member.characterName == charName).toList();
      settings = await _CharacterSettings.read(production.id, [charName]);
      if (requiresCloud) {
        final rows = await supa.fetchCastMembers(production.id);
        remoteAssigned = [
          for (final row in rows)
            if ((row['character_name'] as String? ?? '') == charName)
              CastMemberModel(
                id: row['id'] as String,
                productionId: production.id,
                userId: row['user_id'] as String?,
                characterName: charName,
                displayName: row['display_name'] as String? ?? '',
                contactInfo: row['contact_info'] as String?,
                role: CastRole.fromString(row['role'] as String? ?? 'actor'),
                invitedAt: row['invited_at'] == null
                    ? null
                    : DateTime.tryParse(row['invited_at'] as String),
                joinedAt: row['joined_at'] == null
                    ? null
                    : DateTime.tryParse(row['joined_at'] as String),
              ),
        ];
      } else {
        remoteAssigned = const [];
      }
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Could not snapshot "$charName" before deletion',
        e,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              "Couldn't prepare a safe character deletion. Nothing changed.",
            ),
          ),
        );
      }
      return;
    }

    Future<void> restoreDependencies() async {
      try {
        await settings.restore(production.id);
      } catch (e) {
        DebugLogService.instance.logError(
          LogCategory.general,
          'Voice rollback failed for "$charName"',
          e,
        );
      }
      for (final member in assigned) {
        try {
          await repository.saveCastMember(member);
        } catch (e) {
          DebugLogService.instance.logError(
            LogCategory.general,
            'Local cast rollback failed for ${member.id}',
            e,
          );
        }
      }
      for (final member in remoteAssigned) {
        try {
          await supa.restoreCastMember(member);
        } catch (e) {
          DebugLogService.instance.logError(
            LogCategory.network,
            'Cloud cast rollback failed for ${member.id}',
            e,
          );
        }
      }
    }

    try {
      if (requiresCloud) {
        final remoteIds = {
          for (final member in remoteAssigned) member.id,
          for (final member in assigned) member.id,
        };
        for (final id in remoteIds) {
          await supa.removeCastMember(id);
        }
      }
      await voiceConfig.removeCharacterSettings(production.id, charName);
      for (final member in assigned) {
        await repository.deleteCastMember(member.id);
      }
    } catch (e) {
      await restoreDependencies();
      DebugLogService.instance.logError(
        LogCategory.general,
        'Character cleanup failed for "$charName"',
        e,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: Text(
              "Couldn't safely remove $charName. The deletion was rolled "
              'back; check your connection and try again.',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }
      return;
    }

    try {
      // Through the saver: an earlier edit that is still waiting to be stored
      // must not come after this one and bring the character back.
      await scriptSaver.change(
        production,
        (script) => _scriptWithoutCharacter(script, charName),
      );
    } catch (e) {
      await restoreDependencies();
      DebugLogService.instance.logError(
        LogCategory.general,
        'Script persistence failed while deleting "$charName"',
        e,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              "The character couldn't be saved as deleted, so the operation "
              'was rolled back.',
            ),
            duration: Duration(seconds: 6),
          ),
        );
      }
      return;
    }

    // The production-scoped repository operation always completes. Only
    // provider/UI updates depend on this production still being current.
    if (productionState.state?.id == production.id) {
      try {
        await castNotifier.loadForProduction(production.id);
      } catch (e) {
        DebugLogService.instance.logError(
          LogCategory.general,
          'Cast provider refresh failed after deleting "$charName"',
          e,
        );
      }
    }
  }

  ParsedScript _scriptWithoutCharacter(ParsedScript script, String charName) {
    final updatedLines = <ScriptLine>[];
    for (final line in script.lines) {
      if (line.lineType != LineType.dialogue &&
          line.lineType != LineType.song) {
        updatedLines.add(line);
        continue;
      }

      if (line.multiCharacters.contains(charName)) {
        final remaining = line.multiCharacters
            .where((name) => name != charName)
            .toList();
        if (remaining.isEmpty) continue;
        updatedLines.add(
          line.copyWith(
            character: remaining.join(', '),
            multiCharacters: remaining.length == 1 ? const [] : remaining,
          ),
        );
        continue;
      }

      if (line.character != charName) updatedLines.add(line);
    }

    return rebuildScript(script, updatedLines);
  }
}

/// The voice, gender and dialect chosen for some characters, to put back when
/// a change to those characters fails or is undone.
class _CharacterSettings {
  _CharacterSettings._(this.names, this.voices, this.genders, this.locales);

  final List<String> names;
  final Map<String, CharacterVoiceConfig> voices;
  final Map<String, CharacterGender> genders;
  final Map<String, String> locales;

  static Future<_CharacterSettings> read(
    String productionId,
    List<String> names,
  ) async {
    final service = VoiceConfigService.instance;
    return _CharacterSettings._(
      names,
      await service.getOverrides(productionId),
      await service.getGenders(productionId),
      await service.getLocales(productionId),
    );
  }

  Future<void> restore(String productionId) async {
    final service = VoiceConfigService.instance;
    for (final name in names) {
      await service.removeCharacterSettings(productionId, name);
      final voice = voices[name];
      if (voice != null) await service.setOverride(productionId, voice);
      final gender = genders[name];
      if (gender != null) await service.setGender(productionId, name, gender);
      final locale = locales[name];
      if (locale != null) await service.setLocale(productionId, name, locale);
    }
  }
}
