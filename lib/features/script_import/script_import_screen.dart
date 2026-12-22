import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/responsive.dart';
import '../../data/models/script_models.dart';
import '../../data/models/production_models.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/paddle_ocr_channel.dart';
import '../../data/services/script_import_service.dart';
import '../../data/services/script_parser.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/voice_config_service.dart';
import '../../providers/production_providers.dart';
import '../script_editor/script_edit.dart' show voicesGoToCastProvider;
import 'ocr_review_screen.dart';
import '../../core/toast.dart';

class ScriptImportScreen extends ConsumerStatefulWidget {
  const ScriptImportScreen({super.key});

  @override
  ConsumerState<ScriptImportScreen> createState() => _ScriptImportScreenState();
}

class _ScriptImportScreenState extends ConsumerState<ScriptImportScreen> {
  late final ScriptImportService _service = ref.read(
    scriptImportServiceProvider,
  );
  bool _loading = false;

  /// A PDF is being read, which can take minutes and can be cancelled.
  bool _readingPdf = false;
  bool _cancelling = false;
  bool _saving = false;
  String? _error;
  ParsedScript? _preview;
  String? _importedPdfPath; // copy of the imported PDF for the page viewer

  /// True while [_importedPdfPath] points at the staging copy in the temp dir,
  /// i.e. before the user accepted the import. See [_commitStagedPdf].
  bool _pdfPendingCommit = false;
  bool _dialectSaving = false;
  String? _dialectError;
  String? _pendingDialect;
  int _dialectGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restorePendingDialect();
    });
  }

  @override
  void dispose() {
    if (_readingPdf) unawaited(_stopEngine());
    super.dispose();
  }

  Future<void> _restorePendingDialect() async {
    final production = ref.read(currentProductionProvider);
    if (production == null || !ref.read(voicesGoToCastProvider)) return;
    final generation = _dialectGeneration;
    try {
      final pending = await VoiceConfigService.instance
          .getPendingVoiceCloudSync(production.id);
      if (!mounted ||
          generation != _dialectGeneration ||
          pending?.locale == null) {
        return;
      }
      setState(() {
        _pendingDialect = pending!.locale;
        _dialectError = 'Dialect saved on this device but has not synced.';
      });
    } catch (_, stack) {
      if (!mounted || generation != _dialectGeneration) return;
      DebugLogService.instance.logError(
        LogCategory.error,
        'Pending dialect sync could not be read',
        null,
        stack,
      );
      setState(() {
        _dialectError = 'Pending dialect sync could not be read.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final production = ref.watch(currentProductionProvider);

    return PopScope(
      canPop: _preview == null && !_readingPdf,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(production?.title ?? 'Import Script'),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: 'Back',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ),
        body: _loading
            ? _buildLoading(context)
            : _preview != null
            ? _buildPreview(context)
            : _buildImportOptions(context),
      ),
    );
  }

  /// Back, while there is something to lose.
  Future<void> _leave() async {
    if (_saving) return; // on its way to the production already
    final leave = _readingPdf
        ? await _confirm(
            title: 'Stop reading this PDF?',
            message: "You'll need to start again from the first page.",
            keep: 'Keep reading',
            discard: 'Stop',
          )
        : await _confirmDiscard();
    if (leave && mounted) context.pop();
  }

  Future<bool> _confirmDiscard() => _confirm(
    title: 'Discard this import?',
    message: _importedPdfPath != null
        ? "You'll need to scan the PDF again."
        : "You'll need to choose the file again.",
    keep: 'Keep',
    discard: 'Discard',
  );

  Future<bool> _confirm({
    required String title,
    required String message,
    required String keep,
    required String discard,
  }) async {
    final discarded = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(discard),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(keep),
          ),
        ],
      ),
    );
    return discarded ?? false;
  }

  Future<void> _chooseDifferentFile() async {
    if (!await _confirmDiscard() || !mounted) return;
    setState(() {
      _preview = null;
      _error = null;
      // Drop the staged PDF too, or a following text import would commit the
      // abandoned PDF as this script's source.
      _importedPdfPath = null;
      _pdfPendingCommit = false;
    });
  }

  /// Stop the PDF import. [_pickPdfFile] goes back to the file choices once
  /// the page that was being read is finished.
  void _cancelReading() {
    setState(() => _cancelling = true);
    unawaited(_stopEngine());
  }

  Future<void> _stopEngine() async {
    try {
      await _service.cancelActiveOcr();
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Cancelling the PDF import failed',
        e,
      );
    }
  }

  /// Back to the file choices, with [message]. The details of [error] are for
  /// the debug log only.
  void _importFailed(String message, Object error, [StackTrace? stack]) {
    DebugLogService.instance.logError(
      LogCategory.general,
      'Script import failed',
      error,
      stack,
    );
    if (!mounted) return;
    setState(() {
      _error = message;
      _loading = false;
    });
  }

  /// Loading view. Reading a scanned PDF can take a while, so show the page
  /// it is on, whichever engine reads it, and not a spinner that looks frozen.
  Widget _buildLoading(BuildContext context) {
    return Center(
      child: ValueListenableBuilder<OcrProgress?>(
        valueListenable: _service.ocrProgress,
        builder: (context, ocr, _) {
          final reading = ocr != null && ocr.total > 0;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (reading)
                SizedBox(
                  width: 220,
                  child: LinearProgressIndicator(value: ocr.page / ocr.total),
                )
              else
                const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                _cancelling
                    ? 'Stopping after this page…'
                    : reading
                    ? 'Reading page ${ocr.page} of ${ocr.total}…'
                    : (_readingPdf ? 'Reading PDF…' : 'Reading script…'),
                textAlign: TextAlign.center,
              ),
              if (_readingPdf) ...[
                const SizedBox(height: 16),
                OutlinedButton(
                  onPressed: _cancelling ? null : _cancelReading,
                  child: const Text('Cancel'),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildImportOptions(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.description_outlined,
                size: 80,
                color: Theme.of(
                  context,
                ).colorScheme.primary.withValues(alpha: 0.5),
              ),
              const SizedBox(height: 24),
              Text(
                'Import Your Script',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 8),
              Text(
                'Choose a PDF or a text file. Scanned PDFs work too.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 32),
              FilledButton.icon(
                onPressed: _pickPdfFile,
                icon: const Icon(Icons.picture_as_pdf),
                label: const Text('Import PDF'),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _pickTextFile,
                icon: const Icon(Icons.upload_file),
                label: const Text('Import Text File'),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _pickMarkdownFile,
                icon: const Icon(Icons.article),
                label: const Text('Import Markdown'),
              ),
              if (_error != null) ...[
                const SizedBox(height: 24),
                Card(
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      children: [
                        Icon(
                          Icons.error_outline,
                          color: Theme.of(context).colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // (dialogue, review, notScript) counts in one pass, memoized on the line
  // list identity — three separate full scans re-ran on every preview
  // setState (dialect taps, the _saving toggles).
  (List<ScriptLine>, int, int, int)? _previewCounts;
  (int, int, int) _countsFor(ParsedScript script) {
    final cached = _previewCounts;
    if (cached != null && identical(cached.$1, script.lines)) {
      return (cached.$2, cached.$3, cached.$4);
    }
    var dialogue = 0, review = 0, notScript = 0;
    for (final l in script.lines) {
      if (l.lineType == LineType.dialogue) dialogue++;
      switch (l.reviewStatus) {
        case OcrReviewStatus.review:
          review++;
        case OcrReviewStatus.likelyNotScript:
          notScript++;
        case OcrReviewStatus.ok:
          break;
      }
    }
    _previewCounts = (script.lines, dialogue, review, notScript);
    return (dialogue, review, notScript);
  }

  Widget _buildPreview(BuildContext context) {
    final script = _preview!;
    final (dialogueCount, _, _) = _countsFor(script);

    return Column(
      children: [
        // Everything but the buttons scrolls: sideways, or with large text,
        // the parts above the list fill the screen by themselves.
        Expanded(
          child: ListView(
            children: [
              // Stats bar
              Container(
                padding: const EdgeInsets.all(16),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    _statBadge(context, '$dialogueCount', 'Lines'),
                    _statBadge(
                      context,
                      '${script.characters.length}',
                      'Characters',
                    ),
                    _statBadge(context, '${script.acts.length}', 'Acts'),
                  ],
                ),
              ),
              // Dialect selector
              _buildDialectSelector(context),
              // OCR review banner (only when low-OCR lines were detected)
              _buildReviewBanner(context, script),
              // Character list
              ContentConstraint(
                maxWidth: 720,
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Characters Found',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    ...script.characters.map(
                      (char) => ListTile(
                        leading: CircleAvatar(
                          backgroundColor: _colorForIndex(char.colorIndex),
                          radius: 16,
                          child: Text(
                            char.name[0],
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                            ),
                          ),
                        ),
                        title: Text(char.name),
                        trailing: Text('${char.lineCount} lines'),
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      'Script Preview',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    ...script.lines
                        .take(30)
                        .map((line) => _buildLinePreview(line)),
                    if (script.lines.length > 30)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          '... and ${script.lines.length - 30} more lines',
                          style: Theme.of(context).textTheme.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        // Action buttons
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final accept = FilledButton.icon(
                  onPressed: _saving ? null : () => _acceptScript(script),
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.check),
                  label: Text(_saving ? 'Saving...' : 'Accept Script'),
                );
                final other = OutlinedButton(
                  onPressed: _saving ? null : _chooseDifferentFile,
                  child: const Text(
                    'Choose a different file',
                    textAlign: TextAlign.center,
                  ),
                );
                final sideBySide =
                    constraints.maxWidth >=
                    MediaQuery.textScalerOf(context).scale(300) + 108;
                return sideBySide
                    ? Row(
                        children: [
                          Expanded(child: other),
                          const SizedBox(width: 12),
                          Expanded(child: accept),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [accept, const SizedBox(height: 4), other],
                      );
              },
            ),
          ),
        ),
      ],
    );
  }

  static const _localeLabels = {
    'en-US': 'American English',
    'en-GB': 'British English',
  };

  Widget _buildDialectSelector(BuildContext context) {
    final production = ref.watch(currentProductionProvider);
    if (production == null) return const SizedBox.shrink();
    final pending = _dialectSaving;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).dividerColor.withValues(alpha: 0.3),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.language,
                size: 20,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 8),
              const Text('Script dialect'),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<String>(
              // Large text needs the tick's room for the words.
              showSelectedIcon: MediaQuery.textScalerOf(context).scale(1) < 1.5,
              segments: _localeLabels.entries
                  .map((e) => ButtonSegment(value: e.key, label: Text(e.value)))
                  .toList(),
              selected: {production.locale},
              onSelectionChanged: pending
                  ? null
                  : (selected) => _setDialect(production, selected.first),
            ),
          ),
          if (pending) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
          if (_dialectError != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _dialectError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 12,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: pending || _pendingDialect == null
                      ? null
                      : () => _setDialect(production, _pendingDialect!),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _setDialect(Production production, String locale) async {
    final generation = ++_dialectGeneration;
    final presetId = locale == 'en-GB'
        ? 'victorian_english'
        : 'modern_american';
    final updated = production.copyWith(locale: locale);
    final productions = ref.read(productionsProvider.notifier);
    final voiceConfig = VoiceConfigService.instance;
    final supa = SupabaseService.instance;
    final goesToCast = ref.read(voicesGoToCastProvider);
    var productionSaved = false;
    var presetSaved = false;

    // Keep the selector responsive, but do not describe the optimistic value
    // as synced until every local and cloud write has completed.
    ref.read(currentProductionProvider.notifier).state = updated;
    setState(() {
      _dialectSaving = true;
      _dialectError = null;
      _pendingDialect = locale;
    });

    try {
      // Persist desired convergence first. A process death between either
      // local write still leaves enough information to finish the operation.
      if (goesToCast) {
        await voiceConfig.markVoiceCloudSyncPending(
          production.id,
          presetId: presetId,
          locale: locale,
        );
      }
      await productions.update(updated);
      productionSaved = true;
      await voiceConfig.setPreset(production.id, presetId);
      presetSaved = true;
      if (goesToCast && !supa.isSignedIn) {
        if (!mounted || generation != _dialectGeneration) return;
        setState(() {
          _dialectSaving = false;
          _dialectError = 'Dialect saved on this device; sign in to sync it.';
        });
        return;
      }
      if (goesToCast) {
        await Future.wait([
          supa.saveLocale(productionId: production.id, locale: locale),
          supa.saveVoicePreset(productionId: production.id, presetId: presetId),
        ]);
        await voiceConfig.clearPendingVoiceCloudSyncIfMatches(
          production.id,
          presetId: presetId,
          locale: locale,
        );
      }
      if (!mounted || generation != _dialectGeneration) return;
      setState(() {
        _dialectSaving = false;
        _pendingDialect = null;
      });
    } catch (_, stack) {
      if (!mounted || generation != _dialectGeneration) return;
      if (!productionSaved) {
        ref.read(currentProductionProvider.notifier).state = production;
      }
      DebugLogService.instance.logError(
        productionSaved && presetSaved
            ? LogCategory.network
            : LogCategory.error,
        'Script dialect persistence failed',
        null,
        stack,
      );
      setState(() {
        _dialectSaving = false;
        _dialectError = !productionSaved
            ? 'Dialect could not be saved on this device.'
            : !presetSaved
            ? 'Dialect saved, but its voice preset could not be saved.'
            : 'Dialect saved on this device but has not synced.';
      });
    }
  }

  /// Banner surfacing low-OCR lines flagged for review. Hidden when the import
  /// was clean (no `review` / `likelyNotScript` lines).
  Widget _buildReviewBanner(BuildContext context, ParsedScript script) {
    final (_, reviewCount, notScriptCount) = _countsFor(script);
    if (reviewCount == 0 && notScriptCount == 0) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      color: theme.colorScheme.tertiaryContainer,
      child: Row(
        children: [
          Icon(
            Icons.spellcheck,
            size: 20,
            color: theme.colorScheme.onTertiaryContainer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '$reviewCount lines to review, '
              '$notScriptCount likely-not-script',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onTertiaryContainer,
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonal(
            onPressed: () => _openReview(context),
            child: const Text('Review'),
          ),
        ],
      ),
    );
  }

  Future<void> _openReview(BuildContext context) async {
    final script = _preview;
    if (script == null) return;
    final result = await Navigator.of(context).push<OcrReviewResult>(
      MaterialPageRoute(
        builder: (_) =>
            OcrReviewScreen(lines: script.lines, pdfPath: _importedPdfPath),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _preview = ParsedScript(
        title: script.title,
        lines: result.lines,
        // Scene ranges are positional — removing review lines shifts every
        // later scene, which rehearsal (linesInScene) would then play from
        // the wrong part of the script.
        scenes: ParsedScript.remapScenes(
          script.scenes,
          script.lines,
          result.lines,
        ),
        // Recount characters from the surviving lines: a character whose
        // only lines were removed in review used to linger in the preview's
        // cast list with a stale line count until the next DB reload.
        characters: _recountCharacters(script.characters, result.lines),
        rawText: script.rawText,
      );
    });
  }

  /// Rebuild the character list from [lines], preserving gender (and keeping
  /// colorIndex stable by list position, like the parser does).
  static List<ScriptCharacter> _recountCharacters(
    List<ScriptCharacter> existing,
    List<ScriptLine> lines,
  ) {
    final genders = {for (final c in existing) c.name: c.gender};
    final counts = <String, int>{};
    for (final line in lines) {
      if (line.lineType != LineType.dialogue) continue;
      if (line.multiCharacters.isNotEmpty) {
        for (final char in line.multiCharacters) {
          counts[char] = (counts[char] ?? 0) + 1;
        }
      } else if (line.character.isNotEmpty) {
        counts[line.character] = (counts[line.character] ?? 0) + 1;
      }
    }
    final sorted = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return [
      for (final (i, e) in sorted.indexed)
        ScriptCharacter(
          name: e.key,
          colorIndex: i,
          lineCount: e.value,
          gender: genders[e.key] ?? ScriptParser.inferGender(e.key),
        ),
    ];
  }

  Widget _statBadge(BuildContext context, String value, String label) {
    return Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              value,
              style: Theme.of(
                context,
              ).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold),
            ),
            Text(label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }

  Widget _buildLinePreview(ScriptLine line) {
    switch (line.lineType) {
      case LineType.header:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            line.text,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
          ),
        );
      case LineType.stageDirection:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            line.text,
            style: TextStyle(
              fontStyle: FontStyle.italic,
              color: Colors.grey[500],
            ),
          ),
        );
      case LineType.dialogue:
      case LineType.song:
        final charIndex = line.character.hashCode.abs();
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '${line.character}. ',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: _colorForIndex(charIndex),
                  ),
                ),
                if (line.stageDirection.isNotEmpty)
                  TextSpan(
                    text: '(${line.stageDirection}) ',
                    style: TextStyle(
                      fontStyle: FontStyle.italic,
                      color: Colors.grey[500],
                    ),
                  ),
                TextSpan(
                  text: line.text,
                  style: TextStyle(color: Colors.grey[300]),
                ),
              ],
            ),
          ),
        );
    }
  }

  Color _colorForIndex(int index) {
    const colors = [
      Color(0xFF64B5F6),
      Color(0xFFE57373),
      Color(0xFF81C784),
      Color(0xFFFFB74D),
      Color(0xFFBA68C8),
      Color(0xFF4DD0E1),
      Color(0xFFFF8A65),
      Color(0xFFA1887F),
    ];
    return colors[index.abs() % colors.length];
  }

  /// Take the previewed import: save the script, promote the staged PDF, and
  /// open the production hub.
  Future<void> _acceptScript(ParsedScript script) async {
    setState(() => _saving = true);
    try {
      await persistScript(
        ref,
        imported: script,
        onStored: _storePdfOfSavedScript,
      );
      AnalyticsService.instance.logScriptImported(
        format: _importedPdfPath != null ? 'pdf' : 'text',
        lineCount: script.lines.length,
        characterCount: script.characters.length,
      );
      if (!mounted) return;
      // In place of this screen: going back to it would offer the import
      // again, over any edits made since.
      context.pushReplacement('/production');
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Accepting imported script failed',
        e,
        stack,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(
            "Couldn't save the imported script, so it hasn't been added to "
            'this production. Try again.',
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    } finally {
      // Or the button sticks on "Saving..." forever after a failure.
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Without its PDF the script is still complete, except for its pages.
  Future<void> _storePdfOfSavedScript() async {
    if (!mounted) return;
    final productionId = ref.read(currentProductionProvider)?.id;
    try {
      await _commitStagedPdf();
    } catch (e, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Storing the PDF of an imported script failed',
        e,
        stack,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showAutoToast(
          const SnackBar(
            content: Text(
              "The script is saved, but its PDF couldn't be stored, so you "
              "won't be able to view its pages.",
            ),
            duration: Duration(seconds: 8),
          ),
        );
      }
      try {
        // What is stored there are the pages of the script this one replaced.
        final docsDir = await getApplicationDocumentsDirectory();
        await File(
          p.join(docsDir.path, 'scripts', '$productionId.pdf'),
        ).delete();
      } catch (_) {
        // There was none.
      }
    }
  }

  /// Move the staged PDF to `Documents/scripts/{productionId}.pdf` and record
  /// it on the production. Deferred until the user accepts: that destination
  /// holds the PREVIOUS script's source PDF, and overwriting it at import time
  /// leaves every "view page" showing the wrong document if they back out.
  Future<void> _commitStagedPdf() async {
    final staged = _importedPdfPath;
    if (!_pdfPendingCommit || staged == null) return;
    final production = ref.read(currentProductionProvider);
    if (production == null) {
      // Shouldn't happen — staging only starts with a production open — but
      // dropping the PDF without a word would break the page viewer later.
      DebugLogService.instance.logError(
        LogCategory.general,
        'Staged PDF not committed — no production is open',
      );
      return;
    }

    final docsDir = await getApplicationDocumentsDirectory();
    final pdfDir = Directory(p.join(docsDir.path, 'scripts'));
    if (!pdfDir.existsSync()) pdfDir.createSync(recursive: true);
    final destPath = p.join(pdfDir.path, '${production.id}.pdf');
    // Copy beside the destination and rename into place: copying straight onto
    // destPath truncates the previous script's PDF if it fails part-way.
    final incoming = await File(staged).copy('$destPath.incoming');
    await incoming.rename(destPath);
    try {
      await File(staged).delete();
    } catch (e) {
      // Only a leftover temp file — the import itself succeeded.
      DebugLogService.instance.logError(
        LogCategory.general,
        'Staged PDF cleanup failed',
        e,
      );
    }

    if (!mounted) return;
    _pdfPendingCommit = false;
    _importedPdfPath = destPath;
    final updated = production.copyWith(scriptPath: destPath);
    ref.read(productionsProvider.notifier).update(updated);
    ref.read(currentProductionProvider.notifier).state = updated;
  }

  Future<void> _pickPdfFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
      );

      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path;
      if (filePath == null) return;
      if (!mounted) return;

      setState(() {
        _loading = true;
        _readingPdf = true;
        _cancelling = false;
        _error = null;
      });

      // Keep the screen (and therefore the process) awake for the whole OCR
      // run. Field log 2026-08-13: with the screen allowed to time out,
      // Samsung's power management repeatedly FROZE the app mid-import —
      // the 30 s sync heartbeat stretched to 78-147 s and 82 pages took
      // ~15 min instead of ~6. Rehearsal already holds a wakelock for the
      // same reason.
      WakelockPlus.enable();
      try {
        // OCR of a scanned script runs for minutes, and back works throughout —
        // every step after this await has to re-check that we're still here.
        final script = await _service.importFromPdf(filePath);
        if (!mounted) return;
        // The last page can be done before the engine hears of the cancel.
        if (_cancelling) throw const OcrCancelledException('import');

        // Stage the PDF in the temp dir so the page viewer works during review.
        // It only replaces the production's stored PDF on Accept
        // (see [_commitStagedPdf], which resolves the production THEN).
        //
        // Field 2026-08-13 (iPhone): a review session had no "View page"
        // buttons and no staged file on disk — staging had silently skipped.
        // The old code required currentProductionProvider to be non-null
        // here and skipped WITHOUT A WORD otherwise. Staging needs no
        // production id (commit derives its destination at accept time), so
        // it now runs unconditionally under a fixed name, every branch is
        // logged, and a failed copy still leaves the picker's own file as a
        // viewer fallback instead of a silently absent button.
        try {
          final tmpDir = await getTemporaryDirectory();
          if (!mounted) return;
          final stagedPath = p.join(tmpDir.path, 'import.staged.pdf');
          await File(filePath).copy(stagedPath);
          if (!mounted) return;
          _importedPdfPath = stagedPath;
          _pdfPendingCommit = true;
          DebugLogService.instance.log(
            LogCategory.general,
            'Import: PDF staged for page viewer ($stagedPath)',
          );
        } catch (e) {
          // The picked file itself usually survives in tmp — use it so the
          // review's page viewer still works this session.
          _importedPdfPath = filePath;
          _pdfPendingCommit = true;
          DebugLogService.instance.logError(
            LogCategory.general,
            'Import: PDF staging copy failed — page viewer will use the '
            'picked file directly',
            e,
          );
        }

        if (!mounted) return;
        setState(() {
          _preview = script;
          _loading = false;
          _readingPdf = false;
        });

        // A scan with unreadable pages produces a clean-LOOKING preview that
        // is silently missing scenes — warn now, not at rehearsal.
        final failed = _service.lastImportFailedPages;
        if (failed > 0) {
          ScaffoldMessenger.of(context).showAutoToast(
            SnackBar(
              content: Text(
                "$failed ${failed == 1 ? 'page' : 'pages'} couldn't be read, "
                'so parts of the script may be missing. Check the preview '
                'against the PDF.',
              ),
              duration: const Duration(seconds: 8),
            ),
          );
        }
      } on OcrCancelledException {
        if (mounted) setState(() => _loading = false);
      } finally {
        // Import over (success, failure, or user backed out) — let the
        // screen sleep again. Rehearsal manages its own wakelock.
        WakelockPlus.disable();
        _readingPdf = false;
        _cancelling = false;
        if (mounted) setState(() {});
      }
    } on NoTextInPdfException catch (e, stack) {
      _importFailed(
        'No text was found in that PDF. Try a clearer scan, or import the '
        'script as a text file.',
        e,
        stack,
      );
    } catch (e, stack) {
      _importFailed(
        "That PDF couldn't be read. Check that it opens on this device "
        'without a password, or import the script as a text file.',
        e,
        stack,
      );
    }
  }

  static const _unreadableTextFile =
      "That file couldn't be read. Check that it is a plain text file, or "
      'choose another one.';

  Future<void> _pickMarkdownFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['md', 'markdown', 'txt'],
      );

      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path;
      if (filePath == null) return;
      if (!mounted) return;

      setState(() {
        _loading = true;
        _error = null;
      });

      final script = await _service.importFromMarkdownFile(filePath);
      if (!mounted) return;

      setState(() {
        _preview = script;
        _loading = false;
      });
    } catch (e, stack) {
      _importFailed(_unreadableTextFile, e, stack);
    }
  }

  Future<void> _pickTextFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['txt', 'text'],
      );

      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path;
      if (filePath == null) return;
      if (!mounted) return;

      setState(() {
        _loading = true;
        _error = null;
      });

      final script = await _service.importFromTextFile(filePath);
      if (!mounted) return;

      setState(() {
        _preview = script;
        _loading = false;
      });
    } catch (e, stack) {
      _importFailed(_unreadableTextFile, e, stack);
    }
  }
}
