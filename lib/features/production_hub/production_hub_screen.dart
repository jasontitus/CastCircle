import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/responsive.dart';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/theme/app_theme.dart';
import '../../data/models/production_models.dart';
import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/model_manager.dart';
import '../../data/services/model_download_service.dart';
import '../../data/services/script_export.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/tts_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../providers/production_providers.dart';
import '../../providers/script_saver.dart';
import '../cast_manager/cloud_cast.dart';
import '../cast_manager/share_production.dart';
import '../home/home_screen.dart' show isOwnProduction;
import '../rehearsal/rehearsal_labels.dart';
import '../script_editor/cloud_sync_dialog.dart';
import '../settings/settings_screen.dart';
import '../../core/toast.dart';
import 'cloud_script.dart';

class ProductionHubScreen extends ConsumerStatefulWidget {
  const ProductionHubScreen({super.key});

  @override
  ConsumerState<ProductionHubScreen> createState() =>
      _ProductionHubScreenState();
}

class _ProductionHubScreenState extends ConsumerState<ProductionHubScreen> {
  bool _checkedModels = false;
  bool _modelsReady = false;
  bool _modelDownloadStarted = false;
  bool _modelDownloadErrorShown = false;
  String? _filterAct;

  @override
  void initState() {
    super.initState();
    _checkModels();
    _loadSavedCharacter();
    ModelDownloadService.instance.addListener(_onModelDownloadState);
  }

  @override
  void dispose() {
    ModelDownloadService.instance.removeListener(_onModelDownloadState);
    super.dispose();
  }

  void _onModelDownloadState() {
    if (!mounted ||
        !_modelDownloadStarted ||
        _modelsReady ||
        Platform.isAndroid) {
      return;
    }
    final service = ModelDownloadService.instance;
    final files = ModelDownloadService.availableModels
        .where((model) => model.subdir == 'kokoro_mlx')
        .toList();
    final ready = files.every(
      (model) => service.getState(model.id).status == ModelStatus.downloaded,
    );
    final error = files
        .map((model) => service.getState(model.id).errorMessage)
        .whereType<String>()
        .firstOrNull;
    if (ready) {
      setState(() {
        _modelsReady = true;
        _modelDownloadStarted = false;
      });
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(content: Text('AI models downloaded — rehearsal ready')),
      );
    } else if (error != null && !_modelDownloadErrorShown) {
      _modelDownloadErrorShown = true;
      _showDownloadFailed(error);
    }
  }

  void _showDownloadFailed(Object error) {
    DebugLogService.instance.logError(
      LogCategory.ai,
      'Voice download from the hub failed',
      error,
    );
    ScaffoldMessenger.of(context).showAutoToast(
      const SnackBar(
        content: Text(
          'The voices couldn\'t be downloaded. Check your connection, then tap '
          'the banner to try again.',
        ),
        duration: Duration(seconds: 6),
      ),
    );
  }

  Future<void> _startModelDownloads() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('models_auto_download_ok', true);
    if (!mounted) return;
    setState(() {
      _modelDownloadStarted = true;
      _modelDownloadErrorShown = false;
    });
    ScaffoldMessenger.of(
      context,
    ).showAutoToast(const SnackBar(content: Text('AI model download started')));

    try {
      if (Platform.isAndroid) {
        await ModelManager.instance.downloadKokoro();
        await TtsService.instance.tryLoadKokoro();
        await ModelDownloadService.instance.downloadLiveAsr();
        final ready = await ModelManager.instance.isAllReady();
        if (mounted) {
          setState(() {
            _modelsReady = ready;
            _modelDownloadStarted = !ready;
          });
          if (ready) {
            ScaffoldMessenger.of(context).showAutoToast(
              const SnackBar(
                content: Text('AI models downloaded — rehearsal ready'),
              ),
            );
          }
        }
        return;
      }
      for (final model in ModelDownloadService.availableModels.where(
        (model) => model.subdir == 'kokoro_mlx',
      )) {
        await ModelDownloadService.instance.download(model);
      }
    } catch (error) {
      if (!mounted) return;
      _modelDownloadErrorShown = true;
      _showDownloadFailed(error);
    }
  }

  Future<void> _loadSavedCharacter() async {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('rehearsal_character_${production.id}');
    if (saved != null && mounted) {
      final script = ref.read(currentScriptProvider);
      if (script != null && script.characters.any((c) => c.name == saved)) {
        ref.read(rehearsalCharacterProvider.notifier).state = saved;
        return;
      }
    }

    // Fallback: auto-select from cast membership
    if (!mounted) return;
    final script = ref.read(currentScriptProvider);
    final part = script == null ? null : _myParts(script).firstOrNull;
    if (part != null) _chooseCharacter(part);
  }

  /// The parts this person holds in [script], in script order.
  List<String> _myParts(ParsedScript script) {
    final held = partsHeldBy(
      SupabaseService.instance.currentUser?.id,
      ref.read(castMembersProvider),
    );
    return [
      for (final character in script.characters)
        if (held.contains(character.name)) character.name,
    ];
  }

  void _chooseCharacter(String? character) {
    ref.read(rehearsalCharacterProvider.notifier).state = character;
    _saveCharacterChoice(character);
  }

  Future<void> _saveCharacterChoice(String? character) async {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (character != null) {
      await prefs.setString('rehearsal_character_${production.id}', character);
    } else {
      await prefs.remove('rehearsal_character_${production.id}');
    }
  }

  Future<void> _checkModels() async {
    // Screenshot mode: pretend models are ready so the banner/prompt is hidden.
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('screenshot_mode') == true) {
      if (mounted) {
        setState(() {
          _checkedModels = true;
          _modelsReady = true;
        });
      }
      return;
    }

    final ready = await ModelManager.instance.isAllReady();
    if (mounted) {
      setState(() {
        _checkedModels = true;
        _modelsReady = ready;
      });

      if (!ready) {
        // Ask once. After "Later" the banner is reminder enough.
        if (!Platform.isMacOS && prefs.getBool(_promptedForModelsKey) != true) {
          Future.delayed(const Duration(milliseconds: 500), () {
            if (mounted && !_modelsReady) _showModelPrompt();
          });
        }
      }
    }
  }

  static const _promptedForModelsKey = 'hub_model_prompt_answered';

  Future<void> _showModelPrompt() async {
    await showDialog<void>(
      context: context,
      builder: (context) => ModelDownloadPrompt(
        isAndroid: Platform.isAndroid,
        onDownload: () => unawaited(_startModelDownloads()),
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_promptedForModelsKey, true);
  }

  @override
  Widget build(BuildContext context) {
    final production = ref.watch(currentProductionProvider);
    final script = ref.watch(currentScriptProvider);
    final myCharacter = ref.watch(rehearsalCharacterProvider);

    if (production == null) {
      debugPrint(
        'ProductionHub.build: production is NULL — showing placeholder',
      );
      return Scaffold(
        appBar: AppBar(title: const Text('Production')),
        body: const Center(child: Text('No production selected')),
      );
    }

    final hasScript = script != null && script.lines.isNotEmpty;
    // The script or the cast list can arrive after this screen opened.
    ref.listen(currentScriptProvider, (previous, next) {
      if (previous == null && next != null) _loadSavedCharacter();
    });
    ref.listen(castMembersProvider, (previous, next) {
      if (ref.read(rehearsalCharacterProvider) == null) _loadSavedCharacter();
    });
    final canShare =
        SupabaseService.instance.isSignedIn && canShareWithCast(production);

    return ResponsiveScaffold(
      appBar: AppBar(
        title: Text(production.title),
        actions: [
          if (canShare)
            IconButton(
              icon: const Icon(Icons.group_add_outlined),
              tooltip: 'Share with a cast',
              onPressed: () => offerToShareWithCast(context, ref, production),
            ),
          IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Back to productions',
            onPressed: () => context.go('/'),
          ),
        ],
      ),
      drawer: _buildDrawer(context, hasScript),
      body: hasScript
          ? _buildMergedHub(context, script, myCharacter)
          : _buildNoScriptView(context, production),
    );
  }

  // ── Merged hub: character + mode + scenes ─────────────

  /// The controls stay put above the scene list where there is room. In
  /// landscape, on a small screen or with large text they would leave the
  /// list no space, so there everything scrolls together.
  Widget _buildMergedHub(
    BuildContext context,
    ParsedScript script,
    String? myCharacter,
  ) {
    final sceneList = _buildSceneList(context, script, myCharacter);
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 14 * 1.3;
    return LayoutBuilder(
      builder: (context, constraints) {
        final header = _buildHeader(
          context,
          script,
          myCharacter,
          roomForIcons: constraints.maxWidth >= 360 && !largeText,
          stackModes: largeText && constraints.maxWidth < 480,
        );
        if (constraints.maxHeight < 520 || largeText) {
          return CustomScrollView(
            slivers: [
              SliverToBoxAdapter(child: header),
              SliverPadding(
                padding: const EdgeInsets.all(16),
                sliver: sceneList,
              ),
            ],
          );
        }
        return Column(
          children: [
            header,
            Expanded(
              child: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.all(16),
                    sliver: sceneList,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  /// Model banner, part, mode and act filter.
  Widget _buildHeader(
    BuildContext context,
    ParsedScript script,
    String? myCharacter, {
    required bool roomForIcons,
    required bool stackModes,
  }) {
    final theme = Theme.of(context);
    final mode = ref.watch(rehearsalModeProvider);
    final hideLines = ref.watch(hideMyLinesProvider);
    ref.watch(castMembersProvider);
    final myParts = _myParts(script);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Model download banner ──
        if (_checkedModels && !_modelsReady)
          Material(
            color: theme.colorScheme.tertiaryContainer,
            child: InkWell(
              onTap: () async {
                await context.push('/ai-models');
                _checkModels();
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.download,
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _modelDownloadStarted
                            ? 'Voices are downloading. Tap to see progress'
                            : 'Character voices aren\'t downloaded yet. Tap to get them',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.chevron_right,
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                  ],
                ),
              ),
            ),
          ),

        // ── Pinned controls ──
        Material(
          color: theme.colorScheme.surfaceContainerHighest,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Character dropdown (hidden in listen mode)
                if (mode != RehearsalMode.readthrough)
                  DropdownButtonFormField<String>(
                    // Rebuild when the part is chosen elsewhere (chips, picker).
                    key: ValueKey(myCharacter),
                    value: script.characters.any((c) => c.name == myCharacter)
                        ? myCharacter
                        : null,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 12,
                      ),
                      hintText: 'Select your character',
                      labelText: 'I am rehearsing as',
                      isDense: true,
                    ),
                    items: script.characters.map((char) {
                      final color = AppTheme.colorForCharacter(char.colorIndex);
                      return DropdownMenuItem(
                        value: char.name,
                        child: Row(
                          children: [
                            CircleAvatar(backgroundColor: color, radius: 8),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                char.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${char.lineCount} lines',
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                    onChanged: _chooseCharacter,
                  ),
                // Someone who doubles switches between their parts here.
                if (mode != RehearsalMode.readthrough &&
                    myParts.length > 1) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('Your parts:', style: theme.textTheme.bodySmall),
                      for (final part in myParts)
                        ChoiceChip(
                          label: Text(part),
                          selected: part == myCharacter,
                          onSelected: (_) => _chooseCharacter(part),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                // Mode toggle + fast mode
                Row(
                  children: [
                    Expanded(
                      child: SegmentedButton<RehearsalMode>(
                        direction: stackModes ? Axis.vertical : Axis.horizontal,
                        segments: [
                          for (final (value, icon) in const [
                            (
                              RehearsalMode.readthrough,
                              Icons.play_circle_outline,
                            ),
                            (
                              RehearsalMode.sceneReadthrough,
                              Icons.playlist_play,
                            ),
                            (RehearsalMode.cuePractice, Icons.skip_next),
                          ])
                            ButtonSegment(
                              value: value,
                              label: Text(
                                rehearsalModeLabel(value),
                                style: const TextStyle(fontSize: 12),
                              ),
                              icon: roomForIcons ? Icon(icon, size: 18) : null,
                            ),
                        ],
                        showSelectedIcon: roomForIcons,
                        selected: {mode},
                        onSelectionChanged: (selected) {
                          ref.read(rehearsalModeProvider.notifier).state =
                              selected.first;
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    // Fast mode toggle (lightning bolt)
                    IconButton(
                      icon: Icon(
                        Icons.bolt,
                        color: ref.watch(fastModeEnabledProvider)
                            ? Colors.amber
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      tooltip: ref.watch(fastModeEnabledProvider)
                          ? 'Fast mode ON'
                          : 'Fast mode OFF',
                      onPressed: () {
                        ref.read(fastModeEnabledProvider.notifier).state = !ref
                            .read(fastModeEnabledProvider);
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  _modeDescription(mode),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                // Hide my lines switch
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Hide my lines'),
                  value: hideLines,
                  onChanged: (v) =>
                      ref.read(hideMyLinesProvider.notifier).state = v,
                ),
              ],
            ),
          ),
        ),

        // ── Act filter chips ──
        if (script.acts.length > 1)
          // Not a fixed height: the chips grow with the text size.
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                FilterChip(
                  label: const Text('All Acts'),
                  labelStyle: _chipLabelStyle(theme, _filterAct == null),
                  selected: _filterAct == null,
                  onSelected: (_) => setState(() => _filterAct = null),
                ),
                const SizedBox(width: 8),
                ...script.acts.map(
                  (act) => Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilterChip(
                      label: Text(act),
                      labelStyle: _chipLabelStyle(theme, _filterAct == act),
                      selected: _filterAct == act,
                      onSelected: (_) => setState(
                        () => _filterAct = _filterAct == act ? null : act,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Map<String, (int, int)>? _sceneCountsCache;
  (List<ScriptLine>, List<ScriptScene>, String?)? _sceneCountsKey;

  /// scene.id → (dialogue count, my-line count), one pass per scene.
  Map<String, (int, int)> _memoSceneCounts(
    ParsedScript script,
    String? myCharacter,
  ) {
    final key = (script.lines, script.scenes, myCharacter);
    if (_sceneCountsCache != null &&
        identical(_sceneCountsKey?.$1, key.$1) &&
        identical(_sceneCountsKey?.$2, key.$2) &&
        _sceneCountsKey?.$3 == key.$3) {
      return _sceneCountsCache!;
    }
    final counts = <String, (int, int)>{};
    for (final scene in script.scenes) {
      var dialogue = 0, mine = 0;
      for (final l in script.linesInScene(scene)) {
        if (l.lineType != LineType.dialogue) continue;
        dialogue++;
        if (myCharacter != null && l.isForCharacter(myCharacter)) mine++;
      }
      counts[scene.id] = (dialogue, mine);
    }
    _sceneCountsKey = key;
    return _sceneCountsCache = counts;
  }

  Widget _buildSceneList(
    BuildContext context,
    ParsedScript script,
    String? myCharacter,
  ) {
    var scenes = script.scenes;

    if (_filterAct != null) {
      scenes = scenes.where((s) => s.act == _filterAct).toList();
    }

    if (scenes.isEmpty) {
      return const SliverToBoxAdapter(
        child: Center(child: Text('No scenes detected')),
      );
    }

    // Hoisted out of itemBuilder: an indexWhere over the cast per character
    // chip made each visible row O(sceneChars × castSize).
    final charIndexByName = {
      for (var i = 0; i < script.characters.length; i++)
        script.characters[i].name: i,
    };

    // Per-scene dialogue/my-line counts, memoized on (lines, character):
    // linesInScene sublists the script per visible row, re-running on every
    // list rebuild (mode toggles, filters) — O(sceneSize) allocation per row.
    final sceneCounts = _memoSceneCounts(script, myCharacter);

    return SliverList.builder(
      itemCount: scenes.length,
      itemBuilder: (context, index) {
        final scene = scenes[index];
        final isMyScene =
            myCharacter != null && scene.characters.contains(myCharacter);
        final (totalDialogue, myLineCount) = sceneCounts[scene.id] ?? (0, 0);

        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _startScene(script, scene),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: isMyScene
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(
                            context,
                          ).colorScheme.outline.withValues(alpha: 0.3),
                    width: 4,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          scene.sceneName,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                      if (isMyScene)
                        Chip(
                          label: Text('$myLineCount lines'),
                          backgroundColor: Theme.of(
                            context,
                          ).colorScheme.primaryContainer,
                          labelStyle: TextStyle(
                            color: Theme.of(
                              context,
                            ).colorScheme.onPrimaryContainer,
                            fontSize: 12,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                    ],
                  ),
                  if (scene.location.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          Icons.place,
                          size: 14,
                          color: Theme.of(
                            context,
                          ).colorScheme.onSurface.withValues(alpha: 0.5),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            scene.location,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  // Character chips
                  Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: scene.characters.map((charName) {
                      final charIdx = charIndexByName[charName] ?? -1;
                      final color = charIdx >= 0
                          ? AppTheme.colorForCharacter(charIdx)
                          : Colors.grey;
                      final isMe = charName == myCharacter;
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: isMe
                              ? color.withValues(alpha: 0.3)
                              : color.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(12),
                          border: isMe
                              ? Border.all(color: color, width: 1.5)
                              : null,
                        ),
                        child: Text(
                          charName,
                          style: TextStyle(
                            fontSize: 11,
                            color: color,
                            fontWeight: isMe
                                ? FontWeight.bold
                                : FontWeight.normal,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '$totalDialogue lines total',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static String _modeDescription(RehearsalMode mode) => switch (mode) {
    RehearsalMode.readthrough => 'Hear the whole scene, your lines included.',
    RehearsalMode.sceneReadthrough =>
      'Hear everyone else, and say your lines when they come up.',
    RehearsalMode.cuePractice => 'Only your lines and the one before each.',
  };

  /// The Material default leaves an unselected chip too faint to read.
  static TextStyle _chipLabelStyle(ThemeData theme, bool selected) => TextStyle(
    color: selected
        ? theme.colorScheme.onSecondaryContainer
        : theme.colorScheme.onSurface,
  );

  Future<void> _startScene(ParsedScript script, ScriptScene scene) async {
    final character = ref.read(rehearsalCharacterProvider);
    final hasPart = script.characters.any((c) => c.name == character);
    // Without a part the scene would play straight past the actor's lines.
    if (!hasPart &&
        ref.read(rehearsalModeProvider) != RehearsalMode.readthrough) {
      final choice = await _askWhoIsPlaying(script, scene);
      if (choice == null || !mounted) return;
      if (choice.isEmpty) {
        ref.read(rehearsalModeProvider.notifier).state =
            RehearsalMode.readthrough;
      } else {
        _chooseCharacter(choice);
      }
    }
    ref.read(selectedSceneProvider.notifier).state = scene;
    context.push('/rehearsal');
  }

  /// A character name, '' for "Just listen", or null if dismissed.
  Future<String?> _askWhoIsPlaying(ParsedScript script, ScriptScene scene) {
    final myParts = _myParts(script);
    final others = script.characters
        .map((c) => c.name)
        .where((name) => !myParts.contains(name));
    final names = [
      ...myParts,
      ...others.where(scene.characters.contains),
      ...others.where((name) => !scene.characters.contains(name)),
    ];
    return showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: BoxConstraints(
        maxWidth: 560,
        maxHeight: MediaQuery.sizeOf(context).height * 0.8,
      ),
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Who are you playing?',
              style: Theme.of(sheet).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            ListTile(
              leading: const Icon(Icons.play_circle_outline),
              title: const Text('Just listen'),
              subtitle: const Text('Play the whole scene to me'),
              onTap: () => Navigator.pop(sheet, ''),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final name in names)
                    ListTile(
                      leading: Icon(
                        myParts.contains(name) ? Icons.star : Icons.person,
                      ),
                      title: Text(name),
                      subtitle: myParts.contains(name)
                          ? const Text('Your part')
                          : scene.characters.contains(name)
                          ? null
                          : const Text('Not in this scene'),
                      onTap: () => Navigator.pop(sheet, name),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Drawer (hamburger menu) ────────────────────────────

  /// On a phone the drawer is open and has to close first. On a wide screen it
  /// is a fixed sidebar: there is nothing to close, and popping would remove
  /// the hub itself.
  void _closeDrawerIfOpen(BuildContext drawerContext) {
    final scaffold = Scaffold.maybeOf(drawerContext);
    if (scaffold != null && scaffold.isDrawerOpen) scaffold.closeDrawer();
  }

  Widget _buildDrawer(BuildContext context, bool hasScript) {
    final production = ref.read(currentProductionProvider)!;
    final isSignedIn = SupabaseService.instance.isSignedIn;
    final mine = isOwnProduction(production);
    final cloudBacked = !isOnThisDeviceOnly(production);
    final colors = Theme.of(context).colorScheme;

    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          DrawerHeader(
            decoration: BoxDecoration(color: colors.primaryContainer),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Flexible(
                  child: Text(
                    production.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  mine ? 'Created by you' : 'You joined this production',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ],
            ),
          ),
          // ── Script Setup ──
          if (hasScript || mine) _drawerSection('Script'),
          if (!hasScript) ...[
            // Only the director adds the script. A joined actor who imported
            // one would get a private copy that matches nobody's recordings.
            if (mine)
              _drawerPage(Icons.upload_file, 'Import Script', '/import'),
          ] else ...[
            _drawerPage(
              Icons.edit_note,
              mine ? 'Edit Script' : 'Read Script',
              '/editor',
            ),
            _drawerPage(Icons.person_search, 'Characters', '/characters'),
            _drawerPage(Icons.auto_awesome_mosaic, 'Scenes', '/scenes'),
          ],
          if (hasScript || mine) const Divider(),
          // ── Cast & Recording ──
          _drawerSection('Cast & Recording'),
          _drawerPage(
            Icons.people_outline,
            mine ? 'Manage Cast' : 'Cast',
            '/cast',
          ),
          if (hasScript) ...[
            _drawerPage(Icons.mic, 'Record Lines', '/record'),
            _drawerPage(
              Icons.library_music,
              'Browse Recordings',
              '/recordings',
            ),
          ],
          const Divider(),
          // ── Cloud Sync ──
          if (isSignedIn && canShareWithCast(production)) ...[
            _drawerSection('Cloud'),
            _drawerItem(
              Icons.group_add_outlined,
              'Share with a cast',
              () => offerToShareWithCast(context, ref, production),
            ),
            const Divider(),
          ],
          if (isSignedIn && cloudBacked) ...[
            _drawerSection('Cloud'),
            if (mine)
              _drawerItem(
                Icons.cloud_upload,
                'Push Script to Cloud',
                () => _pushToCloud(context),
              ),
            _drawerItem(
              Icons.cloud_download,
              'Pull from Cloud',
              () => _syncFromCloud(context),
            ),
            const Divider(),
          ],
          // ── Export ──
          if (hasScript) ...[
            _drawerSection('Export'),
            _drawerItem(
              Icons.text_snippet,
              'Export as Text',
              () => _export(context, 'plain'),
            ),
            _drawerItem(
              Icons.article,
              'Export as Markdown',
              () => _export(context, 'markdown'),
            ),
            const Divider(),
          ],
          // ── Voices & History ──
          _drawerPage(
            Icons.record_voice_over,
            'Voice Preset & Config',
            '/voice-config',
          ),
          _drawerPage(Icons.history, 'Rehearsal History', '/history'),
          _drawerItem(Icons.smart_toy, 'AI Models', () async {
            await context.push('/ai-models');
            if (mounted) _checkModels();
          }),
          _drawerPage(Icons.settings, 'Settings', '/settings'),
        ],
      ),
    );
  }

  Widget _drawerPage(IconData icon, String label, String route) =>
      _drawerItem(icon, label, () => context.push(route));

  Widget _drawerSection(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: Theme.of(context).colorScheme.primary,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _drawerItem(IconData icon, String label, VoidCallback onTap) {
    return Builder(
      builder: (drawerContext) => ListTile(
        leading: Icon(icon),
        title: Text(label),
        dense: true,
        onTap: () {
          _closeDrawerIfOpen(drawerContext);
          onTap();
        },
      ),
    );
  }

  // ── No script state ────────────────────────────────────

  Widget _buildNoScriptView(BuildContext context, Production production) {
    final mine = isOwnProduction(production);
    final state = ref.watch(cloudScriptStateProvider(production.id));
    final checking = state == CloudScriptState.checking;
    final (title, detail) = mine
        ? ('No script imported yet', 'Import a script to start rehearsing.')
        : switch (state) {
            CloudScriptState.checking => (
              'Getting the script…',
              'It will open here as soon as it arrives.',
            ),
            CloudScriptState.none => (
              'No script yet',
              'Your director hasn\'t added the script yet. It will appear '
                  'here once they do.',
            ),
            _ => (
              'Couldn\'t load the script',
              'Check your connection and try again.',
            ),
          };
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.description_outlined,
              size: 80,
              color: theme.colorScheme.primary.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 24),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 24),
            if (mine)
              FilledButton.icon(
                onPressed: () => context.push('/import'),
                icon: const Icon(Icons.upload_file),
                label: const Text('Import Script'),
              )
            else
              FilledButton.icon(
                onPressed: checking
                    ? null
                    : () => pullCloudScript(ref, production),
                icon: checking
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
                label: Text(
                  state == CloudScriptState.none ? 'Check again' : 'Try again',
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ── Cloud sync actions ─────────────────────────────────

  Future<void> _pushToCloud(BuildContext context) async {
    try {
      await pushScriptToCloud(ref);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text('Script pushed to cloud'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Manual script push failed',
        e,
        stack,
      );
      // A conflict or a recorded line opens its own dialog.
      if (context.mounted && !ScriptSaver.isDecision(e)) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(
            content: Text(
              e is ScriptCloudException
                  ? e.message
                  : 'Couldn\'t send the script to your cast. It is saved on '
                        'this device. Check your connection and try again.',
            ),
          ),
        );
      }
    }
  }

  Future<void> _syncFromCloud(BuildContext context) async {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;

    try {
      final cloudLines = await readSharedScript(production.id);
      if (cloudLines.isEmpty) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showAutoToast(
            const SnackBar(content: Text('No script has been shared yet')),
          );
        }
        return;
      }

      final cloudScript = await buildParsedScriptWithCloudScenes(
        production.title,
        cloudLines,
        production.id,
      );
      final localScript = ref.read(currentScriptProvider);

      if (localScript != null &&
          diffScriptLines(
            localScript.lines,
            cloudScript.lines,
          ).every((diff) => diff.type == DiffType.unchanged)) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showAutoToast(
            const SnackBar(content: Text('You already have the latest script')),
          );
        }
        return;
      }

      var shouldReplaceLocal = true;
      if (localScript != null && context.mounted) {
        final choice = await showCloudSyncDialog(
          context: context,
          localLines: localScript.lines,
          cloudLines: cloudScript.lines,
        );
        shouldReplaceLocal = choice == true;
      }

      if (!shouldReplaceLocal) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showAutoToast(
            const SnackBar(content: Text('Kept the script on this device')),
          );
        }
        return;
      }

      if (ref.read(currentProductionProvider)?.id != production.id) return;
      ref.read(currentScriptProvider.notifier).state = cloudScript;
      // Local-only: this script just came FROM the cloud — persistScript
      // would push it straight back (an unnecessary delete+reinsert window
      // for the whole cast).
      await persistScriptLocally(ref, production.id, cloudScript);

      if (context.mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          SnackBar(content: Text('Loaded ${cloudLines.length} shared lines')),
        );
      }
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.network,
        'Manual script pull failed',
        e,
        stack,
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              'Couldn\'t load the shared script. Nothing here was changed. '
              'Check your connection and try again.',
            ),
          ),
        );
      }
    }
  }

  Future<void> _export(BuildContext context, String format) async {
    final script = ref.read(currentScriptProvider);
    final production = ref.read(currentProductionProvider);
    if (script == null || production == null) return;

    try {
      String content;
      String fileName;
      final safeName = production.title
          .replaceAll(RegExp(r'[^\w\s-]'), '')
          .replaceAll(RegExp(r'\s+'), '_')
          .toLowerCase();

      switch (format) {
        case 'markdown':
          content = ScriptExporter.toMarkdown(script);
          fileName = '$safeName.md';
        default:
          content = ScriptExporter.toPlainText(script);
          fileName = '$safeName.txt';
      }

      final dir = await getApplicationDocumentsDirectory();
      final exportDir = Directory(p.join(dir.path, 'exports'));
      if (!exportDir.existsSync()) {
        exportDir.createSync(recursive: true);
      }
      final filePath = p.join(exportDir.path, fileName);
      await File(filePath).writeAsString(content);

      if (!context.mounted) return;

      final box = context.findRenderObject() as RenderBox?;
      await Share.shareXFiles(
        [XFile(filePath, mimeType: 'text/plain')],
        text: 'CastCircle export: ${production.title}',
        sharePositionOrigin: box != null
            ? box.localToGlobal(Offset.zero) & box.size
            : Rect.zero,
      );
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Script export failed',
        e,
        stack,
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text('Couldn\'t export the script. Please try again.'),
        ),
      );
    }
  }
}

@visibleForTesting
class ModelDownloadPrompt extends StatelessWidget {
  const ModelDownloadPrompt({
    required this.isAndroid,
    required this.onDownload,
    super.key,
  });

  final bool isAndroid;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      icon: const Icon(Icons.smart_toy, size: 48),
      title: const Text('Download AI Models'),
      content: Text(
        isAndroid
            ? 'CastCircle uses on-device AI for natural-sounding voices and '
                  'to follow your lines as you speak during rehearsal. '
                  'Download the models now (one-time) for the best '
                  'experience.\n\n'
                  'Without them, rehearsal audio and live line matching '
                  'won\'t be available.'
            : 'CastCircle uses on-device AI for natural-sounding voices '
                  'during rehearsal. Download the voice models now (~180 MB, '
                  'one-time) for the best experience.\n\n'
                  'Without them, rehearsal audio won\'t be available.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Later'),
        ),
        FilledButton.icon(
          onPressed: () {
            Navigator.pop(context);
            onDownload();
          },
          icon: const Icon(Icons.download),
          label: const Text('Download Now'),
        ),
      ],
    );
  }
}
