import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../data/models/script_models.dart';
import '../../data/services/analytics_service.dart';
import '../../providers/production_providers.dart';
import '../script_import/pdf_page_view.dart';
import 'script_edit.dart';

/// Lets the surroundings of a [LineEditor] save what was typed before they
/// show another line.
class LineEditorController {
  _LineEditorState? _editor;

  /// Save changes. False when they cannot be saved as they are; the editor
  /// then says why, and should stay open.
  bool commit() => _editor?._commit() ?? true;
}

/// Edits one line of the script: its text, who says it, what kind of line it
/// is, splitting and deleting it. The phone shows it in a sheet and the
/// tablet beside the list.
///
/// Give it `ValueKey(lineId)` as its key, so that every line starts fresh.
class LineEditor extends ConsumerStatefulWidget {
  const LineEditor({
    super.key,
    required this.lineId,
    required this.controller,
    required this.screenRef,
    required this.pdfPath,
    required this.onShowLine,
    required this.onClose,
    this.closeAfterSave = true,
  });

  final String lineId;
  final LineEditorController controller;

  /// The editor screen's ref; see [applyScriptEdit].
  final WidgetRef screenRef;

  /// The imported PDF, when there is one to show beside the line.
  final String? pdfPath;

  /// Show another line instead (the walk over unclear lines).
  final ValueChanged<String> onShowLine;
  final VoidCallback onClose;

  /// A sheet closes once the work on its line is done; a side panel stays.
  final bool closeAfterSave;

  @override
  ConsumerState<LineEditor> createState() => _LineEditorState();
}

class _LineEditorState extends ConsumerState<LineEditor> {
  static const _newCharacter = '\u0000new';

  final _text = TextEditingController();
  final _newName = TextEditingController();
  // Keeps the zoomed page when it moves between its two places.
  final _pageKey = GlobalKey();

  /// The line as it was when the fields were filled from it.
  ScriptLine? _loaded;
  LineType _type = LineType.dialogue;
  String _speaker = '';
  bool _isNewSpeaker = false;
  String? _speakerError;
  String? _textError;

  @override
  void initState() {
    super.initState();
    widget.controller._editor = this;
    _load(_find(ref.read(currentScriptProvider)));
  }

  @override
  void dispose() {
    if (widget.controller._editor == this) widget.controller._editor = null;
    _text.dispose();
    _newName.dispose();
    super.dispose();
  }

  ScriptLine? _find(ParsedScript? script) {
    if (script == null) return null;
    for (final line in script.lines) {
      if (line.id == widget.lineId) return line;
    }
    return null;
  }

  void _load(ScriptLine? line) {
    if (line == null) return;
    _loaded = line;
    if (_text.text != line.text) _text.text = line.text;
    _newName.clear();
    _type = line.lineType;
    _speaker = line.character;
    _isNewSpeaker = false;
    _speakerError = null;
    _textError = null;
  }

  String get _chosenSpeaker =>
      _isNewSpeaker ? _newName.text.trim().toUpperCase() : _speaker;

  /// The line with the fields as they are now, or null when nothing changed.
  ScriptLine? _changed(ScriptLine line) {
    final speaker = isSpoken(_type) ? _chosenSpeaker : '';
    final text = _text.text.trim();
    if (text == line.text.trim() &&
        _type == line.lineType &&
        speaker == line.character) {
      return null;
    }
    return line.copyWith(
      text: text,
      lineType: _type,
      character: speaker,
      // A shared line given to one person is no longer shared.
      multiCharacters: speaker == line.character ? null : const [],
    );
  }

  bool _valid(ScriptLine line) {
    // A line that came without a character may stay that way.
    final needsSpeaker =
        isSpoken(_type) &&
        _chosenSpeaker.isEmpty &&
        (_isNewSpeaker || _type != line.lineType || line.character.isNotEmpty);
    setState(() {
      _speakerError = needsSpeaker ? 'Choose who says this line' : null;
      _textError = _text.text.trim().isEmpty
          ? 'Enter the text, or delete the line'
          : null;
    });
    return _speakerError == null && _textError == null;
  }

  static String _typeName(LineType type) => switch (type) {
    LineType.dialogue => 'Dialogue',
    LineType.stageDirection => 'Stage direction',
    LineType.header => 'Heading',
    LineType.song => 'Song',
  };

  /// Replace this line in the script by [lines].
  ParsedScript _replacing(ParsedScript script, List<ScriptLine> lines) =>
      rebuildScript(script, [
        for (final line in script.lines)
          if (line.id == widget.lineId) ...lines else line,
      ]);

  // ── Actions ───────────────────────────────────────────

  bool _commit() {
    final script = ref.read(currentScriptProvider);
    final line = _find(script);
    if (script == null || line == null) return true;
    if (_changed(line) == null) return true;
    if (!_valid(line)) return false;
    final changed = _changed(line)!;
    AnalyticsService.instance.logScriptEdited(action: 'edit_line');
    applyScriptEdit(
      widget.screenRef,
      _replacing(script, [changed]),
      undoMessage: changed.lineType == line.lineType
          ? null
          : 'Changed to ${_typeName(changed.lineType).toLowerCase()}',
    );
    setState(() => _load(_find(ref.read(currentScriptProvider))));
    return true;
  }

  void _save() {
    if (_commit() && widget.closeAfterSave) widget.onClose();
  }

  /// Where Split would cut, or null unless the cursor has text on both sides.
  int? get _splitAt {
    final selection = _text.selection;
    if (!selection.isValid || !selection.isCollapsed) return null;
    final at = selection.baseOffset;
    final text = _text.text;
    if (at > text.length ||
        text.substring(0, at).trim().isEmpty ||
        text.substring(at).trim().isEmpty) {
      return null;
    }
    return at;
  }

  void _split() {
    final at = _splitAt;
    final script = ref.read(currentScriptProvider);
    final line = _find(script);
    if (at == null || script == null || line == null || !_valid(line)) return;
    final whole = _changed(line) ?? line;
    final first = whole.copyWith(text: _text.text.substring(0, at).trim());
    final second = whole.copyWith(
      // A fresh id, not one made from this line's: splitting the same line
      // twice would make the same id twice.
      id: const Uuid().v4(),
      text: _text.text.substring(at).trim(),
      lineNumber: whole.lineNumber + 1,
      orderIndex: whole.orderIndex + 1,
      stageDirection: '',
    );
    AnalyticsService.instance.logScriptEdited(action: 'split_line');
    applyScriptEdit(
      widget.screenRef,
      _replacing(script, [first, second]),
      undoMessage: 'Line split in two',
    );
    if (widget.closeAfterSave) {
      widget.onClose();
    } else {
      setState(() => _load(_find(ref.read(currentScriptProvider))));
    }
  }

  void _delete() {
    final script = ref.read(currentScriptProvider);
    final line = _find(script);
    if (script == null || line == null) return;
    final at = _flagged(script).indexWhere((l) => l.id == line.id);
    AnalyticsService.instance.logScriptEdited(action: 'delete_line');
    applyScriptEdit(
      widget.screenRef,
      _replacing(script, const []),
      undoMessage: 'Line deleted',
    );
    _continueWalk(at);
  }

  /// "Looks right": the line is fine as it stands, so stop flagging it.
  void _looksRight() {
    if (!_commit()) return;
    final script = ref.read(currentScriptProvider);
    final line = _find(script);
    if (script == null || line == null) return;
    final at = _flagged(script).indexWhere((l) => l.id == line.id);
    applyScriptEdit(
      widget.screenRef,
      _replacing(script, [
        line.copyWith(
          ocrConfidence: () => null,
          reviewStatus: OcrReviewStatus.ok,
        ),
      ]),
    );
    _continueWalk(at);
  }

  static List<ScriptLine> _flagged(ParsedScript script) => [
    for (final line in script.lines)
      if (isLowOcr(line)) line,
  ];

  /// After dealing with the unclear line at position [at], show the one that
  /// took its place. Close when this was not such a line, or was the last.
  void _continueWalk(int at) {
    final remaining = _flagged(ref.read(currentScriptProvider)!);
    if (at < 0 || remaining.isEmpty) {
      widget.onClose();
    } else {
      widget.onShowLine(remaining[at.clamp(0, remaining.length - 1)].id);
    }
  }

  void _step(ScriptLine to) {
    if (_commit()) widget.onShowLine(to.id);
  }

  // ── Layout ────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // Follow a change made elsewhere, unless there is typing to lose.
    ref.listen(currentScriptProvider.select(_find), (_, line) {
      final loaded = _loaded;
      if (line == null || loaded == null || identical(line, loaded)) return;
      if (_changed(loaded) == null) setState(() => _load(line));
    });
    final script = ref.watch(currentScriptProvider);
    final line = _find(script);
    if (script == null || line == null) {
      return Center(
        heightFactor: 1,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'This line is no longer in the script',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: widget.onClose,
                child: const Text('Close'),
              ),
            ],
          ),
        ),
      );
    }

    final page = widget.pdfPath != null && line.sourcePage != null
        ? _page(context, line)
        : null;
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;

    return LayoutBuilder(
      builder: (context, box) {
        // The page sits above the fields while there is room for both. When
        // there is not (keyboard, landscape, large text) it comes after them,
        // so the fields never move away from under the keyboard.
        final pageHeight = box.maxHeight - 390 * textScale;
        final pageAbove = page != null && pageHeight >= 160;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(context, line),
            if (pageAbove) ...[
              SizedBox(height: pageHeight, child: page),
              const SizedBox(height: 8),
            ],
            Flexible(
              key: const ValueKey('fields'),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.closeAfterSave) const UndoBar(),
                    if (isLowOcr(line)) _walk(context, script, line),
                    _typeAndCharacter(script, line, textScale),
                    const SizedBox(height: 12),
                    _textField(line),
                    if (page != null && !pageAbove) ...[
                      const SizedBox(height: 12),
                      SizedBox(height: 240, child: page),
                    ],
                  ],
                ),
              ),
            ),
            _actions(),
          ],
        );
      },
    );
  }

  Widget _header(BuildContext context, ScriptLine line) {
    return Row(
      children: [
        Expanded(
          child: Text(
            'Edit Line #${line.orderIndex}'
            '${line.sourcePage != null ? '  (p${line.sourcePage})' : ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        IconButton(
          icon: Icon(
            Icons.delete_outline,
            color: Theme.of(context).colorScheme.error,
          ),
          tooltip: 'Delete line',
          onPressed: _delete,
        ),
      ],
    );
  }

  Widget _page(BuildContext context, ScriptLine line) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(
            color: Theme.of(context).colorScheme.outline,
            width: 0.5,
          ),
          borderRadius: BorderRadius.circular(8),
        ),
        child: PdfPageView(
          key: _pageKey,
          pdfPath: widget.pdfPath!,
          pageNumber: line.sourcePage!,
          lineOnPage: line.sourceLineOnPage,
          highlightText: line.text,
        ),
      ),
    );
  }

  /// Walk over the lines the import was unsure about, with the same actions
  /// as the import's own review.
  Widget _walk(BuildContext context, ParsedScript script, ScriptLine line) {
    final flagged = _flagged(script);
    final at = flagged.indexWhere((l) => l.id == line.id);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 4,
        runSpacing: 4,
        children: [
          TextButton.icon(
            onPressed: at > 0 ? () => _step(flagged[at - 1]) : null,
            icon: const Icon(Icons.chevron_left),
            label: const Text('Prev'),
          ),
          Text(
            'Low OCR ${at + 1} of ${flagged.length}',
            style: Theme.of(context).textTheme.labelSmall,
          ),
          TextButton.icon(
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('Remove'),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: _delete,
          ),
          TextButton.icon(
            icon: const Icon(Icons.check_circle_outline, size: 18),
            label: const Text('Looks right'),
            onPressed: _looksRight,
          ),
          FilledButton.icon(
            onPressed: at < flagged.length - 1
                ? () => _step(flagged[at + 1])
                : null,
            icon: const Icon(Icons.chevron_right),
            label: const Text('Next'),
          ),
        ],
      ),
    );
  }

  Widget _typeAndCharacter(
    ParsedScript script,
    ScriptLine line,
    double textScale,
  ) {
    final names = [for (final c in script.characters) c.name];
    final type = DropdownButtonFormField<LineType>(
      // The field keeps its own value; start it again when that changes here.
      key: ValueKey(('type', _type)),
      initialValue: _type,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: 'Type',
        border: OutlineInputBorder(),
        isDense: true,
      ),
      items: [
        for (final value in LineType.values)
          DropdownMenuItem(value: value, child: Text(_typeName(value))),
      ],
      onChanged: (value) => setState(() {
        _type = value ?? _type;
        _speakerError = null;
      }),
    );
    if (!isSpoken(_type)) return type;

    final character = DropdownButtonFormField<String>(
      key: ValueKey(('character', _speaker, _isNewSpeaker)),
      initialValue: _isNewSpeaker
          ? _newCharacter
          : _speaker.isEmpty
          ? null
          : _speaker,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Character',
        border: const OutlineInputBorder(),
        isDense: true,
        errorText: _isNewSpeaker ? null : _speakerError,
        errorMaxLines: 3,
      ),
      items: [
        // Several speakers, or a name nobody else in the script has.
        if (_speaker.isNotEmpty && !names.contains(_speaker))
          DropdownMenuItem(
            value: _speaker,
            child: Text(_speaker, overflow: TextOverflow.ellipsis),
          ),
        for (final name in names)
          DropdownMenuItem(
            value: name,
            child: Text(name, overflow: TextOverflow.ellipsis),
          ),
        const DropdownMenuItem(
          value: _newCharacter,
          child: Text('+ New character...'),
        ),
      ],
      onChanged: (value) => setState(() {
        _isNewSpeaker = value == _newCharacter;
        _speaker = _isNewSpeaker ? '' : value ?? '';
        _speakerError = null;
      }),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, box) => box.maxWidth / textScale >= 340
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: type),
                    const SizedBox(width: 8),
                    Expanded(child: character),
                  ],
                )
              : Column(children: [type, const SizedBox(height: 12), character]),
        ),
        if (_isNewSpeaker) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _newName,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              labelText: 'New character name',
              border: const OutlineInputBorder(),
              hintText: 'e.g. DARCY',
              isDense: true,
              errorText: _speakerError,
              errorMaxLines: 3,
            ),
          ),
        ],
      ],
    );
  }

  Widget _textField(ScriptLine line) {
    return TextField(
      controller: _text,
      minLines: 2,
      maxLines: widget.closeAfterSave ? 4 : 10,
      decoration: InputDecoration(
        labelText: 'Line text',
        border: const OutlineInputBorder(),
        isDense: true,
        errorText: _textError,
        errorMaxLines: 3,
        suffixIcon: isLowOcr(line)
            ? Tooltip(
                message:
                    'OCR confidence: ${(line.ocrConfidence! * 100).toInt()}%',
                child: Icon(
                  Icons.warning_amber_rounded,
                  color: Colors.amber.shade700,
                  size: 20,
                ),
              )
            : null,
      ),
    );
  }

  Widget _actions() {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          ListenableBuilder(
            listenable: _text,
            builder: (context, _) => TextButton.icon(
              onPressed: _splitAt == null ? null : _split,
              icon: const Icon(Icons.splitscreen, size: 18),
              label: const Text('Split at cursor'),
            ),
          ),
          TextButton(
            onPressed: widget.onClose,
            child: Text(widget.closeAfterSave ? 'Cancel' : 'Close'),
          ),
          FilledButton(onPressed: _save, child: const Text('Save')),
        ],
      ),
    );
  }
}

/// Undo inside the sheet, which covers the message at the bottom of the
/// screen while it walks from line to line.
class UndoBar extends StatelessWidget {
  const UndoBar({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ScriptUndo?>(
      valueListenable: ScriptUndo.current,
      builder: (context, undo, _) => undo == null
          ? const SizedBox.shrink()
          : Row(
              children: [
                Expanded(
                  child: Semantics(liveRegion: true, child: Text(undo.message)),
                ),
                TextButton(onPressed: undo.undo, child: const Text('Undo')),
              ],
            ),
    );
  }
}
