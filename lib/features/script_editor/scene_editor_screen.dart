import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../core/responsive.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/script_models.dart';
import '../../providers/production_providers.dart';
import 'script_edit.dart';

const _uuid = Uuid();

/// Screen for editing scene boundaries, names, and locations.
///
/// Scenes are the primary unit actors use to organize rehearsal.
/// The organizer needs to:
/// 1. Review auto-detected scenes
/// 2. Split scenes that are too long
/// 3. Merge scenes that are too short
/// 4. Rename scenes and locations for clarity
/// 5. Add new scene breaks as the production evolves
class SceneEditorScreen extends ConsumerStatefulWidget {
  const SceneEditorScreen({super.key});

  @override
  ConsumerState<SceneEditorScreen> createState() => _SceneEditorScreenState();
}

class _SceneEditorScreenState extends ConsumerState<SceneEditorScreen> {
  @override
  void dispose() {
    // Undo belongs to this screen; don't leave it behind on the next one.
    scheduleMicrotask(ScriptUndo.withdraw);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);
    final canEdit = ref.watch(canEditScriptProvider);

    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Edit Scenes')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    // Hoisted: every scene card renders a chip per character, and an
    // indexWhere per chip made this O(scenes x chips x characters).
    final charIndexByName = {
      for (var i = 0; i < script.characters.length; i++)
        script.characters[i].name: i,
    };

    return Scaffold(
      appBar: AppBar(
        title: Text('Scenes (${script.scenes.length})'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.pop(),
        ),
        actions: [
          if (canEdit)
            IconButton(
              icon: const Icon(Icons.help_outline),
              tooltip: 'Scene break help',
              onPressed: () => _showSceneBreakHelp(context),
            ),
        ],
      ),
      body: Column(
        children: [
          if (!canEdit) const ScriptReadOnlyNotice(),
          Expanded(
            child: ContentConstraint(
              maxWidth: 720,
              // Plain ListView: scene order derives from line order, so the
              // ReorderableListView affordance was a lie — the drag animated and
              // then snapped back, doing nothing.
              child: ListView.builder(
                padding: const EdgeInsets.all(16),
                itemCount: script.scenes.length,
                itemBuilder: (context, index) {
                  final scene = script.scenes[index];
                  final sceneLines = script.linesInScene(scene);
                  final dialogueCount = sceneLines
                      .where((l) => l.lineType == LineType.dialogue)
                      .length;

                  return Card(
                    key: ValueKey(scene.id),
                    margin: const EdgeInsets.only(bottom: 12),
                    child: ExpansionTile(
                      leading: CircleAvatar(
                        backgroundColor: Theme.of(
                          context,
                        ).colorScheme.primaryContainer,
                        child: Text(
                          '${index + 1}',
                          style: TextStyle(
                            color: Theme.of(
                              context,
                            ).colorScheme.onPrimaryContainer,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      title: Text(
                        scene.sceneName,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (scene.location.isNotEmpty)
                            Text(
                              scene.location,
                              style: TextStyle(color: Colors.grey[400]),
                            ),
                          Text(
                            '$dialogueCount lines \u2022 ${scene.characters.length} characters',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                      children: [
                        // Character chips
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 4,
                          ),
                          child: Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: scene.characters.map((name) {
                              final charIdx = charIndexByName[name] ?? -1;
                              final color = charIdx >= 0
                                  ? AppTheme.colorForCharacter(charIdx)
                                  : Colors.grey;
                              return Chip(
                                label: Text(
                                  name,
                                  style: TextStyle(color: color, fontSize: 12),
                                ),
                                visualDensity: VisualDensity.compact,
                              );
                            }).toList(),
                          ),
                        ),
                        if (scene.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 4,
                            ),
                            child: Text(
                              scene.description,
                              style: TextStyle(
                                fontStyle: FontStyle.italic,
                                color: Colors.grey[400],
                                fontSize: 12,
                              ),
                            ),
                          ),
                        if (canEdit)
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: Wrap(
                              alignment: WrapAlignment.end,
                              children: [
                                TextButton.icon(
                                  icon: const Icon(Icons.edit, size: 16),
                                  label: const Text('Rename'),
                                  onPressed: () =>
                                      _renameScene(context, script, index),
                                ),
                                TextButton.icon(
                                  icon: const Icon(Icons.call_split, size: 16),
                                  label: const Text('Split'),
                                  onPressed: dialogueCount > 2
                                      ? () =>
                                            _splitScene(context, script, index)
                                      : null,
                                ),
                                if (index < script.scenes.length - 1)
                                  TextButton.icon(
                                    icon: const Icon(Icons.merge, size: 16),
                                    label: const Text('Merge Next'),
                                    onPressed: () =>
                                        _mergeScenes(context, script, index),
                                  ),
                              ],
                            ),
                          ),
                      ],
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

  /// Where [scene] is in the script as it is now. It may have been updated
  /// while a dialog was open; null, with a message, when the scene is gone.
  (ParsedScript, int)? _now(ScriptScene scene) {
    final script = ref.read(currentScriptProvider);
    final index = script?.scenes.indexWhere((s) => s.id == scene.id) ?? -1;
    if (script != null && index >= 0) return (script, index);
    sayScriptChanged(context);
    return null;
  }

  void _renameScene(BuildContext context, ParsedScript script, int sceneIndex) {
    final scene = script.scenes[sceneIndex];
    final nameController = TextEditingController(text: scene.sceneName);
    final locationController = TextEditingController(text: scene.location);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Rename Scene'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Scene name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: locationController,
              decoration: const InputDecoration(
                labelText: 'Location',
                border: OutlineInputBorder(),
                hintText: 'e.g., Longbourn, Netherfield Ball',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (_now(scene) case (final script, final index)) {
                _updateScene(
                  script,
                  index,
                  script.scenes[index].copyWith(
                    sceneName: nameController.text.trim(),
                    location: locationController.text.trim(),
                  ),
                );
              }
              Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void _splitScene(BuildContext context, ParsedScript script, int sceneIndex) {
    final scene = script.scenes[sceneIndex];
    final sceneLines = script.linesInScene(scene);
    final dialogueLines = sceneLines
        .where((l) => l.lineType == LineType.dialogue)
        .toList();

    // Default split at the midpoint
    var splitAt = dialogueLines.length ~/ 2;

    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          scrollable: true,
          title: const Text('Split Scene'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Split "${scene.sceneName}" into two scenes.'),
              const SizedBox(height: 16),
              Text('Split after line $splitAt of ${dialogueLines.length}'),
              Slider(
                value: splitAt.toDouble(),
                min: 1,
                max: (dialogueLines.length - 1).toDouble(),
                divisions: dialogueLines.length - 2,
                label: 'After line $splitAt',
                onChanged: (v) => setDialogState(() => splitAt = v.round()),
              ),
              const SizedBox(height: 8),
              // Show the split point
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'End of Scene A:',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      Text(
                        '${dialogueLines[splitAt - 1].character}: ${_truncate(dialogueLines[splitAt - 1].text, 50)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      const Divider(),
                      Text(
                        'Start of Scene B:',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      Text(
                        '${dialogueLines[splitAt].character}: ${_truncate(dialogueLines[splitAt].text, 50)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                if (_now(scene) case (final script, final index)) {
                  _performSplit(script, index, dialogueLines[splitAt].id);
                }
                Navigator.pop(context);
              },
              child: const Text('Split'),
            ),
          ],
        ),
      ),
    );
  }

  void _mergeScenes(BuildContext context, ParsedScript script, int sceneIndex) {
    final scene = script.scenes[sceneIndex];
    final nextScene = script.scenes[sceneIndex + 1];

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Merge Scenes'),
        content: Text(
          'Merge "${scene.sceneName}" and "${nextScene.sceneName}" into one scene?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final first = _now(scene);
              final second = first == null ? null : _now(nextScene);
              if (first != null && second != null) {
                if (second.$2 == first.$2 + 1) {
                  _performMerge(first.$1, first.$2);
                } else {
                  sayScriptChanged(this.context);
                }
              }
              Navigator.pop(context);
            },
            child: const Text('Merge'),
          ),
        ],
      ),
    );
  }

  void _showSceneBreakHelp(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Scene Break Help'),
        content: const Text(
          'To add a scene break, split the scene that contains the line where '
          'the next scene should start. Expand that scene below and choose '
          'Split, then move the slider to the correct dialogue line.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _updateScene(ParsedScript script, int index, ScriptScene updated) {
    final scenes = List<ScriptScene>.from(script.scenes);
    scenes[index] = updated;

    // Update scene tags on the lines too. start/endLineIndex are positions in
    // ParsedScript.lines (see linesInScene) — comparing them against
    // orderIndex, which stops matching the position as soon as a line is
    // inserted or deleted, retagged the wrong lines.
    final updatedLines = List<ScriptLine>.from(script.lines);
    if (updatedLines.isNotEmpty) {
      final start = updated.startLineIndex.clamp(0, updatedLines.length - 1);
      final end = (updated.endLineIndex + 1).clamp(start, updatedLines.length);
      for (var i = start; i < end; i++) {
        updatedLines[i] = updatedLines[i].copyWith(scene: updated.sceneName);
      }
    }

    applyScriptEdit(
      ref,
      ParsedScript(
        title: script.title,
        lines: updatedLines,
        characters: script.characters,
        scenes: scenes,
        rawText: script.rawText,
      ),
      undoMessage: 'Scene renamed',
    );
  }

  void _performSplit(
    ParsedScript script,
    int sceneIndex,
    String splitAtLineId,
  ) {
    final scene = script.scenes[sceneIndex];
    final scenes = List<ScriptScene>.from(script.scenes);

    // Find the line index in the full lines list
    final splitLineIdx = script.lines.indexWhere((l) => l.id == splitAtLineId);
    if (splitLineIdx < 0) return sayScriptChanged(context);

    // Scene bounds go stale as soon as lines are deleted in the script editor,
    // so endLineIndex + 1 can run past the list — clamp exactly the way
    // ParsedScript.linesInScene does instead of letting sublist throw.
    final start = scene.startLineIndex.clamp(0, script.lines.length - 1);
    final end = (scene.endLineIndex + 1).clamp(start, script.lines.length);
    final splitAt = splitLineIdx.clamp(start, end);

    // Get characters for each half
    final firstHalfLines = script.lines.sublist(start, splitAt);
    final secondHalfLines = script.lines.sublist(splitAt, end);

    final firstChars = <String>{};
    for (final line in firstHalfLines) {
      if (line.lineType != LineType.dialogue) continue;
      if (line.multiCharacters.isNotEmpty) {
        firstChars.addAll(line.multiCharacters);
      } else if (line.character.isNotEmpty) {
        firstChars.add(line.character);
      }
    }

    final secondChars = <String>{};
    for (final line in secondHalfLines) {
      if (line.lineType != LineType.dialogue) continue;
      if (line.multiCharacters.isNotEmpty) {
        secondChars.addAll(line.multiCharacters);
      } else if (line.character.isNotEmpty) {
        secondChars.add(line.character);
      }
    }

    // Replace the original with two scenes
    scenes.removeAt(sceneIndex);
    scenes.insert(
      sceneIndex,
      ScriptScene(
        id: _uuid.v4(),
        act: scene.act,
        sceneName: '${scene.sceneName} (Part 1)',
        location: scene.location,
        description: scene.description,
        // Write the clamped bounds back: the halves replace a scene whose
        // stored range may already have outlived the lines it points at.
        startLineIndex: start,
        endLineIndex: splitAt - 1,
        characters: firstChars.toList()..sort(),
      ),
    );
    scenes.insert(
      sceneIndex + 1,
      ScriptScene(
        id: _uuid.v4(),
        act: scene.act,
        sceneName: '${scene.sceneName} (Part 2)',
        location: scene.location,
        description: '',
        startLineIndex: splitAt,
        endLineIndex: end - 1,
        characters: secondChars.toList()..sort(),
      ),
    );

    applyScriptEdit(
      ref,
      ParsedScript(
        title: script.title,
        lines: script.lines,
        characters: script.characters,
        scenes: scenes,
        rawText: script.rawText,
      ),
      undoMessage: 'Scene split in two',
    );
  }

  void _performMerge(ParsedScript script, int sceneIndex) {
    final scene = script.scenes[sceneIndex];
    final nextScene = script.scenes[sceneIndex + 1];
    final scenes = List<ScriptScene>.from(script.scenes);

    // Merge characters
    final allChars = {...scene.characters, ...nextScene.characters};

    final merged = ScriptScene(
      id: _uuid.v4(),
      act: scene.act,
      sceneName: scene.sceneName,
      location: scene.location,
      description: scene.description,
      startLineIndex: scene.startLineIndex,
      endLineIndex: nextScene.endLineIndex,
      characters: allChars.toList()..sort(),
    );

    scenes.removeAt(sceneIndex + 1);
    scenes[sceneIndex] = merged;

    applyScriptEdit(
      ref,
      ParsedScript(
        title: script.title,
        lines: script.lines,
        characters: script.characters,
        scenes: scenes,
        rawText: script.rawText,
      ),
      undoMessage: 'Scenes merged',
    );
  }

  String _truncate(String text, int maxLen) {
    if (text.length <= maxLen) return text;
    return '${text.substring(0, maxLen - 3)}...';
  }
}
