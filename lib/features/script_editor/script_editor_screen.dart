import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../core/responsive.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/production_models.dart';
import '../../data/models/script_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/script_export.dart';
import '../../data/services/supabase_service.dart';
import '../../providers/production_providers.dart';
import '../cast_manager/share_production.dart' show isOnThisDeviceOnly;
import 'line_editor.dart';
import 'script_edit.dart';
import 'validation_panel.dart';
import '../../core/toast.dart';

@visibleForTesting
String scriptPersistOutcomeMessage(ScriptPersistStatus status) =>
    switch (status) {
      ScriptPersistStatus.nothingToSave => 'No script available to sync',
      ScriptPersistStatus.cloudSkipped =>
        'Script saved locally; cloud sync was skipped',
      ScriptPersistStatus.cloudSynced => 'Script synced to cloud',
      ScriptPersistStatus.cloudFailed =>
        'Script saved locally, but cloud sync failed',
    };

class ScriptEditorScreen extends ConsumerStatefulWidget {
  const ScriptEditorScreen({super.key});

  @override
  ConsumerState<ScriptEditorScreen> createState() => _ScriptEditorScreenState();
}

class _ScriptEditorScreenState extends ConsumerState<ScriptEditorScreen> {
  String? _selectedCharacter;
  bool _showDirections = true;
  bool _reorderMode = false;
  bool _showLowConfidenceOnly = false;
  String? _selectedLineId; // for tablet master-detail
  final _detailController = LineEditorController();

  @override
  void dispose() {
    // Undo belongs to this screen; don't leave it behind on the next one.
    scheduleMicrotask(ScriptUndo.withdraw);
    super.dispose();
  }

  /// Deterministic fallback path to the imported PDF, resolved from the current
  /// app Documents directory. The `scriptPath` stored on the production is an
  /// absolute path that can go stale across reinstalls (iOS rewrites the
  /// Documents container UUID), but the file lives at a stable relative
  /// location: `Documents/scripts/{productionId}.pdf`. We recover it here so the
  /// page viewer reappears for already-imported scripts. Null until resolved or
  /// when no file exists there.
  String? _resolvedPdfPath;

  @override
  void initState() {
    super.initState();
    _resolvePdfPath();
  }

  Future<void> _resolvePdfPath() async {
    final production = ref.read(currentProductionProvider);
    if (production == null) return;
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final candidate = p.join(docsDir.path, 'scripts', '${production.id}.pdf');
      if (File(candidate).existsSync() && mounted) {
        setState(() => _resolvedPdfPath = candidate);
      }
    } catch (_) {
      // Non-fatal — the viewer just stays hidden if we can't resolve a path.
    }
  }

  /// Returns a usable PDF path for the current production, preferring the
  /// persisted `scriptPath` when its file still exists, then falling back to the
  /// deterministic Documents location resolved in [_resolvePdfPath].
  String? _effectivePdfPath(Production? production) {
    final stored = production?.scriptPath;
    if (stored != null && File(stored).existsSync()) return stored;
    return _resolvedPdfPath;
  }

  @override
  Widget build(BuildContext context) {
    final script = ref.watch(currentScriptProvider);

    if (script == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Script Editor')),
        body: const Center(child: Text('No script loaded')),
      );
    }

    // Build character → color map
    final charColors = <String, Color>{};
    for (final char in script.characters) {
      charColors[char.name] = AppTheme.colorForCharacter(char.colorIndex);
    }

    // Memoized: every setState in this screen (filter chips, reorder mode,
    // tablet line select) re-ran both full-script scans. Keyed on the line
    // list identity + the three filter knobs.
    final filteredLines = _memoFilteredLines(script);
    final lowOcrCount = _memoLowOcrCount(script);
    final canEdit = ref.watch(canEditScriptProvider);
    final shown = ref.watch(currentProductionProvider);
    final waiting = ref.watch(productionCloudCreationProvider);
    final online =
        shown != null &&
        !isOnThisDeviceOnly(shown) &&
        !waiting.containsKey(shown.id);

    return Scaffold(
      appBar: AppBar(
        title: Text(script.title),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () => context.pop(),
        ),
        actions: [
          // The web editor only sees productions that are online.
          if (canEdit && online)
            IconButton(
              icon: const Icon(Icons.language),
              tooltip: 'Edit on web',
              onPressed: () {
                final production = ref.read(currentProductionProvider);
                final email = SupabaseService.instance.currentUser?.email ?? '';
                final productionName = production?.title ?? script.title;

                showDialog(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    icon: const Icon(Icons.desktop_windows, size: 40),
                    title: const Text('Edit on a Big Screen'),
                    content: Text(
                      'Editing scripts is easier with a real keyboard and mouse. '
                      'Share this link to open the web editor in any browser — '
                      'your script syncs automatically via the cloud.'
                      '${email.isNotEmpty ? '\n\nSign in as: $email' : ''}',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Not Now'),
                      ),
                      FilledButton.icon(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          await Future.delayed(
                            const Duration(milliseconds: 300),
                          );
                          final box = context.findRenderObject() as RenderBox?;
                          final origin = box != null
                              ? box.localToGlobal(Offset.zero) & box.size
                              : null;
                          final productionId = production?.id ?? '';
                          final url = productionId.isNotEmpty
                              ? 'https://castcircle-app.web.app?production=$productionId'
                              : 'https://castcircle-app.web.app';
                          final text =
                              'Edit "$productionName" on the web:\n'
                              '$url\n'
                              '${email.isNotEmpty ? '\nSign in with: $email' : ''}';
                          Share.share(
                            text,
                            subject: 'CastCircle: Edit $productionName',
                            sharePositionOrigin: origin,
                          );
                        },
                        icon: const Icon(Icons.share),
                        label: const Text('Share Link'),
                      ),
                    ],
                  ),
                );
              },
            ),
          if (canEdit)
            IconButton(
              icon: const Icon(Icons.cloud_upload_outlined),
              tooltip: 'Sync to cloud',
              onPressed: () async {
                String message;
                try {
                  final result = await persistScript(ref);
                  message = scriptPersistOutcomeMessage(result.status);
                } catch (_) {
                  message = 'Script could not be saved';
                }
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showAutoToast(
                  SnackBar(
                    content: Text(message),
                    duration: const Duration(seconds: 2),
                  ),
                );
              },
            ),
          IconButton(
            icon: Icon(
              _showDirections ? Icons.speaker_notes : Icons.speaker_notes_off,
              color: _showDirections ? null : Colors.grey,
            ),
            tooltip: _showDirections
                ? 'Hide stage directions'
                : 'Show stage directions',
            onPressed: () => setState(() => _showDirections = !_showDirections),
          ),
          if (canEdit)
            IconButton(
              icon: Icon(
                Icons.swap_vert,
                color: _reorderMode
                    ? Theme.of(context).colorScheme.primary
                    : null,
              ),
              tooltip: _reorderMode ? 'Done reordering' : 'Reorder lines',
              onPressed: () => setState(() => _reorderMode = !_reorderMode),
            ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            tooltip: 'More',
            onSelected: (action) {
              switch (action) {
                case 'validate':
                  showValidationPanel(context, script);
                case 'export_text':
                  _export(context, script, 'plain');
                case 'export_md':
                  _export(context, script, 'markdown');
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'validate',
                child: ListTile(
                  leading: Icon(Icons.checklist),
                  title: Text('Validate Script'),
                  dense: true,
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'export_text',
                child: ListTile(
                  leading: Icon(Icons.text_snippet),
                  title: Text('Export as Text'),
                  dense: true,
                ),
              ),
              const PopupMenuItem(
                value: 'export_md',
                child: ListTile(
                  leading: Icon(Icons.article),
                  title: Text('Export as Markdown'),
                  dense: true,
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (!canEdit) const ScriptReadOnlyNotice(),
          // Character filter chips
          SizedBox(
            height: 56,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              children: [
                FilterChip(
                  label: const Text('All'),
                  selected:
                      _selectedCharacter == null && !_showLowConfidenceOnly,
                  onSelected: (_) => setState(() {
                    _selectedCharacter = null;
                    _showLowConfidenceOnly = false;
                  }),
                ),
                const SizedBox(width: 8),
                if (lowOcrCount > 0)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilterChip(
                      avatar: Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: Colors.amber.shade700,
                      ),
                      label: Text('Low OCR ($lowOcrCount)'),
                      selected: _showLowConfidenceOnly,
                      selectedColor: Colors.amber.shade100,
                      onSelected: (_) => setState(() {
                        _showLowConfidenceOnly = !_showLowConfidenceOnly;
                        if (_showLowConfidenceOnly) _selectedCharacter = null;
                      }),
                    ),
                  ),
                ...script.characters.map(
                  (char) => Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilterChip(
                      avatar: CircleAvatar(
                        backgroundColor: charColors[char.name],
                        radius: 8,
                      ),
                      label: Text(char.name),
                      selected: _selectedCharacter == char.name,
                      onSelected: (_) => setState(() {
                        _selectedCharacter = _selectedCharacter == char.name
                            ? null
                            : char.name;
                      }),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          // Line count
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Text(
                  '${filteredLines.length} lines',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const Spacer(),
                if (_showLowConfidenceOnly)
                  Text(
                    'Showing low-confidence OCR lines',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Colors.amber.shade700,
                    ),
                  )
                else if (_selectedCharacter != null)
                  Text(
                    'Showing $_selectedCharacter only',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: charColors[_selectedCharacter],
                    ),
                  ),
              ],
            ),
          ),
          // Reorder mode banner
          if (_reorderMode)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              color: Theme.of(context).colorScheme.tertiaryContainer,
              child: Row(
                children: [
                  Icon(
                    Icons.swap_vert,
                    size: 16,
                    color: Theme.of(context).colorScheme.onTertiaryContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _canReorder
                          ? 'Long press and drag to reorder'
                          : 'Choose "All" above to reorder lines',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(
                          context,
                        ).colorScheme.onTertiaryContainer,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _reorderMode = false),
                    child: const Text('Done'),
                  ),
                ],
              ),
            ),
          // Script lines (with optional detail panel on tablets)
          Expanded(
            child: canEdit && _useDetailPanel(context)
                ? Row(
                    children: [
                      // Line list (left side)
                      Expanded(
                        flex: 3,
                        child: _buildLineList(
                          context,
                          script,
                          filteredLines,
                          charColors,
                          onTap: _selectLine,
                        ),
                      ),
                      const VerticalDivider(width: 1),
                      // Detail panel (right side)
                      Expanded(
                        flex: 2,
                        child: _selectedLineId != null
                            ? _buildDetailPanel(_selectedLineId!)
                            : Center(
                                child: Text(
                                  'Select a line to edit',
                                  style: TextStyle(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                      ),
                    ],
                  )
                : _buildLineList(
                    context,
                    script,
                    filteredLines,
                    charColors,
                    onTap: canEdit ? (line) => _editLine(context, line) : null,
                  ),
          ),
        ],
      ),
    );
  }

  /// A phone on its side is wide enough for the panel, but too low for it.
  static bool _useDetailPanel(BuildContext context) =>
      Responsive.isWide(context) && MediaQuery.sizeOf(context).height >= 480;

  Widget _buildLineList(
    BuildContext context,
    ParsedScript script,
    List<ScriptLine> lines,
    Map<String, Color> charColors, {
    required ValueChanged<ScriptLine>? onTap,
  }) {
    const padding = EdgeInsets.symmetric(horizontal: 16);
    if (_reorderMode && _canReorder) {
      return ReorderableListView.builder(
        padding: padding,
        itemCount: lines.length,
        onReorder: (oldIndex, newIndex) =>
            _reorderLines(script, lines, oldIndex, newIndex),
        itemBuilder: (context, index) => _buildLineCard(
          context,
          lines[index],
          charColors,
          key: ValueKey(lines[index].id),
          showDragHandle: true,
          onTap: onTap,
        ),
      );
    }
    return ListView.builder(
      padding: padding,
      itemCount: lines.length,
      itemBuilder: (context, index) =>
          _buildLineCard(context, lines[index], charColors, onTap: onTap),
    );
  }

  /// Lines can only be put in order while all of them are showing.
  bool get _canReorder => _selectedCharacter == null && !_showLowConfidenceOnly;

  /// Show [line] in the tablet panel, after saving what was typed there.
  void _selectLine(ScriptLine line) {
    if (line.id == _selectedLineId || !_detailController.commit()) return;
    setState(() => _selectedLineId = line.id);
  }

  Widget _buildDetailPanel(String lineId) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: PopScope(
        onPopInvokedWithResult: (didPop, _) {
          // Leaving the screen keeps what was typed.
          if (didPop) _detailController.commit();
        },
        child: LineEditor(
          key: ValueKey(lineId),
          lineId: lineId,
          controller: _detailController,
          screenRef: ref,
          pdfPath: _existingPdfPath(),
          closeAfterSave: false,
          onShowLine: (id) => setState(() => _selectedLineId = id),
          onClose: () => setState(() => _selectedLineId = null),
        ),
      ),
    );
  }

  /// The phone's version of the panel.
  void _editLine(BuildContext context, ScriptLine line) {
    var lineId = line.id;
    final controller = LineEditorController();
    final pdfPath = _existingPdfPath();
    final hasPage = pdfPath != null && line.sourcePage != null;

    showModalBottomSheet<Object?>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      // A drag would close the sheet even when the line can't be saved, and
      // fights the page viewer for every vertical pan. There are buttons, and
      // a tap outside.
      enableDrag: false,
      constraints: hasPage
          ? BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.92)
          : null,
      builder: (sheetContext) => StatefulBuilder(
        // Only Cancel drops what was typed. Tapping outside and Back save it
        // like the tablet does, or stay open to say why it can't be saved.
        builder: (sheetContext, setSheetState) => PopScope<Object?>(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && controller.commit()) Navigator.pop(sheetContext);
          },
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
              left: 16,
              right: 16,
              top: 8,
            ),
            child: LineEditor(
              key: ValueKey(lineId),
              lineId: lineId,
              controller: controller,
              screenRef: ref,
              pdfPath: pdfPath,
              onShowLine: (id) => setSheetState(() => lineId = id),
              onClose: () => Navigator.pop(sheetContext),
            ),
          ),
        ),
      ),
    );
  }

  String? _existingPdfPath() {
    final path = _effectivePdfPath(ref.read(currentProductionProvider));
    return path != null && File(path).existsSync() ? path : null;
  }

  List<ScriptLine>? _filteredCache;
  (List<ScriptLine>, String?, bool, bool)? _filteredKey;
  int _lowOcrCache = -1;
  List<ScriptLine>? _lowOcrKey;

  List<ScriptLine> _memoFilteredLines(ParsedScript script) {
    final key = (
      script.lines,
      _selectedCharacter,
      _showDirections,
      _showLowConfidenceOnly,
    );
    if (_filteredCache != null &&
        identical(_filteredKey?.$1, key.$1) &&
        _filteredKey?.$2 == key.$2 &&
        _filteredKey?.$3 == key.$3 &&
        _filteredKey?.$4 == key.$4) {
      return _filteredCache!;
    }
    _filteredKey = key;
    return _filteredCache = _filteredLines(script);
  }

  int _memoLowOcrCount(ParsedScript script) {
    if (_lowOcrCache >= 0 && identical(_lowOcrKey, script.lines)) {
      return _lowOcrCache;
    }
    _lowOcrKey = script.lines;
    return _lowOcrCache = script.lines.where(isLowOcr).length;
  }

  List<ScriptLine> _filteredLines(ParsedScript script) {
    // Single pass (runs per build over the whole script) — the staged
    // .where().toList() version materialized up to five intermediate lists.
    final char = _selectedCharacter;
    final out = <ScriptLine>[];
    var firstCharIndex = -1;
    for (final l in script.lines) {
      if (!_showDirections && l.lineType == LineType.stageDirection) continue;
      if (_showLowConfidenceOnly) {
        if (isLowOcr(l)) out.add(l);
        continue;
      }
      if (char != null) {
        final isChars = l.isForCharacter(char);
        if (!isChars &&
            l.lineType != LineType.header &&
            l.lineType != LineType.stageDirection) {
          continue;
        }
        if (isChars && firstCharIndex < 0) firstCharIndex = out.length;
      }
      out.add(l);
    }
    // Trim headers and stage directions that appear before the character's
    // first actual line so the view starts at relevant content.
    if (char != null && !_showLowConfidenceOnly && firstCharIndex > 0) {
      return out.sublist(firstCharIndex);
    }
    return out;
  }

  void _reorderLines(
    ParsedScript script,
    List<ScriptLine> filteredLines,
    int oldIndex,
    int newIndex,
  ) {
    if (newIndex > oldIndex) newIndex--;
    if (oldIndex == newIndex) return;

    // Work on the full line list
    final allLines = script.lines.toList();
    final movedLine = filteredLines[oldIndex];
    final targetLine = filteredLines[newIndex];

    // Find positions in the full list
    final fromIdx = allLines.indexWhere((l) => l.id == movedLine.id);
    final toIdx = allLines.indexWhere((l) => l.id == targetLine.id);
    if (fromIdx < 0 || toIdx < 0) return;

    // Move the line. Dropped into another scene, it becomes part of it.
    allLines.removeAt(fromIdx);
    final neighbours = [
      if (toIdx > 0) allLines[toIdx - 1],
      if (toIdx < allLines.length) allLines[toIdx],
    ];
    final sameScene = neighbours.any(
      (l) => l.act == movedLine.act && l.scene == movedLine.scene,
    );
    allLines.insert(
      toIdx,
      sameScene
          ? movedLine
          : movedLine.copyWith(
              act: neighbours.first.act,
              scene: neighbours.first.scene,
            ),
    );

    applyScriptEdit(
      ref,
      rebuildScript(script, [
        for (final (index, line) in allLines.indexed)
          line.copyWith(orderIndex: index),
      ]),
    );
  }

  Widget _buildLineCard(
    BuildContext context,
    ScriptLine line,
    Map<String, Color> charColors, {
    Key? key,
    bool showDragHandle = false,
    required ValueChanged<ScriptLine>? onTap,
  }) {
    final selected = _useDetailPanel(context) && _selectedLineId == line.id;
    final card = _buildLineContent(
      context,
      line,
      charColors,
      showDragHandle: showDragHandle,
    );
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected
            ? Theme.of(
                context,
              ).colorScheme.primaryContainer.withValues(alpha: 0.3)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: MergeSemantics(
          child: InkWell(
            onTap: onTap == null ? null : () => onTap(line),
            borderRadius: BorderRadius.circular(8),
            child: card,
          ),
        ),
      ),
    );
  }

  Widget _buildLineContent(
    BuildContext context,
    ScriptLine line,
    Map<String, Color> charColors, {
    required bool showDragHandle,
  }) {
    switch (line.lineType) {
      case LineType.header:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Text(
            line.text,
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
          ),
        );

      case LineType.stageDirection:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Card(
            color: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                line.text,
                style: TextStyle(
                  fontStyle: FontStyle.italic,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        );

      case LineType.dialogue:
      case LineType.song:
        final color =
            charColors[line.character] ?? Theme.of(context).colorScheme.primary;
        final hasLowConfidence = isLowOcr(line);
        return Container(
          decoration: hasLowConfidence
              ? BoxDecoration(
                  border: Border(
                    left: BorderSide(color: Colors.amber.shade700, width: 3),
                  ),
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Page:line reference
                SizedBox(
                  width: 42,
                  child: Text(
                    line.pageLineRef,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 10,
                      fontFeatures: [const FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                // Character color bar
                Container(
                  width: 3,
                  height: 20,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                // Content
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              line.character,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: color,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          if (hasLowConfidence) ...[
                            const SizedBox(width: 4),
                            Tooltip(
                              message:
                                  'OCR confidence: ${(line.ocrConfidence! * 100).toInt()}%',
                              child: Icon(
                                Icons.warning_amber_rounded,
                                size: 14,
                                color: Colors.amber.shade700,
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      if (line.stageDirection.isNotEmpty)
                        Text(
                          '(${line.stageDirection})',
                          style: TextStyle(
                            fontStyle: FontStyle.italic,
                            fontSize: 12,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      Text(line.text),
                    ],
                  ),
                ),
                if (showDragHandle)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(
                      Icons.drag_handle,
                      size: 20,
                      color: Theme.of(
                        context,
                      ).colorScheme.onSurface.withValues(alpha: 0.3),
                    ),
                  ),
              ],
            ),
          ),
        );
    }
  }

  Future<void> _export(
    BuildContext context,
    ParsedScript script,
    String format,
  ) async {
    try {
      String content;
      String fileName;

      switch (format) {
        case 'markdown':
          content = ScriptExporter.toMarkdown(script);
          fileName = '${_safeName(script.title)}.md';
          break;
        case 'character':
          content = ScriptExporter.toCharacterLines(
            script,
            _selectedCharacter!,
          );
          fileName =
              '${_safeName(script.title)}_${_safeName(_selectedCharacter!)}.txt';
          break;
        case 'cue':
          content = ScriptExporter.toCueScript(script, _selectedCharacter!);
          fileName =
              '${_safeName(script.title)}_${_safeName(_selectedCharacter!)}_cues.txt';
          break;
        default:
          content = ScriptExporter.toPlainText(script);
          fileName = '${_safeName(script.title)}.txt';
      }

      // Save to temp dir and share
      final dir = await getApplicationDocumentsDirectory();
      final exportDir = Directory(p.join(dir.path, 'exports'));
      if (!exportDir.existsSync()) {
        exportDir.createSync(recursive: true);
      }
      final filePath = p.join(exportDir.path, fileName);
      await File(filePath).writeAsString(content);

      if (!context.mounted) return;

      // Show share sheet — sharePositionOrigin required on iPad/iPhone
      final box = context.findRenderObject() as RenderBox?;
      await Share.shareXFiles(
        [XFile(filePath, mimeType: 'text/plain')],
        text: 'CastCircle export: ${script.title}',
        sharePositionOrigin: box != null
            ? box.localToGlobal(Offset.zero) & box.size
            : Rect.zero,
      );
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.error,
        'Script export failed',
        e,
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text("Couldn't export the script. Please try again."),
        ),
      );
    }
  }

  String _safeName(String name) {
    return name
        .replaceAll(RegExp(r'[^\w\s-]'), '')
        .replaceAll(RegExp(r'\s+'), '_')
        .toLowerCase();
  }
}
