import 'package:uuid/uuid.dart';

import '../models/script_models.dart';

const _uuid = Uuid();

/// Detected script formatting convention.
enum ScriptFormat {
  /// "CHARACTER. Dialogue on same line" (e.g., Pride & Prejudice adaptation)
  standard,

  /// "CHARACTER.\nDialogue on next line" (e.g., Project Gutenberg Macbeth)
  nameOnOwnLine,

  /// "Name. Dialogue" with Title Case names (e.g., First Folio Hamlet)
  titleCase,
}

/// Parses raw OCR text from a play script into structured [ScriptLine] records
/// with automatic scene detection.
///
/// Scene detection strategy (in priority order):
/// 1. Explicit "SCENE N" headers
/// 2. "Shift begins..." stage directions (common in Jon Jory and similar)
/// 3. Location-based transitions: "(At Longbourn)", "(Netherfield drawing room)"
/// 4. Major entrance/exit clusters that indicate a new scene beat
///
/// The organizer can always manually split/merge scenes in the editor.
class ScriptParser {
  /// Known characters — populated during parsing from detected names,
  /// or pre-seeded by the organizer.
  final Set<String> knownCharacters = {};

  /// Character alias normalization map.
  final Map<String, String> characterAliases = {};

  /// Multi-character name map: combined name → individual character names.
  /// e.g., "ELIZABETH AND JANE" → ["ELIZABETH", "JANE"]
  final Map<String, List<String>> multiCharacterMap = {};

  /// Detected script format (set during parse).
  ScriptFormat _format = ScriptFormat.standard;

  /// Normalized running-header text to drop (the script's own title repeated
  /// at the top of every page). OCR emits it as its own line, and without this
  /// the parse appends it to the PRECEDING speech as a continuation — 33 of
  /// P&P's 1189 lines ended with "Pride and Prejudice" glued on, which makes
  /// them impossible for an actor to match, so rehearsal sat on them until the
  /// silence timeout.
  final Set<String> _titleHeaders = {};

  /// The running headers the last parse detected (normalized) — surfaced so
  /// tests and import diagnostics can verify WHAT would be stripped.
  Set<String> get detectedRunningHeaders => Set.unmodifiable(_titleHeaders);

  /// Original-case scrub patterns for headers GLUED INTO a line: when a
  /// speech crosses a page break, OCR can emit "…Miss Elizabeth Bennet.
  /// Pride and Prejudice 47" as ONE line, which the standalone check above
  /// can never catch. Patterns require the header's exact printed casing and
  /// an adjacent page number, so legitimate dialogue mentions are untouched.
  final List<RegExp> _headerScrubPatterns = [];

  static final _nonAlnumSpaceRe = RegExp(r'[^a-z0-9 ]');
  static final _wsRunRe = RegExp(r'\s+');
  static final _stagePartnersFooterRe = RegExp(
    r'^[ \t]*(?:https?://)?(?:www\.)?yourstagepartners\.com/?[ \t]*\r?$',
    multiLine: true,
    caseSensitive: false,
  );

  // Match complete publisher furniture lines, never a cue or a spoken
  // sentence mentioning the publisher. PDFKit joins the two footer columns.
  static final _stagePartnersCopyrightRe = RegExp(
    r'^[ \t]*©[ \t]*(?:\d{4}[ \t]+)?Stage Partners(?:[ \t]+(?:(?:https?://)?(?:www\.)?yourstagepartners\.com/?|\d+))*[ \t]*\r?$',
    multiLine: true,
    caseSensitive: false,
  );
  static final _stagePartnersLicenseRe = RegExp(
    r'^[ \t]*FOR USE BY [^\r\n]+ ONLY\.[ \t]+Stage Partners Order[ \t]+#\d+\.?[ \t]*\r?$',
    multiLine: true,
    caseSensitive: false,
  );

  static String _normalizeForHeader(String s) => s
      .toLowerCase()
      .replaceAll(_nonAlnumSpaceRe, '')
      .replaceAll(_wsRunRe, ' ')
      .trim();

  // Short numbered title/author furniture is ambiguous while dialogue is
  // active ("5 Minutes Later" can be spoken text), so the line loop applies
  // these only when there is no current speaker.
  static final List<RegExp> _numberedFurniturePatterns = [
    RegExp(r'^\d+\s+[A-Z][A-Za-z]*(?:\s+[A-Z][A-Za-z]*){0,4}$'),
    RegExp(r'^[A-Z][A-Za-z]*(?:\s+[A-Z][A-Za-z]*){0,4}\s+\d+$'),
  ];

  // Unambiguous page headers, footers, and OCR artifacts.
  static final List<RegExp> _noisePatterns = [
    RegExp(r'^\d+$'), // bare page numbers
    RegExp(r'^[|}\s]+$'), // OCR artifacts
    RegExp(r'^\$[A-Za-z\s]+$'), // OCR noise
    RegExp(r'^FTLN \d+'), // Folger Through Line Numbers
    RegExp(r'^ACT \d+\. SC\. \d+$'), // Folger running scene headers
    // Title-page / front-matter publishing credits — never dialogue.
    RegExp(r'^adapted by\b', caseSensitive: false),
    RegExp(r'^from the novel by\b', caseSensitive: false),
    RegExp(
      r'\bjon jory\b',
      caseSensitive: false,
    ), // adapter credit, drop anywhere
  ];

  /// Patterns that indicate a scene transition in stage directions.
  static final List<RegExp> _sceneTransitionPatterns = [
    // "Shift begins into X" / "Shift begins, returning to X"
    RegExp(r'[Ss]hift\s+begins?', caseSensitive: false),
    // "Shift out of X" / "Shift back to X"
    RegExp(r'[Ss]hift\s+(out|back|into|to)\b', caseSensitive: false),
    // "The shift is complete"
    RegExp(r'shift\s+is\s+complete', caseSensitive: false),
    // Explicit scene markers
    RegExp(r'^SCENE\s+\d', caseSensitive: false),
  ];

  /// Known locations that help label scenes.
  static final List<({String pattern, String location})> _locationPatterns = [
    (pattern: r'Longbourn', location: 'Longbourn'),
    (pattern: r'Netherfield', location: 'Netherfield'),
    (pattern: r'Rosings', location: 'Rosings'),
    (pattern: r'Pemberley', location: 'Pemberley'),
    (pattern: r'London', location: 'London'),
    (pattern: r'parsonage', location: "Collins' Parsonage"),
    (pattern: r'drawing\s+room', location: 'Drawing Room'),
    (pattern: r'garden|grounds|walk', location: 'Gardens'),
    (pattern: r'[Bb]all\b', location: 'Ball'),
    (pattern: r'bare\s+stage', location: 'Open Stage'),
    (pattern: r"Gardiner'?s", location: "Gardiner's Home"),
    (pattern: r'Lady\s+Catherine', location: "Lady Catherine's"),
  ];

  /// Parse raw text into a [ParsedScript] with scenes.
  ParsedScript parse(String rawText, {String title = 'Untitled'}) {
    // Cue regexes capture the actual character names, not just their count.
    // Rebuild them for every parse so a reused parser can never apply an
    // equal-sized cache from the previous script.
    _cuePatterns = null;
    _cuePatternsCharCount = -1;
    _cuePatternsFormat = null;
    rawText = _turnActHeadings(_simplifyWhitespace(rawText));
    // Strip Project Gutenberg preamble/postamble if present
    rawText = _stripGutenbergWrapper(rawText);
    // PDF text layers commonly indent every content line. Indentation is not
    // semantic to this parser, but it prevents every ^-anchored cue detector
    // from seeing otherwise valid "NAME: dialogue" lines.
    rawText = _stripLineIndentation(rawText);
    rawText = _stripPublisherWatermarks(rawText);

    // Strip markdown formatting (bold/italic) so character names parse correctly
    // e.g. "**MRS. BENNET.** Hello" → "MRS. BENNET. Hello"
    rawText = _stripMarkdown(rawText);

    // Pre-process: dehyphenate OCR line breaks ("dan-\ngerous" → "dangerous")
    rawText = _joinTitles(_dehyphenate(rawText));

    // Auto-detect the script format
    _format = _detectFormat(rawText);

    _beforeShout.clear();
    // First pass: detect character names from the text
    _detectCharacters(rawText);

    // Merge OCR-garbled character names into correct ones
    _mergeOcrCharacterNames(rawText);

    // For title-case format, resolve abbreviated names using stage directions
    if (_format == ScriptFormat.titleCase) {
      _resolveTitleCaseAbbreviations(rawText);
    }

    // Detect multi-character names (e.g., "ELIZABETH AND JANE") and split
    // them into individual characters
    _detectMultiCharacterNames(rawText);

    _detectTitleHeaders(rawText, title);

    // Second pass: parse lines
    final lines = _parseLines(rawText);

    // A shift ANNOUNCED by a direction doesn't start the new scene — the
    // arrival direction does. Must run before scene detection, which reads
    // these tags.
    _deferAnnouncedSceneShifts(lines);

    // Third pass: detect scenes from parsed lines
    final scenes = _detectScenes(lines);

    // Build character list with line counts.
    // Multi-character lines credit each individual character.
    final charCounts = <String, int>{};
    for (final line in lines) {
      if (line.lineType == LineType.dialogue && line.character.isNotEmpty) {
        if (line.multiCharacters.isNotEmpty) {
          for (final char in line.multiCharacters) {
            charCounts[char] = (charCounts[char] ?? 0) + 1;
          }
        } else {
          charCounts[line.character] = (charCounts[line.character] ?? 0) + 1;
        }
      }
    }

    final characters = <ScriptCharacter>[];
    var colorIdx = 0;
    for (final entry
        in charCounts.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value))) {
      characters.add(
        ScriptCharacter(
          name: entry.key,
          colorIndex: colorIdx++,
          lineCount: entry.value,
          gender: inferGender(entry.key, rawText: rawText),
        ),
      );
    }

    return ParsedScript(
      title: title,
      lines: lines,
      characters: characters,
      scenes: scenes,
      rawText: rawText,
    );
  }

  /// The script's title repeated as a page header, or null when there is no
  /// such header (or stripping it would be unsafe).
  ///
  /// Requires 3+ standalone occurrences — a genuinely spoken line matching the
  /// title wouldn't repeat — and refuses when the title is also a character
  /// name: in Shakespeare the title IS the lead ("Macbeth", "Hamlet"), whose
  /// cue lines normalize to the very same string, so stripping would delete
  /// every one of that character's speeches.
  /// Detect the script's RUNNING HEADERS from the text itself.
  ///
  /// Keying this to the production title was the original sin: productions
  /// get named "test5", so "Pride and Prejudice" was never detected and the
  /// header polluted lines throughout. A running header identifies itself:
  /// the same short line repeating 3+ times standalone. Guards against
  /// stripping real content:
  ///   - never a known character name (Shakespeare's title IS the lead —
  ///     "MACBETH" as a header would delete every cue);
  ///   - 2+ words and 8+ chars (page numbers/short interjections excluded);
  ///   - no terminal sentence punctuation (a repeated dialogue line or song
  ///     refrain ends with . ! ? — headers don't);
  ///   - not a stage direction, act/scene marker, or character cue.
  /// The production [title] is an additional candidate, but must satisfy the
  /// same page-number context and document-wide spread evidence. At most the
  /// 3 most frequent candidates are kept.
  void _detectTitleHeaders(String rawText, String title) {
    _titleHeaders.clear();
    _headerScrubPatterns.clear();

    bool isCharacterName(String norm) {
      for (final c in knownCharacters) {
        if (_normalizeForHeader(c) == norm) return true;
        if (_normalizeForHeader(_normalizeCharacter(c)) == norm) return true;
      }
      return false;
    }

    // Count standalone occurrences of each plausible header line, keeping
    // the first raw (original-case) form for the inline scrub pattern and
    // the line positions for the spread test below.
    final counts = <String, int>{};
    final rawForm = <String, String>{};
    final firstIdx = <String, int>{};
    final lastIdx = <String, int>{};
    final pageEvidence = <String>{};
    final allLines = rawText.split('\n');

    bool isBareNumber(int i) {
      if (i < 0 || i >= allLines.length) return false;
      return RegExp(r'^\d{1,4}$').hasMatch(allLines[i].trim());
    }

    int prevNonEmpty(int i) {
      for (var j = i - 1; j >= 0; j--) {
        if (allLines[j].trim().isNotEmpty) return j;
      }
      return -1;
    }

    int nextNonEmpty(int i) {
      for (var j = i + 1; j < allLines.length; j++) {
        if (allLines[j].trim().isNotEmpty) return j;
      }
      return -1;
    }

    for (var i = 0; i < allLines.length; i++) {
      final t = allLines[i].trim();
      if (t.isEmpty || t.length > 60) continue;
      if (t.startsWith('(') || t.startsWith('[')) continue; // direction
      if (RegExp(r'[.!?]$').hasMatch(t)) continue; // dialogue/refrain
      if (RegExp(
        r'^(ACT|SCENE|ENTER|EXIT|EXEUNT|RE-ENTER|FLOURISH|ALARUM|SONG|MUSIC)\b',
        caseSensitive: false,
      ).hasMatch(t)) {
        continue; // structure / unparenthesized stage business
      }
      if (t.endsWith(':') || t.endsWith('.')) continue; // cue-ish
      // A line that parses as a character cue is content, never a header —
      // guards repeated catchphrases whose terminal punctuation OCR dropped
      // ("JANE. I love you" x3 must not become strippable).
      if (_detectCharacterCue(t) != null) continue;
      final hasAdjacentDigits = RegExp(r'^\d+\s+|\s+\d+$').hasMatch(t);
      final norm = _normalizeForHeader(
        t.replaceAll(RegExp(r'^\d+\s+|\s+\d+$'), ''),
      );
      if (norm.length < 8 || !norm.contains(' ')) continue;
      counts[norm] = (counts[norm] ?? 0) + 1;
      rawForm[norm] ??= t.replaceAll(RegExp(r'^\d+\s+|\s+\d+$'), '').trim();
      firstIdx[norm] ??= i;
      lastIdx[norm] = i;
      // The smoking gun only true PAGE headers have: a page number on the
      // same line or on an adjacent line. Refrains, name-on-own-line cues,
      // and stage directions are never numbered.
      if (hasAdjacentDigits ||
          isBareNumber(prevNonEmpty(i)) ||
          isBareNumber(nextNonEmpty(i))) {
        pageEvidence.add(norm);
      }
    }

    // A running header recurs from the FIRST page to the LAST; repeated
    // content (a song refrain, a chanted line) clusters within one number
    // or scene. Require occurrences to span at least half the document.
    bool documentWideSpread(String norm) {
      if (allLines.length < 20) return false;
      final span = (lastIdx[norm]! - firstIdx[norm]!) / allLines.length;
      return span >= 0.5;
    }

    // Real-corpus false positives that motivated the belt AND braces here:
    // Tartuffe's "MADAME PERNELLE" (name-on-own-line cue format the cue
    // detector doesn't parse) and Tempest's "Enter Ariel, and others"
    // (unparenthesized direction) both passed the shape rules — page-number
    // evidence is what neither had.
    final candidates =
        counts.entries
            .where(
              (e) =>
                  e.value >= 3 &&
                  !isCharacterName(e.key) &&
                  documentWideSpread(e.key) &&
                  pageEvidence.contains(e.key),
            )
            .toList()
          ..sort((a, b) => b.value.compareTo(a.value));
    for (final e in candidates.take(3)) {
      _titleHeaders.add(e.key);
    }

    // Title-seeded path: use the supplied title as an additional candidate,
    // but hold it to the same page-context and document-spread evidence as
    // text-discovered headers. Repetition alone can be legitimate dialogue.
    final normTitle = _normalizeForHeader(title);
    if (normTitle.isNotEmpty &&
        !_titleHeaders.contains(normTitle) &&
        !isCharacterName(normTitle) &&
        (counts[normTitle] ?? 0) >= 3 &&
        pageEvidence.contains(normTitle) &&
        documentWideSpread(normTitle)) {
      _titleHeaders.add(normTitle);
      rawForm[normTitle] ??= title;
    }

    // Inline scrubbing is deliberately stricter than standalone removal:
    // require a page number next to the exact-cased header phrase. Without
    // that seam evidence, a title mention inside dialogue is real content.
    for (final norm in _titleHeaders) {
      final raw = rawForm[norm];
      if (raw == null || raw.isEmpty) continue;
      final words = raw.split(RegExp(r'\s+')).map(RegExp.escape).join(r'\s+');
      _headerScrubPatterns.add(
        RegExp(
          '(?:^\\d{1,4}\\s+$words\\s+\\d{1,4}\$|'
          '^\\d{1,4}\\s+$words|'
          '^$words\\s+\\d{1,4}|'
          '$words\\s+\\d{1,4}\$|'
          '\\d{1,4}\\s+$words\$)',
        ),
      );
    }
  }

  /// Remove any glued-in running header from [line] (page-seam OCR joins).
  String _stripInlineHeaders(String line) {
    if (_headerScrubPatterns.isEmpty) return line;
    var out = line;
    for (final re in _headerScrubPatterns) {
      out = out.replaceAll(re, ' ');
    }
    return out == line ? line : out.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Role words that ARE the whole character name in most plays — "KING",
  /// "QUEEN", "NURSE" — as opposed to the prefixes below ("KING CLAUDIUS").
  ///
  /// Without these, every one of them fell through to the female default:
  /// Hamlet's KING and POLONIUS were being read in a woman's voice, which is
  /// how this was noticed.
  static const _maleRoles = {
    'KING',
    'PRINCE',
    'DUKE',
    'COUNT',
    'EARL',
    'BARON',
    'EMPEROR',
    'FATHER',
    'SON',
    'BROTHER',
    'HUSBAND',
    'WIDOWER',
    'BOY',
    'MAN',
    'GENTLEMAN',
    'SOLDIER',
    'SERVANT_MALE',
    'PRIEST',
    'FRIAR',
    'MONK',
    'SQUIRE',
    'KNIGHT',
    'PAGE',
    'GROOM',
    'WAITER',
    'BUTLER',
    'FOOTMAN',
    'HUNTSMAN',
    'SHEPHERD',
    'FISHERMAN',
    'SAILOR',
    'CAPTAIN',
    'COLONEL',
    'MAJOR',
    'SERGEANT',
    'CONSTABLE',
    'INSPECTOR',
    'DOCTOR_MALE',
  };
  static const _femaleRoles = {
    'QUEEN',
    'PRINCESS',
    'DUCHESS',
    'COUNTESS',
    'EMPRESS',
    'LADY',
    'MOTHER',
    'DAUGHTER',
    'SISTER',
    'WIFE',
    'WIDOW',
    'GIRL',
    'WOMAN',
    'GENTLEWOMAN',
    'NURSE',
    'MAID',
    'MAIDSERVANT',
    'HOUSEKEEPER',
    'GOVERNESS',
    'WAITRESS',
    'ABBESS',
    'NUN',
  };

  /// Strip the decorations that wrap a role word in a cast list — "THE KING",
  /// "FIRST SOLDIER", "OLD MAN", "SECOND WOMAN", "KING 2".
  static final _roleDecorationRe = RegExp(
    r'^(THE|A|AN|FIRST|SECOND|THIRD|FOURTH|1ST|2ND|3RD|4TH|OLD|YOUNG)\s+',
  );
  static final _trailingIndexRe = RegExp(r'\s*[0-9IVX]+$');

  static String _roleCore(String upper) {
    var out = upper.trim();
    // Repeatedly, so "THE FIRST SOLDIER" reduces too.
    while (true) {
      final stripped = out.replaceFirst(_roleDecorationRe, '');
      if (stripped == out) break;
      out = stripped;
    }
    return out.replaceFirst(_trailingIndexRe, '').trim();
  }

  /// Infer gender from a character name using role words and title prefixes.
  /// Returns male/female/null. Returns null if nothing matched
  /// (caller should try context-based inference).
  static CharacterGender? _inferGenderFromTitle(String name) {
    final upper = name.toUpperCase();

    // Whole-name role words, before prefixes: a character called plain "KING"
    // has no prefix to match.
    final core = _roleCore(upper);
    if (_maleRoles.contains(core)) return CharacterGender.male;
    if (_femaleRoles.contains(core)) return CharacterGender.female;
    // Male titles
    if (upper.startsWith('MR ') ||
        upper.startsWith('MR. ') ||
        upper.startsWith('SIR ') ||
        upper.startsWith('LORD ') ||
        upper.startsWith('COLONEL ') ||
        upper.startsWith('CAPTAIN ') ||
        upper.startsWith('KING ') ||
        upper.startsWith('PRINCE ') ||
        upper.startsWith('DUKE ') ||
        upper.startsWith('COUNT ') ||
        upper.startsWith('REV ') ||
        upper.startsWith('REV. ') ||
        upper.startsWith('DR ') ||
        upper.startsWith('DR. ') ||
        upper.startsWith('FATHER ') ||
        upper.startsWith('BROTHER ')) {
      return CharacterGender.male;
    }
    // Female titles
    if (upper.startsWith('MRS ') ||
        upper.startsWith('MRS. ') ||
        upper.startsWith('MS ') ||
        upper.startsWith('MS. ') ||
        upper.startsWith('MISS ') ||
        upper.startsWith('LADY ') ||
        upper.startsWith('QUEEN ') ||
        upper.startsWith('PRINCESS ') ||
        upper.startsWith('DUCHESS ') ||
        upper.startsWith('COUNTESS ') ||
        upper.startsWith('MOTHER ') ||
        upper.startsWith('SISTER ')) {
      return CharacterGender.female;
    }
    return null;
  }

  /// Infer gender by scanning the raw script for gendered pronouns in
  /// parenthetical stage directions only (not dialogue, which refers to others).
  ///   DARCY. (He crosses...)  → male
  ///   ELIZABETH. (She turns...) → female
  /// Returns null if no pronoun context found.
  static CharacterGender? _inferGenderFromContext(String name, String rawText) {
    final escaped = RegExp.escape(name);
    // Only match pronouns INSIDE parentheses (stage directions), not dialogue.
    // Pattern: CHARNAME. (... he/she ...)
    final malePattern = RegExp('$escaped\\.\\s*\\([^)]*\\b[Hh]e\\b[^)]*\\)');
    final femalePattern = RegExp('$escaped\\.\\s*\\([^)]*\\b[Ss]he\\b[^)]*\\)');

    final maleCount = malePattern.allMatches(rawText).length;
    final femaleCount = femalePattern.allMatches(rawText).length;

    if (maleCount > 0 && maleCount > femaleCount) return CharacterGender.male;
    if (femaleCount > 0 && femaleCount > maleCount) {
      return CharacterGender.female;
    }
    return null;
  }

  /// Common English first names used in theatre for gender inference fallback.
  static const _femaleNames = {
    // Classical parts, same reason as the male list.
    'JANE', 'ELIZABETH', 'MARY', 'ANNE', 'SARAH', 'EMMA',
    'ALICE', 'CHARLOTTE', 'LUCY', 'JULIA', 'JULIET', 'OPHELIA',
    'KATE', 'KATHERINE', 'CATHERINE', 'KITTY', 'LYDIA', 'GEORGIANA',
    'PORTIA', 'VIOLA', 'ROSALIND', 'DESDEMONA', 'CORDELIA', 'HELENA',
    'HERMIA', 'TITANIA', 'MIRANDA', 'BEATRICE', 'HERO', 'CLEOPATRA',
    'ANTIGONE', 'ELECTRA', 'MEDEA', 'NORA', 'HEDDA', 'STELLA',
    'BLANCHE', 'LAURA', 'AMANDA', 'EMILY', 'DOROTHY', 'MARGARET',
    'MARTHA', 'ABIGAIL', 'JESSICA', 'MARIA', 'OLIVIA', 'CELIA',
    'PHOEBE', 'BIANCA', 'DIANA', 'RUTH', 'GRACE', 'HELEN',
    'ANNA', 'ROSA', 'CLARA', 'FLORENCE', 'ELEANOR', 'SYLVIA',
    'GWENDOLEN', 'CECILY', 'MABEL', 'GERTRUDE', 'REGAN', 'GONERIL',
    'NERISSA', 'ADRIANA', 'LUCIANA', 'ISABELLA', 'MARIANA', 'CALPURNIA',
    'OCTAVIA', 'CHARMIAN', 'VOLUMNIA', 'VIRGILIA', 'LAVINIA', 'TAMORA',
    'MARINA', 'THAISA', 'IMOGEN', 'HERMIONE', 'PERDITA', 'PAULINA',
    'URSULA', 'HIPPOLYTA', 'AUDREY', 'SILVIA', 'EMILIA', 'IRAS',
  };

  static const _maleNames = {
    // Hamlet and other classical parts that were defaulting to female.
    'JOHN', 'JAMES', 'HENRY', 'WILLIAM', 'THOMAS', 'GEORGE',
    'CHARLES', 'EDWARD', 'RICHARD', 'ROBERT', 'ARTHUR', 'DAVID',
    'MICHAEL', 'MARK', 'PETER', 'PAUL', 'JACK', 'TOM',
    'HAMLET', 'ROMEO', 'OTHELLO', 'MACBETH', 'PROSPERO', 'OBERON',
    'PUCK', 'LYSANDER', 'DEMETRIUS', 'BENEDICK', 'PETRUCHIO', 'IAGO',
    'CASSIO', 'ANTONIO', 'SHYLOCK', 'FALSTAFF', 'CALIBAN', 'ARIEL',
    'FITZWILLIAM', 'COLLINS', 'WICKHAM', 'BINGLEY', 'DARCY', 'STANLEY',
    'WILLY', 'TROY', 'WALTER', 'EDMUND', 'EDGAR', 'KENT',
    'GLOUCESTER', 'LEAR', 'HORATIO', 'LAERTES', 'CLAUDIUS', 'BANQUO',
    'MACDUFF', 'ROSS', 'SEBASTIAN', 'FERDINAND', 'VALENTINE', 'OLIVER',
    'ORLANDO', 'TOBY', 'ANDREW', 'MALVOLIO', 'SIMON', 'RALPH',
    'ROGER', 'JOSEPH', 'DANIEL', 'PHILIP', 'FRANK', 'ALFIE',
    'ARCHIE', 'ALBERT', 'ALFRED', 'FREDERICK', 'LEONARD', 'POLONIUS',
    'BARNARDO',
    'BERNARDO',
    'MARCELLUS',
    'FRANCISCO',
    'ROSENCRANTZ',
    'GUILDENSTERN',
    'FORTINBRAS', 'OSRIC', 'VOLTEMAND', 'CORNELIUS', 'REYNALDO', 'LUCIANUS',
    'MERCUTIO', 'TYBALT', 'BENVOLIO', 'CAPULET', 'MONTAGUE', 'ESCALUS',
    'PARIS', 'BALTHASAR', 'GRATIANO', 'BASSANIO', 'LORENZO', 'LAUNCELOT',
    'DOGBERRY', 'CLAUDIO', 'LEONATO', 'DON', 'BOTTOM', 'QUINCE',
    'FLUTE', 'SNOUT', 'STARVELING', 'THESEUS', 'EGEUS', 'ORSINO',
    'FESTE', 'AGUECHEEK', 'BELCH', 'ANTIPHOLUS', 'DROMIO', 'ANGELO',
    'LUCIO', 'POMPEY', 'BRUTUS', 'CASSIUS', 'CASCA', 'CAESAR',
    'ENOBARBUS', 'CORIOLANUS', 'MENENIUS', 'TIMON', 'APEMANTUS', 'ALCIBIADES',
    'TITUS', 'AARON', 'PERICLES', 'CYMBELINE', 'POSTHUMUS', 'IACHIMO',
    'LEONTES', 'POLIXENES', 'AUTOLYCUS', 'TRINCULO', 'STEPHANO', 'GONZALO',
    'ALONSO',
  };

  /// Infer gender using title prefixes, common names, script context, then default.
  static CharacterGender inferGender(String name, {String rawText = ''}) {
    // 1. Title prefix (most reliable)
    final fromTitle = _inferGenderFromTitle(name);
    if (fromTitle != null) return fromTitle;

    // 2. Common first names
    final upper = name.toUpperCase().trim();
    if (_femaleNames.contains(upper)) return CharacterGender.female;
    if (_maleNames.contains(upper)) return CharacterGender.male;

    // 3. Pronoun context from stage directions
    if (rawText.isNotEmpty) {
      final fromContext = _inferGenderFromContext(name, rawText);
      if (fromContext != null) return fromContext;
    }

    // 4. Default to female (larger Kokoro voice pool)
    return CharacterGender.female;
  }

  /// Titles/honorifics that are NOT valid character names on their own.
  /// These get captured by the regex when it backtracks on cast list entries
  /// like "MR. BENNET" (no trailing `. dialogue`).
  static const _titlePrefixes = {
    'MR',
    'MRS',
    'MS',
    'DR',
    'MISS',
    'REV',
    'PROF',
  };

  /// What one character name is written with, for a RegExp character class:
  /// capitals of any alphabet, digits ("SOLDIER 1", "MAN #2"), hyphens, and
  /// straight or curly apostrophes. Every pattern that looks for a name in
  /// capitals uses it; a name that one of them does not know ends up inside
  /// the speech before it. Needs `unicode: true`.
  static const _nameChars = r"\p{Lu}\p{M}0-9#. '’‘\-";

  /// The start of a name in capitals: "ANNA", "1ST WITCH", "Sir LUCIUS".
  static const _nameStart =
      r'(?:\d+(?:ST|ND|RD|TH) |(?:Mrs?|Ms|Miss|Sir|Lady|Lord|Dr)\.? (?=\p{Lu}{3}))?'
      r'\p{Lu}';

  /// A direction between the name and the speech, with the text it belongs to:
  /// "MORELL (amused). Ah", "HIGGINS [turning] Yes". A dash after it makes it
  /// the entry of a cast list: "ANNA (30s) - a nurse". "[185]" is a footnote.
  static const _cueDirection = r'(?:\([^)]*\)|\[(?!\d+\])[^\]]*\])';
  static const _afterCueDirection = r'[.:]?\s+(?![-–—])';

  /// In front of a line's text, once the name is known to be a character. The
  /// speech can stand on the next line, "HIGGINS [rising]", or go on after a
  /// dash, "LIZA [quietly]—but I owe you".
  static const _afterKnownCueDirection =
      '(?:$_afterCueDirection|[.:]\$|(?<=\\])(?:\$|(?=[-–—])))';

  /// In title case a sentence can start like a cue, "Regina (my daughter)
  /// said", so there a period is needed: "Mrs. Alving (rising)." or, inside,
  /// "Mrs. Alving (with a smile.)".
  static const _afterTitleCaseDirection =
      r'(?:[.:](?:\s+|$)|(?<=[.:!?]\))(?:\s+|$))';

  /// "Oswald", "Mrs. Alving", "Lady Bracknell", "First Gentleman", "Jean-Paul",
  /// "O'Brien", "Soldier 1": up to three words, and a title.
  static const _titleCaseWord =
      r"\p{Lu}(?:['’]\p{Lu})?[\p{Ll}\p{M}]+(?:['’-]\p{L}[\p{Ll}\p{M}]*)*";
  static const _titleCaseName =
      '(?:(?:Mrs?|Ms|Dr|Rev|Prof|St)\\.? )?'
      '$_titleCaseWord(?: $_titleCaseWord){0,2}(?: \\d+)? ?';

  static RegExp _nameRe(String pattern) =>
      RegExp(pattern, multiLine: true, unicode: true);

  /// Headings and page furniture that a numbered name must not be taken for:
  /// "ACT 1", "SCENE 2", "FTLN 0042".
  static const _notNumberedHeading = r'(?!(?:ACT|SCENE|FTLN)\b.*\d)';

  /// Detect character names from the raw text.
  /// Pattern varies by detected [_format].
  void _detectCharacters(String rawText) {
    _rolesLikeHeadings = _findRolesLikeHeadings(rawText);
    switch (_format) {
      case ScriptFormat.standard:
        _detectCharactersStandard(rawText);
        break;
      case ScriptFormat.nameOnOwnLine:
        _detectCharactersOwnLine(rawText);
        break;
      case ScriptFormat.titleCase:
        _detectCharactersTitleCase(rawText);
        break;
    }
  }

  /// Standard format: "ALL CAPS NAME. dialogue" on one line.
  void _detectCharactersStandard(String rawText) {
    // "NAME. dialogue" format
    final pattern = _nameRe('^($_nameStart[$_nameChars,&]+)\\. ');
    for (final match in pattern.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!);
    }

    _detectCuesWithDirection(rawText);

    // "NAME: dialogue" and "NAME (aside): dialogue" formats. Licensed
    // Stage Partners PDFs use this convention throughout.
    final colonInlinePattern = _nameRe(
      '^($_nameStart[$_nameChars,&/]+?)(?:\\s*\\([^)]*\\))?\\s*:\\s+\\S',
    );
    for (final match in colonInlinePattern.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!.trim());
    }

    // "NAME:" or "NAME (aside):" alone on a line.
    final colonPattern = _nameRe(
      '^($_nameStart[$_nameChars,&/]+?)(?:\\s*\\([^)]*\\))?\\s*:\\s*\$',
    );
    for (final match in colonPattern.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!.trim());
    }
  }

  /// "NAME (amused). dialogue", "NAME [turning] dialogue"
  void _detectCuesWithDirection(String rawText) {
    final pattern = _nameRe(
      '^($_nameStart[$_nameChars,&]+?)\\s*$_cueDirection$_afterCueDirection\\S',
    );
    for (final match in pattern.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!);
    }
  }

  /// Name-on-own-line format: "ALL CAPS NAME." alone on a line.
  void _detectCharactersOwnLine(String rawText) {
    // Character name on own line with trailing period: "MACBETH." — commas
    // allowed so shared cues like "MACBETH, LENNOX." are detected (and then
    // split into individuals by _detectMultiCharacterNames).
    final ownLineWithPeriod = _nameRe(
      '^($_nameStart[$_nameChars,&]+)\\.\\s*\$',
    );
    for (final match in ownLineWithPeriod.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!);
    }

    // Character name on own line WITHOUT period: "MACBETH", "MRS. BENNET",
    // "SOLDIER 1" (common in PDFKit-extracted text). Must be ALL CAPS, 2-30
    // chars, followed by a line that looks like dialogue (a sentence or
    // quotation, not another all-caps directive/header).
    // A direction may stand behind the name: "ORGON (to Cleante)".
    final ownLineNoPeriod = _nameRe(
      '^($_nameStart[$_nameChars,&]{1,49})(?:\\([^)]*\\)\\.?)?\$',
    );
    final dialogueStart = RegExp(
      r'''^(?:\p{Ll}|\p{Lu}\p{Ll}|I\b|["'“‘’])''',
      unicode: true,
    );
    final sourceLines = rawText.split('\n');
    final pageHeaders = _pageHeaders(sourceLines);
    final sharedCues = <String>[];
    // Names with a shout below them, and names with a sentence below them.
    final aboveShout = <(int, String)>[];
    final aboveSentence = <String>{};
    for (var i = 0; i + 1 < sourceLines.length; i++) {
      final match = ownLineNoPeriod.firstMatch(sourceLines[i].trim());
      if (match == null) continue;
      final name = match.group(1)!.trim();
      // Skip common stage directions and headers.
      if (_isStageDirectionOrHeader(name)) continue;
      final isShared = name.contains(',');
      if (name.endsWith('.') || (name.length > 30 && !isShared)) continue;
      if (_contractionRe.hasMatch(name) || pageHeaders.contains(name)) continue;

      // The bare all-caps shape is ambiguous (directives and shouted text
      // have it too). Only accept it when the next nonempty line looks like
      // this format's dialogue — a sentence/quotation, or an all-caps shout.
      // Skip blank lines and a parenthetical stage direction that can sit
      // between the name and its line ("MACBETH\n(Aside.)\nTo be.").
      var nextIndex = i + 1;
      while (nextIndex < sourceLines.length &&
          sourceLines[nextIndex].trim().isEmpty) {
        nextIndex++;
      }
      if (nextIndex >= sourceLines.length) continue;
      var next = sourceLines[nextIndex].trimLeft();
      if (next.startsWith('(') || next.startsWith('[')) {
        nextIndex++;
        while (nextIndex < sourceLines.length &&
            sourceLines[nextIndex].trim().isEmpty) {
          nextIndex++;
        }
        if (nextIndex >= sourceLines.length) continue;
        next = sourceLines[nextIndex].trimLeft();
      }
      final isShout = _isAllCapsLine(next);
      if (isShout) {
        // "THE SEAGULL", "A PLAY", "ACT I": a title above the first heading.
        final after = sourceLines
            .skip(nextIndex + 1)
            .firstWhere((line) => line.trim().isNotEmpty, orElse: () => '')
            .trim();
        if ([
          next,
          after,
        ].any((l) => _actHeaderRe.hasMatch(l) || _sceneHeaderRe.hasMatch(l))) {
          continue;
        }
      }
      if (!dialogueStart.hasMatch(next) && !isShout) continue;
      if (isShared) {
        if (!isShout) sharedCues.add(name);
      } else if (isShout) {
        aboveShout.add((i, name));
      } else {
        aboveSentence.add(name);
        _addCharacterCandidate(name);
      }
    }

    // "NO!" under "MACBETH" is a shout. "OH WHAT A DAY" under "OH WHAT A
    // MORNING" is the second line of a song: the first stands right under a
    // name, or nowhere else and without a period in the line below.
    final sung = <int>{};
    for (final (i, name) in aboveShout) {
      final above = i == 0 ? '' : sourceLines[i - 1].trim();
      final aboveName = ownLineNoPeriod.firstMatch(above)?.group(1)?.trim();
      if (!aboveSentence.contains(name) &&
          (sung.contains(i - 1) || aboveSentence.contains(aboveName))) {
        sung.add(i);
        continue;
      }
      final isOnce =
          aboveShout.where((other) => other.$2 == name).length == 1 &&
          !aboveSentence.contains(name);
      final below = sourceLines
          .skip(i + 1)
          .firstWhere((line) => line.trim().isNotEmpty);
      if (isOnce && !RegExp(r'[.!?…]\W*$').hasMatch(below)) {
        sung.add(i);
        continue;
      }
      _addCharacterCandidate(name);
    }

    // Dialogue on same line: "MACBETH. Speak if you can."
    final sameLine = _nameRe('^($_nameStart[$_nameChars,&]+)\\. \\S');
    for (final match in sameLine.allMatches(rawText)) {
      _addCharacterCandidate(match.group(1)!);
    }

    _detectCuesWithDirection(rawText);

    // "MACBETH, LENNOX" without a period looks like the list of people above
    // a scene, so it is a cue only when each of them has lines of their own.
    for (final name in sharedCues) {
      if (name.split(',').every((p) => knownCharacters.contains(p.trim()))) {
        _addCharacterCandidate(name);
      }
    }
  }

  /// A verb in a shouted line ("I WON'T GO", "THAT'S IT"). Names have an
  /// apostrophe too, but not these.
  static final _contractionRe = RegExp(
    r"N['’]T\b|['’](?:LL|RE|VE|D|M)\b"
    r"|\b(?:IT|THAT|WHAT|WHO|WHERE|THERE|HERE|HE|SHE|HOW|LET)['’]S\b",
  );

  /// The lines of [sourceLines] that end in a number but are no numbered role
  /// ("SOLDIER 1"): "PART 2", or a page header, "HAMLET 47". A header has
  /// another number on every page, so no such line repeats, and the numbers
  /// do not start with the first pages or the name is that of a character.
  /// The title of the play is one too where it nearly always stands next to a
  /// page number or above the heading of an act. MACBETH heads the pages of his play
  /// and has cues as well: those stand anywhere.
  static Set<String> _pageHeaders(List<String> sourceLines) {
    final numbered = _nameRe(r'^(\p{Lu}.*?) (\d{1,4})$');
    final part = RegExp(
      r'^(?:PART|CHAPTER|PAGE|BOOK|VOLUME|SECTION|EPISODE|SONG|NUMBER|CUE|FTLN)'
      r'\b',
    );
    final count = <String, int>{};
    // The number of every line as it is written: "FTLN 0001" has zeros.
    final numbersOf = <String, Map<String, int>>{};
    for (final line in sourceLines) {
      final text = line.trim();
      count[text] = (count[text] ?? 0) + 1;
      final match = numbered.firstMatch(text);
      if (match == null) continue;
      (numbersOf[match.group(1)!] ??= {})[text] = int.parse(match.group(2)!);
    }
    final headers = <String>{};
    numbersOf.forEach((name, numbers) {
      final isRole =
          !part.hasMatch(name) &&
          (numbers.keys.any((line) => count[line]! > 1) ||
              (!count.containsKey(name) &&
                  numbers.length < 10 &&
                  numbers.values.any((number) => number <= 2)));
      if (!isRole) headers.addAll(numbers.keys);
    });

    final lines = [
      for (final line in sourceLines)
        if (line.trim().isNotEmpty) line.trim(),
    ];
    final pageNumber = RegExp(r'^\d{1,4}$');
    final heading = RegExp(r'^(?:ACT|SCENE)\b');
    final atPageMark = <String, int>{};
    for (var i = 0; i < lines.length; i++) {
      // Below a heading it is a cue: NARRATOR opens every scene.
      final below = i + 1 < lines.length ? lines[i + 1] : '';
      if (i > 0 && pageNumber.hasMatch(lines[i - 1]) ||
          pageNumber.hasMatch(below) ||
          heading.hasMatch(below)) {
        atPageMark[lines[i]] = (atPageMark[lines[i]] ?? 0) + 1;
      }
    }
    atPageMark.forEach((line, times) {
      if (count[line]! >= 4 && times * 5 > count[line]! * 4) headers.add(line);
    });
    return headers;
  }

  /// ALL-CAPS words that begin a front-matter/running header, never a
  /// character name. Used to reject phantom characters from header/notice
  /// lines ("COPYRIGHT NOTICE:", "STAGE DIRECTIONS:", "CAST:", ...).
  static const Set<String> _nonCharacterHeaderWords = {
    'COPYRIGHT',
    'NOTICE',
    'NOTICES',
    'STAGE',
    'DIRECTIONS',
    'CAST',
    'CHARACTERS',
    'CREDITS',
    'ATTRIBUTION',
    'PROHIBITION',
    'PERFORMANCE',
    'RECORDING',
    'REPRODUCTION',
    'BROADCAST',
    'UNAUTHORIZED',
    'REQUIRED',
    'ALTERATIONS',
    'CONTENTS',
    'PREFACE',
    'SYNOPSIS',
    'INTRODUCTION',
    'PROLOGUE',
    'EPILOGUE',
    'INTERLUDE',
    'SCENES',
    'CREDIT',
    'MUSICAL',
    'RECITATIVE',
    'BALLAD',
    'TABLE',
    'AUTHOR',
    'PUBLISHER',
    'FTLN',
  };

  /// The names in this script that begin with one of
  /// [_nonCharacterHeaderWords] and are roles all the same.
  Set<String> _rolesLikeHeadings = const {};

  /// STAGE MANAGER in "Our Town" is a role when there are two cues: a credit,
  /// "STAGE MANAGER: Joe Cole", stands there once. PROLOGUE can be a role with
  /// a single speech, so there the speech has to follow, on the same line or
  /// right below. What follows the heading is a blank line, "Spoken by MR.
  /// BETTERTON" or somebody else's cue. Where all names stand alone and without
  /// a period, "PROLOGUE" above "A street at night." is a heading too, but the
  /// Prologue of "A Midsummer Night's Dream" does that twice.
  Set<String> _findRolesLikeHeadings(String rawText) {
    final count = <String, int>{};
    for (final m in _nameRe(
      r'^(STAGE MANAGER|STAGE HAND|AUTHOR|PUBLISHER)(?: \d+)?'
      '(?:\\s*$_cueDirection)?(?:[.:]\\s|[ \t]*\$)',
    ).allMatches(rawText)) {
      count[m.group(1)!] = (count[m.group(1)!] ?? 0) + 1;
    }
    const speech =
        r'(?!(?:Spoken|Written|SPOKEN|WRITTEN|By|by|Enter|Act|Scene)\b'
        r'|[(\[].*[)\]]$)'
        '(?!$_nameStart[$_nameChars,&]+$_cueDirection?(?:[.:]\\s|\$))'
        r'(?=.*\p{Ll})';
    final spoken = _nameRe(
      '^(PROLOGUE|EPILOGUE)(?:[.:]|\\s*$_cueDirection[.:]?)(?: |[ \t]*\\n)'
      '$speech',
    );
    if (_format == ScriptFormat.nameOnOwnLine) {
      final alone = _nameRe('^(PROLOGUE|EPILOGUE)[ \t]*\\n$speech');
      for (final m in alone.allMatches(rawText)) {
        count[m.group(1)!] = (count[m.group(1)!] ?? 0) + 1;
      }
    }
    return {
      for (final MapEntry(:key, :value) in count.entries)
        if (value > 1) key,
      for (final m in spoken.allMatches(rawText)) m.group(1)!,
    };
  }

  bool _isRoleLikeHeading(String name) => _rolesLikeHeadings.any(
    (role) =>
        name == role ||
        (name.startsWith(role) &&
            RegExp(
              r'^(?: \d+$| AND | & |, |/)',
            ).hasMatch(name.substring(role.length))),
  );

  /// True when [line] (ignoring punctuation/whitespace/numbers) is all
  /// uppercase — a shouted dialogue line ("NO!", "IT IS TIME.").
  static bool _isAllCapsLine(String line) {
    final letters = line.replaceAll(RegExp(r'[^A-Za-z]'), '');
    if (letters.length < 2) return false;
    return letters == letters.toUpperCase();
  }

  /// Check if an ALL-CAPS name is actually a stage direction or header.
  static bool _isStageDirectionOrHeader(String name) {
    const skip = {
      'ACT',
      'SCENE',
      'ENTER',
      'EXIT',
      'EXEUNT',
      'ALARUM',
      'ALARUMS',
      'FLOURISH',
      'THUNDER',
      'LIGHTNING',
      'FRONT MATTER',
      'CONTENTS',
      'SYNOPSIS',
      'CHARACTERS IN THE PLAY',
      'TEXTUAL INTRODUCTION',
      'THE TRAGEDY OF MACBETH',
      'THE END',
      'FINIS',
      'ACT 1',
      'ACT 2',
      'ACT 3',
      'ACT 4',
      'ACT 5',
    };
    if (skip.contains(name)) return true;
    // Skip if it starts with Enter/Exit/Exeunt
    if (name.startsWith('ENTER') ||
        name.startsWith('EXIT') ||
        name.startsWith('EXEUNT'))
      return true;
    return false;
  }

  /// Title-case format: "Name. dialogue" (e.g., First Folio Shakespeare).
  /// Stores names as UPPERCASE. For large inputs, requires 2+ occurrences
  /// to filter noise; for small inputs, 1 occurrence is enough since
  /// format detection already confirmed title-case style.
  void _detectCharactersTitleCase(String rawText) {
    final pattern = _nameRe('^\\s*($_titleCaseName)$_cueDirection?\\.\\s');
    final counts = <String, int>{};
    for (final match in pattern.allMatches(rawText)) {
      final name = match.group(1)!.trim().toUpperCase();
      counts[name] = (counts[name] ?? 0) + 1;
    }
    // For small inputs (< 10 total matches), accept names with 1 occurrence
    // since format detection already confirmed title-case style.
    final totalMatches = counts.values.fold<int>(0, (a, b) => a + b);
    final minOccurrences = totalMatches >= 10 ? 2 : 1;
    for (final entry in counts.entries) {
      if (entry.value >= minOccurrences) {
        final name = entry.key;
        if (name.length < 2 || name.length > 50) continue;
        if (_titlePrefixes.contains(name) || _isEnterExitLine(name)) continue;
        if (RegExp(
          r'^(ACT|SCENE|SETTING|NOTE|PRODUCTION|ACTUS|SCENA|SCOENA)\b',
        ).hasMatch(name))
          continue;
        knownCharacters.add(name);
      }
    }
  }

  /// Validate and add a character name candidate.
  void _addCharacterCandidate(String rawName) {
    var name = rawName.trim();
    if (name.length < 2 || name.length > 50) return;
    if (RegExp(r'^(ACT|SCENE|SETTING|NOTE|PRODUCTION)\b').hasMatch(name)) {
      return;
    }
    if (_titlePrefixes.contains(name)) return;
    // The start of a list, cut at a title: "DORINE, MR" of "DORINE, MR. LOYAL".
    if (name.contains(',') &&
        _titlePrefixes.contains(name.split(',').last.trim())) {
      return;
    }
    // Reject front-matter / running headers that the colon-cue and name-cue
    // detectors would otherwise mistake for characters ("COPYRIGHT NOTICE:",
    // "STAGE DIRECTIONS:", "CAST:", "SCENES", ...). The first word is enough,
    // but for a few names that are roles in some plays.
    final firstWord = name.split(RegExp(r'\s+')).first;
    if (_nonCharacterHeaderWords.contains(firstWord) &&
        !_isRoleLikeHeading(name)) {
      return;
    }
    // "TRANSCRIBER’S NOTE:", "DIRECTOR'S NOTES:"
    if (RegExp(r"['’]S? NOTES?$").hasMatch(name)) return;

    // The end of a quoted letter ("HAMLET.’") and a stamp ("MAR 2 3 201").
    if (RegExp(r"['’‘\-]$").hasMatch(name)) return;
    if (name
        .split(RegExp(r'[,/&]| AND '))
        .any((part) => RegExp(r'\d+').allMatches(part).length > 1)) {
      return;
    }
    // A sentence: "WAR IS OVER"
    if (RegExp(r'\s(?:IS|ARE|WAS|WERE|HAS|HAVE|NOT)\b').hasMatch(name)) return;
    // A publisher: "METHUEN & CO."
    if (RegExp(r'& (?:CO|SONS?)\b').hasMatch(name)) return;

    // Reject fragments: very short ALL-CAPS strings that aren't real names
    // (e.g. "EA", "INE" from broken markdown parsing)
    final letters = _nameRe(r'\p{L}').allMatches(name).length;
    if (letters < 2) return;

    // Reject names that contain ". " followed by more text (e.g. "JANE. MI",
    // "ELIZABETH. E") — these are broken character cue + dialogue fragments
    if (_nameRe(r'\.\s+[\p{Lu}0-9]').hasMatch(name) &&
        !name.startsWith(
          _nameRe(
            r'MR|DR|SIR|(?:MS|ST|REV|PROF|CAPT|COL|LT|SGT|GEN|FR)\.|Mrs?\.|Dr\.'
            // Initials: "J.B. PRIEST"
            r'|(?:\p{Lu}\.\s?){1,3}\p{Lu}{3}',
          ),
        )) {
      // The speaker is still what stands before the first period: a speech
      // can open with a shout ("ANNA. DON'T. Come back."). With a comma it
      // is the rest of a list ("BASILDON, MRS. MARCHMONT, …").
      final speaker = name.substring(0, name.indexOf('.'));
      // "MKS. BENNET" is a misread title: the merge of similar names below
      // finds the character, "MKS" alone would be a new one.
      if (_misreadTitleRe.hasMatch(speaker)) {
        knownCharacters.add(name);
      } else if (!speaker.contains(',') &&
          (!speaker.contains(' ') || !_beforeShout.add(speaker))) {
        // "FATHER ILL. COME AT ONCE." is a telegram: two words count as a
        // name when they stand there twice.
        _addCharacterCandidate(speaker);
      }
      return;
    }

    knownCharacters.add(name);
  }

  final _beforeShout = <String>{};

  /// "FIRST ACT" alone on its line is the heading "ACT FIRST".
  static String _turnActHeadings(String text) => text.replaceAllMapped(
    RegExp(
      r'^ ?(?:THE )?(FIRST|SECOND|THIRD|FOURTH|FIFTH) ACT\.?$'
      r'|^ ?(?:The )?(First|Second|Third|Fourth|Fifth) Act$',
      multiLine: true,
    ),
    (m) => 'ACT ${(m.group(1) ?? m.group(2))!.toUpperCase()}',
  );

  static final _misreadTitleRe = RegExp(
    r'^(?:M[^AEIOUY ]{1,2}|[^AEIOUY ]R[S5])$',
  );

  /// Strip markdown bold/italic markers so character names parse correctly.
  /// "**MRS. BENNET.** Hello" → "MRS. BENNET. Hello"
  /// Only strips bold markers (** and ***), not headings or rules,
  /// to avoid breaking plain-text Gutenberg files.
  static String _stripMarkdown(String text) {
    // Bold/bold-italic: ***text*** or **text**
    text = text.replaceAll(RegExp(r'\*{2,3}'), '');
    // An italic name: "_Ari._ All hail, great master!"
    text = text.replaceAllMapped(
      _nameRe(r'^_(\p{Lu}[^_\n]{0,40}\.)_(?= )'),
      (m) => m.group(1)!,
    );
    // Markdown heading markers (only if followed by a letter — avoids
    // stripping Gutenberg *** markers which are already removed)
    text = text.replaceAll(RegExp(r'^#{1,6}\s+(?=[A-Z])', multiLine: true), '');
    return text;
  }

  /// Strip Project Gutenberg preamble (before "*** START OF") and
  /// postamble (after "*** END OF") if present.
  static String _stripGutenbergWrapper(String text) {
    final startMatch = RegExp(
      r'\*\*\* ?START OF .+\*\*\*.*\n',
    ).firstMatch(text);
    if (startMatch != null) {
      text = text.substring(startMatch.end);
    }
    final endMatch = RegExp(r'\*\*\* ?END OF ').firstMatch(text);
    if (endMatch != null) {
      text = text.substring(0, endMatch.start);
    }
    // Strip table of contents + Dramatis Personæ preamble. A TOC repeats the
    // first real act/scene header; _stripPreamble selects that second copy.
    text = _stripPreamble(text);
    // A spoken "End of Play" can appear well before the actual ending.
    // Only trim a final marker directly followed by author matter, allowing
    // known page furniture in between, never intervening dialogue or scenes.
    final endings = RegExp(
      r'^[ \t]*End of Play\.?[ \t]*\r?$',
      multiLine: true,
      caseSensitive: false,
    ).allMatches(text).toList();
    final authorHeading = RegExp(
      r'^[ \t]*About the Authors?[ \t]*\r?$',
      multiLine: true,
      caseSensitive: false,
    );
    if (endings.isEmpty) return text;
    final lineCounts = <String, int>{};
    for (final line in text.split('\n')) {
      final value = line.trim();
      lineCounts[value] = (lineCounts[value] ?? 0) + 1;
    }
    // Examine only the final marker. Retain ambiguous text rather than
    // searching backwards and repeatedly rescanning a potentially huge tail.
    final ending = endings.last;
    final before = text.substring(0, ending.start).trimRight();
    final previous = before.substring(before.lastIndexOf('\n') + 1).trim();
    // A separate speaker cue owns the following line, even at the ending.
    if (previous.endsWith(':') ||
        _nameRe('^$_nameStart[$_nameChars]+\$').hasMatch(previous)) {
      return text;
    }
    final after = text.substring(ending.end);
    final author = authorHeading.firstMatch(after);
    if (author == null) return text;
    final gap = _stripPublisherWatermarks(after.substring(0, author.start));
    final onlyFurniture = gap.split('\n').every((line) {
      final value = line.trim();
      if (value.isEmpty || RegExp(r'^\d{1,4}$').hasMatch(value)) return true;
      return value.length >= 8 &&
          value.length <= 60 &&
          value.contains(' ') &&
          value != value.toUpperCase() &&
          !RegExp(r'[:.!?()]').hasMatch(value) &&
          (lineCounts[value] ?? 0) >= 3;
    });
    if (onlyFurniture) {
      text = text.substring(0, ending.start);
    }
    return text;
  }

  /// Strip TOC and cast list that precede the actual play text.
  ///
  /// Detects a repeated first act/scene header or a cast section before ACT I.
  static String _stripPreamble(String text) {
    final actOnePattern = RegExp(
      r'^[ \t]*(?:ACT\s+(?:THE\s+)?(?:I(?:\b|$)|1\b|FIRST|ONE[ \t]*$)\.?|Actus\s+Primus)',
      multiLine: true,
      caseSensitive: false,
    );
    final matches = actOnePattern.allMatches(text).toList();

    String headerLine(RegExpMatch match) {
      final end = text.indexOf('\n', match.start);
      // Normalize punctuation (commas, colons, em-dashes, periods) so a TOC
      // entry "Act I, Scene 1" matches the body header "Act I Scene 1", and
      // "Act I Scene 1—Earth and Thereabouts" matches across the em-dash.
      return text
          .substring(match.start, end < 0 ? text.length : end)
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9 ]+'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
    }

    if (matches.length >= 2) {
      // Choose the second copy of the first header, not the last ACT I match:
      // modern scripts prefix every scene with "Act I", so taking the last
      // match discards all but the final scene.
      final firstHeader = headerLine(matches.first);
      RegExpMatch? actualStart;
      for (final match in matches.skip(1)) {
        final header = headerLine(match);
        // A list that says "ACT I. Morning-room" can stand above "FIRST ACT".
        if (header == firstHeader ||
            (RegExp(r'^act (?:the )?(?:first|one|i|1)$').hasMatch(header) &&
                _anyActRe.hasMatch(
                  text.substring(matches.first.end, match.start),
                ))) {
          actualStart = match;
          break;
        }
      }
      // The first play of several in one file is no contents list either.
      if (actualStart != null &&
          _isPlay(text.substring(matches.first.end, actualStart.start))) {
        actualStart = null;
      }
      if (actualStart != null) {
        // A heading on every page is no contents list: the play is under it.
        final copies = matches.where((m) => headerLine(m) == firstHeader);
        final between = text.substring(matches.first.end, actualStart.start);
        final isPageHeader =
            !_anyActRe.hasMatch(between) &&
            (copies.length > 2 ||
                _hasRepeatedCue(between) ||
                (!_castListRe.hasMatch(between) &&
                    !_prologueRe.hasMatch(between) &&
                    _cuesIn(between).isNotEmpty));
        text = isPageHeader
            ? text.substring(matches.first.start)
            : _prologueOf(text.substring(0, actualStart.start)) +
                  text.substring(actualStart.start);
      }
    } else if (matches.length == 1) {
      final dramatisMatch = RegExp(
        r'(?:Dramatis\s+Person|Cast\s+of\s+Characters|CHARACTERS)',
        caseSensitive: false,
      ).firstMatch(text);
      if (dramatisMatch != null && dramatisMatch.start < matches[0].start) {
        text =
            _prologueOf(text.substring(0, matches[0].start)) +
            text.substring(matches[0].start);
      }
    }
    return text;
  }

  static final _anyActRe = RegExp(
    r'^[ \t]*(?:ACT\s|Actus\s)',
    multiLine: true,
    caseSensitive: false,
  );
  static final _prologueRe = RegExp(
    r'^[ \t]*(?:THE[ \t]+)?PROLOGUE\.?[ \t]*$',
    multiLine: true,
    caseSensitive: false,
  );
  static final _castListRe = RegExp(
    r'^[ \t]*(?:Dramatis\s+Person|Cast\s+of\s+Characters'
    r'|(?:The\s+)?Characters\b|Persons\s+of\s+the\s+Play)',
    multiLine: true,
    caseSensitive: false,
  );

  /// Names with their speech, on the same line or on the one below.
  static List<String> _cuesIn(String text) => [
    for (final m in _nameRe(
      '^[ \\t]*($_nameStart[$_nameChars]*?)$_cueDirection?'
      '(?:[.:][ \\t]+(?=\\S)|[.:]?[ \\t]*\\n(?=[ \\t]*\\S))',
    ).allMatches(text))
      if (!_prologueRe.hasMatch(m.group(1)!)) m.group(1)!,
  ];

  static bool _isPlay(String text) {
    final cues = [
      for (final cue in _cuesIn(text))
        if (!RegExp(r'^(?:ACT|SCENE)\b').hasMatch(cue)) cue,
    ];
    return cues.length >= 20 && cues.toSet().length * 2 <= cues.length;
  }

  static bool _hasRepeatedCue(String text) {
    final cues = _cuesIn(text);
    return cues.toSet().length < cues.length;
  }

  /// The prologues in the pages before the first act that somebody speaks: a
  /// name stands at the speech. The cast list can stand on either side of it.
  static String _prologueOf(String frontMatter) {
    final lastAct = _anyActRe.allMatches(frontMatter).lastOrNull;
    final pages = frontMatter.substring(lastAct?.end ?? 0);
    final headings = _prologueRe.allMatches(pages).toList();
    final spoken = StringBuffer();
    for (var i = 0; i < headings.length; i++) {
      var prologue = pages.substring(
        headings[i].start,
        i + 1 < headings.length ? headings[i + 1].start : null,
      );
      final castList = _castListRe.firstMatch(prologue);
      if (castList != null) prologue = prologue.substring(0, castList.start);
      if (_cuesIn(prologue).isNotEmpty) {
        spoken.write('${prologue.trimRight()}\n\n');
      }
    }
    return spoken.toString();
  }

  /// Auto-detect the script formatting convention.
  static ScriptFormat _detectFormat(String rawText) {
    // Count lines matching each pattern
    // "NAME. dialogue" or "NAME: dialogue" or "NAME:"
    final standardCount =
        _nameRe(
          '^$_notNumberedHeading$_nameStart[$_nameChars,&]+[.:] \\S',
        ).allMatches(rawText).length +
        _nameRe(
          '^$_notNumberedHeading$_nameStart[$_nameChars]+:\\s*\$',
        ).allMatches(rawText).length;

    final ownLineCount = _nameRe(
      '^$_notNumberedHeading$_nameStart[$_nameChars&]+'
      '(?:\\([^)]*\\))?\\.?\\s*\$',
    ).allMatches(rawText).length;

    // Title case: optionally indented capitalized word + period + space + text
    final titleCaseCount = _nameRe(
      '^\\s*$_titleCaseName$_cueDirection?\\. \\S',
    ).allMatches(rawText).length;

    // Standard format takes priority when it has clear matches
    if (standardCount >= 5 &&
        standardCount >= ownLineCount &&
        standardCount >= titleCaseCount) {
      return ScriptFormat.standard;
    }
    // Name-on-own-line: 2+ matches is enough if it leads
    if (ownLineCount >= 2 && ownLineCount >= titleCaseCount) {
      return ScriptFormat.nameOnOwnLine;
    }
    // Title-case: 2+ matches is enough if it leads
    if (titleCaseCount >= 2 && titleCaseCount > standardCount) {
      return ScriptFormat.titleCase;
    }
    // For very small inputs: if only one format matches, use it
    if (ownLineCount > 0 && standardCount == 0) {
      return ScriptFormat.nameOnOwnLine;
    }
    if (titleCaseCount > 0 && standardCount == 0) {
      return ScriptFormat.titleCase;
    }
    // Default to standard
    return ScriptFormat.standard;
  }

  static String _stripLineIndentation(String text) {
    return text.replaceAll(RegExp(r'^[ \t]+', multiLine: true), '');
  }

  static String _stripPublisherWatermarks(String text) {
    return text
        .replaceAll(_stagePartnersFooterRe, '')
        .replaceAll(_stagePartnersCopyrightRe, '')
        .replaceAll(_stagePartnersLicenseRe, '');
  }

  /// A tab after the name ("ANNA.\tHello"), as word processors write it, or a
  /// space that does not break is a space like any other. Runs of spaces and
  /// blank lines say nothing, and some patterns take very long on them.
  static String _simplifyWhitespace(String text) => text
      .replaceAll('\r\n', '\n')
      .replaceAll(RegExp(r'[\r\f\v\u0085\u2028\u2029]'), '\n')
      .replaceAll(RegExp(r'[^\S\n]+'), ' ')
      .replaceAll(RegExp(r'(?:\n ?){12,}'), '\n' * 12);

  /// Put a title back in front of its name: "I met Mrs." / "Alving. She left"
  /// would read as a cue of somebody called ALVING.
  static String _joinTitles(String text) => text.replaceAllMapped(
    RegExp(r'\b(Mrs?|MRS?|Ms|MS|Dr|DR)\.[ \t]*\n(?=\p{Lu})', unicode: true),
    (m) => '${m.group(1)}. ',
  );

  /// Dehyphenate OCR line breaks: "dan-\ngerous" → "dangerous".
  /// PDF OCR often splits words at line breaks with hyphens.
  static String _dehyphenate(String text) {
    // Match: lowercase letter, hyphen, newline, optional whitespace, lowercase letter
    // This avoids dehyphenating intentional hyphens (e.g., "well-known")
    return text.replaceAllMapped(
      RegExp(r'([a-z])-\n\s*([a-z])'),
      (m) => '${m.group(1)}${m.group(2)}',
    );
  }

  /// Merge OCR-garbled character names into their correct counterparts.
  ///
  /// Handles:
  /// 1. Trailing punctuation: "LYDIA. .." → LYDIA
  /// 2. OCR garbage detection: rare names with no vowels
  /// 3. Fuzzy matches (edit distance ≤ 2): BNGLEY→BINGLEY, FHTZWILLIAM→FITZWILLIAM
  ///    Only merges when one name is rare (≤ 2 occurrences) — prevents merging
  ///    legitimate characters like MR. BENNET / MRS. BENNET.
  /// 4. Title variant normalization: MR. DARCY→DARCY (only when DARCY is more common)
  void _mergeOcrCharacterNames(String rawText) {
    if (knownCharacters.length < 2) return;

    final toRemove = <String>{};
    final toAlias = <String, String>{};
    final garbageCandidates = <String>{};

    // Count how often each character name appears as a cue in the raw text
    final counts = <String, int>{};
    for (final name in knownCharacters) {
      final escaped = RegExp.escape(name);
      counts[name] = RegExp(
        '^$escaped\\.\\s',
        multiLine: true,
      ).allMatches(rawText).length;
    }

    for (final name in knownCharacters) {
      // 1. Strip trailing punctuation/dots from names ("LYDIA. .." → "LYDIA")
      final cleaned = name.replaceAll(RegExp(r'[.\s]+$'), '').trim();
      if (cleaned != name &&
          cleaned.isNotEmpty &&
          knownCharacters.contains(cleaned)) {
        toAlias[name] = cleaned;
        toRemove.add(name);
        continue;
      }

      // 2. OCR garbage: no vowels in a 4+ letter name, with two cues at most.
      // The vowel may be an accented letter ("BJÖRN") or a Y ("FLYNN"), but
      // "BY MR" is a credit: "EPILOGUE" / "BY MR. COLMAN".
      final letters = name.replaceAll(_nameRe(r'\P{L}'), '');
      if (RegExp(r'^[B-DF-HJ-NP-TV-Zb-df-hj-np-tv-z]{4,}$').hasMatch(letters) &&
          (!letters.toUpperCase().contains('Y') || name.startsWith('BY ')) &&
          RegExp(
                '^${RegExp.escape(name)}(?:[.:]|\\s*[(\\[]|\$)',
                multiLine: true,
                unicode: true,
                // "Dr. Ng." is stored in capitals.
                caseSensitive: _format != ScriptFormat.titleCase,
              ).allMatches(rawText).length <=
              2) {
        garbageCandidates.add(name);
      }
    }

    // One name typed with a straight and with a curly apostrophe, or as "Miss
    // HILL" and "MISS HILL", is one person, however often each spelling occurs.
    for (final name in knownCharacters) {
      final straight = name.replaceAll(RegExp('[’‘]'), "'").toUpperCase();
      if (straight != name && knownCharacters.contains(straight)) {
        toAlias[name] = straight;
        toRemove.add(name);
      }
    }

    // 3. Fuzzy match: only merge rare names (≤ 2 occurrences) into common
    // ones. Pick the CLOSEST candidate, not the first within threshold —
    // taking the first in set-iteration order sent "MRS, BENNET" (distance 1
    // from MRS. BENNET) to MR. BENNET (distance 2), swapping the speakers.
    final nameList = knownCharacters.toList();
    final notLetter = _nameRe(r'\P{L}');
    for (final name in nameList) {
      if (toRemove.contains(name)) continue;
      final nameCount = counts[name] ?? 0;
      if (nameCount > 2) continue; // Not a rare name — don't fuzzy match
      if (name.length < 4) continue;

      // Scale threshold: short names (≤5 chars) need exact-minus-1, mid
      // names allow 2 edits (prevents MARY→DARCY), and long names (≥8)
      // allow 3 — "MKS BENNEE" → "MRS. BENNET" is 3 edits (field case from
      // a scanned import). The rare-only / first-letter / merge-into-more-
      // common guards all still apply.
      final maxDist = name.length <= 5 ? 1 : (name.length >= 8 ? 3 : 2);
      bool? isRealName;
      String? best;
      var bestDist = maxDist + 1;
      var bestCount = -1;
      for (final candidate in nameList) {
        if (candidate == name || toRemove.contains(candidate)) continue;
        final candidateCount = counts[candidate] ?? 0;
        if (candidateCount <= nameCount)
          continue; // Merge INTO more common name

        // MR. BENNET and MRS. BENNET are edit-distance 1 but are two PEOPLE —
        // never fuzzy-merge names that differ only in their title.
        if (_isConflictingTitleVariant(name, candidate)) continue;
        // "SOLDIER 1" and "SOLDIER 2" are two roles, not a misread digit.
        if (_differOnlyInNumber(name, candidate)) continue;
        if (_differInRoleWords(name, candidate)) continue;
        // OCR rarely corrupts the leading capital; requiring it blocks
        // real-but-rare characters from vanishing into lookalikes (ANNE→JANE).
        if (name[0] != candidate[0]) continue;

        final dist = _editDistance(name, candidate);
        if (dist == 0 || dist > maxDist) continue;
        if (isRealName ??= _occursOutsideCues(name, rawText)) {
          // Unless it is the same name with an "H" read as "II".
          String letters(String s) =>
              s.replaceAll(notLetter, '').replaceAll('II', 'H');
          if (letters(name) != letters(candidate)) continue;
        }
        if (dist < bestDist ||
            (dist == bestDist && candidateCount > bestCount)) {
          best = candidate;
          bestDist = dist;
          bestCount = candidateCount;
        }
      }
      if (best != null) {
        toAlias[name] = best;
        toRemove.add(name);
      }
    }

    for (final name in garbageCandidates) {
      if (!toAlias.containsKey(name)) {
        toRemove.add(name);
      }
    }

    // 4. Title variant: "MR. DARCY" when "DARCY" exists and is more common.
    // Only merge rare titled variants (≤ 3 occurrences) — a character like
    // LADY MACBETH (60 lines) is distinct from MACBETH, not a title variant.
    // So is LADY MONTAGUE with her 2: under a woman's title the bare surname
    // is nearly always her husband or father, however little she says.
    for (final name in nameList) {
      if (toRemove.contains(name)) continue;
      final nameCount = counts[name] ?? 0;
      if (nameCount > 3) continue; // Not a rare variant — keep as distinct
      if (RegExp(r'^(?:LADY|MRS|MISS|MS)\b').hasMatch(name)) continue;
      final withoutTitle = _stripTitle(name);
      if (withoutTitle != null && knownCharacters.contains(withoutTitle)) {
        final baseCount = counts[withoutTitle] ?? 0;
        if (baseCount > nameCount) {
          toAlias[name] = withoutTitle;
          toRemove.add(name);
        }
      }
    }

    // Apply aliases — keep aliased names in knownCharacters so _detectCharacterCue
    // can still match them during parsing. _normalizeCharacter in flushDialogue
    // handles the name normalization. Only remove true garbage (no-vowel names).
    for (final entry in toAlias.entries) {
      characterAliases[entry.key] = entry.value;
    }
    // Only remove garbage names, not aliased ones (they still need cue detection)
    final garbageOnly = toRemove.difference(toAlias.keys.toSet());
    knownCharacters.removeAll(garbageOnly);
  }

  /// For title-case scripts (e.g. First Folio), resolve abbreviated character
  /// names like HAM→HAMLET, HOR→HORATIO using:
  /// 1. Prefix merging among known character names (POL→POLON, BAR→BARN)
  /// 2. Full names extracted from Enter/Exit stage directions
  void _resolveTitleCaseAbbreviations(String rawText) {
    // 1. Prefix merging: merge shorter names into longer ones
    final byLength = knownCharacters.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (var i = 0; i < byLength.length; i++) {
      final longer = byLength[i];
      if (characterAliases.containsKey(longer)) continue;
      for (var j = i + 1; j < byLength.length; j++) {
        final shorter = byLength[j];
        if (characterAliases.containsKey(shorter)) continue;
        // An abbreviation stops inside a word. "LADY" next to "LADY BRACKNELL"
        // and "MR" next to "MRS" are no abbreviations.
        if (longer.startsWith(shorter) &&
            shorter.length >= 2 &&
            longer[shorter.length] != ' ' &&
            !_titlePrefixes.contains(shorter)) {
          characterAliases[shorter] = longer;
        }
      }
    }

    // 2. Extract full names from Enter/Exit/Exeunt stage directions
    final enterPattern = RegExp(
      r'(?:Enter|Exit|Exeunt|Re-enter)\s+(.+?)(?:\.\s*$|\n)',
      multiLine: true,
    );
    final fullNames = <String>{};
    for (final match in enterPattern.allMatches(rawText)) {
      final text = match.group(1)!;
      for (final word in RegExp(r'\b([A-Z][a-z]{2,})\b').allMatches(text)) {
        fullNames.add(word.group(1)!.toUpperCase());
      }
    }

    // Map abbreviated character names → full names from stage directions
    for (final abbrev in knownCharacters.toList()) {
      if (characterAliases.containsKey(abbrev)) {
        // Already aliased by prefix merging — check if the alias target
        // itself can be resolved further
        final current = characterAliases[abbrev]!;
        for (final full in fullNames) {
          if (full.startsWith(current) && full.length > current.length) {
            characterAliases[current] = full;
            knownCharacters.add(full);
            break;
          }
        }
      } else {
        for (final full in fullNames) {
          if (full.startsWith(abbrev) && full.length > abbrev.length) {
            characterAliases[abbrev] = full;
            knownCharacters.add(full);
            break;
          }
        }
      }
    }
  }

  /// Detect multi-character names in [knownCharacters] and populate
  /// [multiCharacterMap] with the split. Also adds the individual names
  /// to [knownCharacters] so they get proper voice/color assignments.
  void _detectMultiCharacterNames(String rawText) {
    for (final name in knownCharacters.toList()) {
      final parts = _tryMultiCharacterSplit(name);
      if (parts != null && parts.length >= 2) {
        multiCharacterMap[name] = parts;
        // Ensure individual characters are in the known set
        for (final part in parts) {
          knownCharacters.add(part);
        }
        continue;
      }

      // OCR sometimes eats a dual cue's separator outright
      // ("ANNE/LADY CATHERINE." → "ANNEADYCATHERINE.", field case from a
      // scanned import). Recover the split against the known cast — but
      // only for RARE cues: a frequent cue spelled this way is a real
      // name, not a corruption.
      final glued = _tryGluedMultiCharacterSplit(name);
      if (glued != null) {
        final escaped = RegExp.escape(name);
        final count = RegExp(
          '^$escaped\\.\\s',
          multiLine: true,
        ).allMatches(rawText).length;
        if (count <= 2) {
          multiCharacterMap[name] = glued;
          for (final part in glued) {
            knownCharacters.add(part);
          }
        }
      }
    }
  }

  /// "ANNEADYCATHERINE" → [ANNE, LADY CATHERINE]: fires only when the glued
  /// cue ENDS with a known long character name (≤1 edit after stripping
  /// spaces/punctuation — the eaten separator often takes the next letter
  /// with it) and the leftover prefix is a short plausible name.
  List<String>? _tryGluedMultiCharacterSplit(String name) {
    // Cue-corruption recovery only applies to all-caps cue names that are a
    // single glued token: a separator eaten by OCR leaves NO space behind.
    // Multi-word names ("A YOUNG MARQUIS", "ALL THE CADETS") are legitimate
    // compositional cues — splitting those manufactured phantom characters
    // across the Cyrano corpus.
    if (name != name.toUpperCase()) return null;
    // "HORSE-COURSER" and "O'CONNELL" are written like this on purpose.
    if (name.contains(RegExp(r"[ '’‘\-]"))) return null;
    final s = name.replaceAll(RegExp(r'[^A-Z]'), '');
    if (s.length < 10) return null;

    for (final known in knownCharacters) {
      if (known == name) continue;
      final k = known.replaceAll(RegExp(r'[^A-Z]'), '');
      // Suffix candidate must be long (multi-word names like LADY
      // CATHERINE) and leave at least 3 chars of prefix.
      if (k.length < 8 || k.length + 3 > s.length) continue;
      // The suffix may have lost its leading letter to the eaten separator,
      // so try both split points and keep the best: lowest edit distance,
      // then a prefix that's already in the cast, then the longer prefix
      // ("ANNE|[L]ADY CATHERINE" beats "ANN|[E]ADYCATHERINE" on a tie).
      String? bestPrefix;
      var bestDist = 2;
      var bestPrefixKnown = false;
      for (final win in [k.length, k.length - 1]) {
        if (win + 3 > s.length) continue;
        final suffix = s.substring(s.length - win);
        final dist = _editDistance(suffix, k);
        if (dist > 1) continue;
        final prefix = s.substring(0, s.length - win);
        if (prefix.length < 3 || _titlePrefixes.contains(prefix)) continue;
        final prefixIsKnown = knownCharacters.any(
          (c) => c.replaceAll(RegExp(r'[^A-Z]'), '') == prefix,
        );
        final better =
            dist < bestDist ||
            (dist == bestDist &&
                ((prefixIsKnown && !bestPrefixKnown) ||
                    (prefixIsKnown == bestPrefixKnown &&
                        prefix.length > (bestPrefix?.length ?? 0))));
        if (better) {
          bestPrefix = prefix;
          bestDist = dist;
          bestPrefixKnown = prefixIsKnown;
        }
      }
      if (bestPrefix != null) {
        // Prefer the cast's spelling if the prefix is already a known name.
        final prefixKnown = knownCharacters.firstWhere(
          (c) => c.replaceAll(RegExp(r'[^A-Z]'), '') == bestPrefix,
          orElse: () => bestPrefix!,
        );
        return [prefixKnown, known];
      }
    }
    return null;
  }

  /// Try to split a character name into multiple individual characters.
  /// Returns null if this is a single-character name.
  ///
  /// Recognized separators: " AND ", " & ", "/", ", " (between valid names).
  static List<String>? _tryMultiCharacterSplit(String name) {
    // Try each separator in priority order
    for (final separator in [' AND ', ' & ', '/', ', ']) {
      if (!name.contains(separator)) continue;
      final parts = name
          .split(separator)
          .map((p) => p.trim())
          .where((p) => p.isNotEmpty)
          .toList();
      if (parts.length >= 2 &&
          parts.every(
            (p) =>
                _looksLikeCharacterName(p) &&
                // "MRS, BENNET" (OCR comma-for-period) is ONE person, not the
                // pair [MRS, BENNET] — splitting it injected bare title words
                // as characters.
                !_titlePrefixes.contains(p.replaceAll('.', '').trim()),
          )) {
        return parts;
      }
    }
    return null;
  }

  /// Check if a string looks like a character name (ALL CAPS, 2+ chars).
  static bool _looksLikeCharacterName(String s) {
    if (s.length < 2) return false;
    return _nameRe('^$_nameStart[$_nameChars]+\$').hasMatch(s);
  }

  /// True when [a] and [b] are the same surname under two DIFFERENT titles
  /// ("MR. BENNET" vs "MRS. BENNET") — distinct people despite a tiny edit
  /// distance, so fuzzy merging must never combine them.
  static bool _isConflictingTitleVariant(String a, String b) {
    final baseA = _stripTitle(a);
    final baseB = _stripTitle(b);
    if (baseA == null || baseB == null) return false;
    return baseA == baseB && a != b;
  }

  /// True for "SOLDIER 1" and "SOLDIER 2" or plain "SOLDIER", "1ST WITCH" and
  /// "2ND WITCH".
  static bool _differOnlyInNumber(String a, String b) {
    final number = RegExp(r'\s*#?\b\d+(?:ST|ND|RD|TH)?\b\s*');
    return a != b && a.replaceAll(number, '') == b.replaceAll(number, '');
  }

  /// Whether [name] also stands in the cast list, a direction or a speech, as
  /// "MARIO" or "Mario". A misread cue is wrong in one place only.
  static bool _occursOutsideCues(String name, String rawText) {
    final titleCase = name.replaceAllMapped(
      _nameRe(r'(\p{L})(\p{L}*)'),
      (m) => '${m.group(1)}${m.group(2)!.toLowerCase()}',
    );
    final letter = _nameRe(r'\p{L}');
    return _nameRe(
      '(?<![\\p{L}\\p{M}])(?:${RegExp.escape(name)}|${RegExp.escape(titleCase)})'
      '(?![\\p{L}\\p{M}])',
    ).allMatches(rawText).any((m) {
      final lineStart = rawText.lastIndexOf('\n', m.start) + 1;
      return letter.hasMatch(rawText.substring(lineStart, m.start)) ||
          !RegExp(r'^\s*(?:[.:(\[]|\n|$)').hasMatch(rawText.substring(m.end));
    });
  }

  /// Words that name a role and can differ from another in a letter or two.
  static const _roleWords = {
    ..._maleRoles,
    ..._femaleRoles,
    'FIRST', 'SECOND', 'THIRD', 'FOURTH', 'FIFTH', 'SIXTH', 'SEVENTH', //
    'WATCH', 'WITCH', 'LORD', 'LADIES', 'LORDS', 'MEN', 'WOMEN', 'BOYS',
    'GUARD', 'GUEST', 'GHOST', 'HOST', 'HOSTESS', 'MAN\'S', 'WOMAN\'S',
  };

  /// True for "SECOND MAN" and "SECOND WOMAN": every word in which they differ
  /// is a role of its own, so neither is a misreading of the other.
  static bool _differInRoleWords(String a, String b) {
    final wordsA = a.split(' ');
    final wordsB = b.split(' ');
    if (wordsA.length != wordsB.length) return false;
    for (var i = 0; i < wordsA.length; i++) {
      if (wordsA[i] == wordsB[i]) continue;
      if (!_roleWords.contains(wordsA[i]) || !_roleWords.contains(wordsB[i])) {
        return false;
      }
    }
    return true;
  }

  /// Strip title prefix from a name, returning null if no title found.
  static String? _stripTitle(String name) {
    final prefixes = [
      'MR. ',
      'MRS. ',
      'MS. ',
      'MISS ',
      'SIR ',
      'LORD ',
      'LADY ',
      'DR. ',
      'REV. ',
      'COLONEL ',
      'CAPTAIN ',
      'MR ',
      'MRS ',
      'MS ',
    ];
    final upper = name.toUpperCase();
    for (final prefix in prefixes) {
      if (upper.startsWith(prefix) && name.length > prefix.length) {
        return name.substring(prefix.length).trim();
      }
    }
    return null;
  }

  /// Levenshtein edit distance between two strings.
  static int _editDistance(String a, String b) {
    if (a == b) return 0;
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;

    final la = a.length, lb = b.length;
    // Use single-row optimization
    var prev = List.generate(lb + 1, (i) => i);
    var curr = List.filled(lb + 1, 0);

    for (var i = 1; i <= la; i++) {
      curr[0] = i;
      for (var j = 1; j <= lb; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        curr[j] = [
          prev[j] + 1, // deletion
          curr[j - 1] + 1, // insertion
          prev[j - 1] + cost, // substitution
        ].reduce((a, b) => a < b ? a : b);
      }
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[lb];
  }

  /// Normalize a character name using aliases (follows chains).
  String _normalizeCharacter(String name) {
    var result = name;
    for (var i = 0; i < 5; i++) {
      final alias = characterAliases[result];
      if (alias == null || alias == result) break;
      result = alias;
    }
    return result;
  }

  /// Check if a line is noise. Numbered short text is furniture only when
  /// [allowNumberedFurniture] says there is no active speaker.
  bool _isNoise(String line, {required bool allowNumberedFurniture}) {
    final stripped = line.trim();
    if (stripped.isEmpty) return true;
    if (_titleHeaders.isNotEmpty) {
      final norm = _normalizeForHeader(stripped);
      if (_titleHeaders.contains(norm)) return true;
      // "Pride and Prejudice 47" / "47 Pride and Prejudice"
      final noPage = norm.replaceAll(RegExp(r'^\d+ +| +\d+$'), '').trim();
      if (_titleHeaders.contains(noPage)) return true;
    }
    if (allowNumberedFurniture) {
      for (final pattern in _numberedFurniturePatterns) {
        if (pattern.hasMatch(stripped)) return true;
      }
    }
    for (final pattern in _noisePatterns) {
      if (pattern.hasMatch(stripped)) return true;
    }
    return false;
  }

  // _cleanLine runs once per raw line AND once per flushed block — compiling
  // its four patterns inline was tens of thousands of RegExp constructions
  // per full-length import (same class of fix as _cuePatterns below).
  static final _ocrJunkCharsRe = RegExp(r'[|~°]');
  static final _trailingSlashRe = RegExp(r'\s+[/\\]\s*$');
  static final _multiSpaceRe = RegExp(r'  +');
  static final _trailingBracketNoiseRe = RegExp(r'\s*\[[A-Z0-9][^\]]*$');
  // Per-line loop patterns from _parseLines, hoisted for the same reason.
  static final _folgerRunningHeaderRe = RegExp(
    r'ACT \d+\. SC\.',
    caseSensitive: false,
  );
  // Not "act in haste" or "scene via", a line of a speech. An act or scene that
  // was added later can have a letter: "ACT IB", "SCENE 3A".
  static final _actHeaderRe = RegExp(
    r'^(?:ACT\s+(?:THE\s+)?(?:(?:(?!VIA\b)[IV]+[A-C]?|FIRST|SECOND|THIRD|FOURTH'
    r'|FIFTH)(?=SCENE|(?![a-z]))|\d+(?:[A-C](?![a-z]))?)\.?'
    // "ACT ONE", not "act one of them must learn".
    r'|ACT\s+(?:ONE|TWO|THREE|FOUR|FIVE)(?=\s*(?:$|[.:,;(\[–—-]|SCENE))\.?'
    // "ACT III" and "ACT II", as text recognition reads them.
    r'|ACT\s+(?:in|hi|ni|n|h)(?=\]?$)|Actus\s+\w+)',
    caseSensitive: false,
  );
  static final _sceneHeaderRe = RegExp(
    r'^(?:SCENE\s+(?:\d[\d.IVX]*(?:[A-C](?![a-z]))?'
    r'|(?!VIA\b)[\d.IVX]+[A-C]?(?![a-z])'
    r'|(?:ONE|TWO|THREE|FOUR|FIVE|SIX|SEVEN|EIGHT|NINE|TEN)'
    r'(?=\s*(?:$|[.:,;(\[–—-])))|Sc[oe]na\s+\w+)',
    caseSensitive: false,
  );

  /// A scene without a number: "SCENE--An Alehouse Room", "SCENE changes".
  static final _newPlaceRe = RegExp(
    r'^SCENE(?:\.?\s*$|\s*[–—-]|[:.]\s|\s+(?:changes|CHANGES)\b|\s+_?(?:THE|the)\s)',
  );
  static final _actEndRe = RegExp(
    r'^(?:(?:THE )?CURTAIN(?: FALLS| DROPS)?|(?:The )?Curtain(?: falls| drops)?'
    r'|ACT[- ]DROP|(?:END|End) (?:OF|of) (?:(?:THE|the) )?'
    r'(?:(?:ACT|Act)\b.{0,12}|\w+ (?:ACT|Act)))\.?$',
  );

  /// Clean OCR artifacts from text.
  String _cleanLine(String text) {
    text = text.replaceAll(_ocrJunkCharsRe, '');
    text = text.replaceAll(_trailingSlashRe, '');
    text = text.replaceAll(_multiSpaceRe, ' ');
    // Strip trailing OCR noise: bracketed fragments like "[I.4 -HIL A leter for..."
    text = text.replaceAll(_trailingBracketNoiseRe, '');
    return text.trim();
  }

  /// Detect character cue at start of line.
  /// Compiled cue patterns per character, rebuilt only when the character
  /// set or format changes. _detectCharacterCue runs for EVERY text line —
  /// recompiling ~5 regexes per character per line was ~10^5 compilations
  /// on a full-length import.
  List<
    ({
      String char,
      RegExp dot,
      RegExp colonEmpty,
      RegExp colonInline,
      RegExp direction,
      RegExp? ownLine,
      RegExp? flexible,
    })
  >?
  _cuePatterns;
  int _cuePatternsCharCount = -1;
  ScriptFormat? _cuePatternsFormat;

  List<
    ({
      String char,
      RegExp dot,
      RegExp colonEmpty,
      RegExp colonInline,
      RegExp direction,
      RegExp? ownLine,
      RegExp? flexible,
    })
  >
  _buildCuePatterns() {
    final sorted = knownCharacters.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final caseSensitive = _format != ScriptFormat.titleCase;
    return [
      for (final char in sorted)
        (() {
          final escaped = RegExp.escape(char);
          final tokens = char
              .split(RegExp(r'[.\s]+'))
              .where((t) => t.isNotEmpty)
              .toList();
          return (
            char: char,
            dot: RegExp('^$escaped\\.\\s+(.*)', caseSensitive: caseSensitive),
            colonEmpty: RegExp(
              '^$escaped(?:\\s*(\\([^)]*\\)))?\\s*:\$',
              caseSensitive: caseSensitive,
            ),
            colonInline: RegExp(
              '^$escaped(?:\\s*\\([^)]*\\))?\\s*:\\s+(.*)',
              caseSensitive: caseSensitive,
            ),
            direction: RegExp(
              '^$escaped\\.?\\s*($_cueDirection)'
              '${caseSensitive ? _afterKnownCueDirection : _afterTitleCaseDirection}'
              '(.*)',
              caseSensitive: caseSensitive,
            ),
            ownLine: _format == ScriptFormat.nameOnOwnLine
                ? RegExp('^$escaped\\.?(?:\\s*(\\([^)]*\\))\\.?)?\$')
                : null,
            flexible: tokens.length < 2
                ? null
                : RegExp(
                    '^${tokens.map(RegExp.escape).join(r'[.,:]?\s*')}\\s*[.:]\\s+(.*)',
                    caseSensitive: caseSensitive,
                  ),
          );
        })(),
    ];
  }

  /// [direction] is what stands behind a name on its own line,
  /// "(to Cleante)", with the speech still to come.
  ({String character, String dialogue, String direction})? _detectCharacterCue(
    String line,
  ) {
    if (_cuePatterns == null ||
        _cuePatternsCharCount != knownCharacters.length ||
        _cuePatternsFormat != _format) {
      _cuePatterns = _buildCuePatterns();
      _cuePatternsCharCount = knownCharacters.length;
      _cuePatternsFormat = _format;
    }
    final patterns = _cuePatterns!;

    for (final p in patterns) {
      // Standard match: "NAME. dialogue..."
      final match = p.dot.firstMatch(line);
      if (match != null) {
        return (character: p.char, dialogue: match.group(1)!, direction: '');
      }

      // "NAME (direction). dialogue": the direction leads the speech, as in
      // "NAME. (direction) dialogue".
      final direction = p.direction.firstMatch(line);
      if (direction != null) {
        final speech = direction.group(2)!;
        return (
          character: p.char,
          dialogue: speech.isEmpty ? '' : '${direction.group(1)} $speech',
          direction: speech.isEmpty ? direction.group(1)! : '',
        );
      }

      // "NAME:" or "NAME (aside):" — colon format (Cyrano etc.)
      final colonEmpty = p.colonEmpty.firstMatch(line);
      if (colonEmpty != null) {
        return (
          character: p.char,
          dialogue: '',
          direction: colonEmpty.group(1) ?? '',
        );
      }
      // "NAME: dialogue..." — colon with inline dialogue
      final colonInline = p.colonInline.firstMatch(line);
      if (colonInline != null) {
        return (
          character: p.char,
          dialogue: colonInline.group(1)!,
          direction: '',
        );
      }

      // Name-on-own-line: "NAME." or "NAME", at most with a direction after
      final ownLine = p.ownLine?.firstMatch(line);
      if (ownLine != null) {
        return (
          character: p.char,
          dialogue: '',
          direction: ownLine.group(1) ?? '',
        );
      }
    }

    // OCR-tolerant second pass: punctuation INSIDE a known multi-word name is
    // routinely misread ("MRS, BENNET. …", "MRS.BENNET. …") which used to
    // shunt the whole line into the previous speaker's dialogue. Allow
    // [.,:] variants and missing spaces between the name's tokens, but keep
    // the trailing cue separator strict ('.' or ':' + space) so dialogue that
    // merely STARTS with a name ("MARY, come here…") is never consumed.
    for (final p in patterns) {
      final flexible = p.flexible;
      if (flexible == null) continue; // single tokens: exact pass covers them
      final match = flexible.firstMatch(line);
      if (match != null) {
        return (character: p.char, dialogue: match.group(1)!, direction: '');
      }
    }
    return null;
  }

  /// Extract inline stage directions from dialogue.
  ///
  /// Handles three common patterns in play scripts:
  /// 1. Leading: "(Glancing at JANE;) And the prettiest of all."
  /// 2. Trailing: "...now. (The ball begins. ELIZABETH sits to one side.)"
  /// 3. Colon-style: "(To audience:) Mrs. Bennet, to be sure."
  ({String direction, String text}) _extractInlineDirection(String text) {
    var direction = '';
    var dialogue = text;

    // 1. Leading parenthetical: "(Direction) Dialogue..."
    final leadMatch = RegExp(r'^\(([^)]+)\)\s*(.+)').firstMatch(dialogue);
    if (leadMatch != null) {
      direction = leadMatch.group(1)!.replaceAll(RegExp(r':$'), '').trim();
      // The period belongs to the name: "RAINA." / "(carelessly). Good-night."
      dialogue = leadMatch.group(2)!.replaceFirst(RegExp(r'^[.:]\s+'), '');
    }

    // 2. Trailing parenthetical: "...dialogue. (Direction)"
    // Match only after sentence-ending punctuation to avoid stripping
    // dialogue that happens to end with a parenthetical aside.
    final trailMatch = RegExp(
      r'^(.*[.!?])\s+\(([^)]+)\)\s*$',
    ).firstMatch(dialogue);
    if (trailMatch != null) {
      dialogue = trailMatch.group(1)!;
      final trailDir = trailMatch.group(2)!;
      direction = direction.isEmpty ? trailDir : '$direction; $trailDir';
    }

    // 3. Legacy colon-style: "(To audience:) dialogue" — already caught
    // by the leading pattern above, but handle the colon variant specifically
    // in case the leading match didn't fire (e.g., no space after paren).
    if (direction.isEmpty) {
      final colonMatch = RegExp(r'^\(([^)]+?):\)\s*(.*)').firstMatch(dialogue);
      if (colonMatch != null) {
        direction = colonMatch.group(1)!;
        dialogue = colonMatch.group(2)!;
      }
    }

    // Don't return empty dialogue — if extraction consumed everything,
    // keep the original text as dialogue.
    if (dialogue.trim().isEmpty) {
      return (direction: '', text: text);
    }

    return (direction: direction.trim(), text: dialogue.trim());
  }

  /// Check if a line is an Enter/Exit/Exeunt or other common stage direction.
  /// Covers Shakespeare conventions: entrances, exits, sound/music cues.
  /// Requires keyword followed by whitespace/punctuation/EOL — avoids matching
  /// words like "Alarum'd" (conjugated form in dialogue).
  static bool _isEnterExitLine(String line) {
    return RegExp(
      r"^(?:Enter|Exit|Exeunt|Re-enter|Manet|Manent|Thunder|Alarum|Flourish|Sennet|Retreat|Hautboys|Trumpets|Cornets)(?:\s|[.,;:!]|$)",
      caseSensitive: false,
    ).hasMatch(line);
  }

  static final _letterRe = RegExp(r'\p{L}', unicode: true);

  /// The last word of a sentence can stand alone on its line. Anything else of
  /// one or two letters is what text recognition makes of a speck.
  static final _shortWordRe = RegExp(
    r'^(?:[ioa]|am|an|as|at|be|by|do|go|he|if|in|is|it|me|my|no|of|oh|on|or|so'
    r'|to|up|us|we|[^\P{L}\x00-\x7f]{1,2})$',
    caseSensitive: false,
    unicode: true,
  );
  static final _letterOrDigitRe = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// Whether [line], which starts with a bracket, is directions and nothing
  /// else: "(She sits.)", "[Aside.] [Exit.]". Something is spoken in
  /// "[Sternly.] Yes, as usual. [He clears the table.]".
  static bool _isOnlyDirections(String line) {
    final open = line[0];
    final close = open == '[' ? ']' : ')';
    if (!line.endsWith(close)) return false;
    var depth = 0;
    final outside = StringBuffer();
    for (final char in line.split('')) {
      if (char == open) {
        depth++;
      } else if (char == close) {
        if (depth > 0) depth--;
      } else if (depth == 0) {
        outside.write(char);
      }
    }
    return !_letterOrDigitRe.hasMatch(outside.toString());
  }

  /// Check if a stage direction text indicates a scene transition.
  bool _isSceneTransition(String text) {
    for (final pattern in _sceneTransitionPatterns) {
      if (pattern.hasMatch(text)) return true;
    }
    return false;
  }

  /// A direction that ANNOUNCES a transition rather than completing it:
  /// "(Shift begins into First Ball.)". The script keeps playing the
  /// outgoing scene across it — the new scene starts at the ARRIVAL
  /// direction, "(The ball begins. ELIZABETH sits to one side…)".
  static final _shiftAnnouncementRe = RegExp(
    r'\b(?:shift|transition|change|crossfade)\s+(?:begins|starts|beginning)\b'
    r'|\bbegins?\s+to\s+(?:shift|change)\b',
    caseSensitive: false,
  );

  /// Move a scene boundary from an announced shift to the arrival direction
  /// that completes it.
  ///
  /// Field report: rehearsing "ACT I, Scene 2" (the Ball) opened with MR.
  /// BENNET's Longbourn line — the scan really does print
  ///   (Shift begins into First Ball.)
  ///   MR. BENNET. Yes, I fear that as I have actually paid the visit…
  ///   (The ball begins. ELIZABETH sits to one side…)
  /// so a line delivered DURING the shift was being swept into the new
  /// scene. Only fires when an arrival direction follows within a few
  /// lines; a lone announcement still starts its scene where it always did.
  void _deferAnnouncedSceneShifts(List<ScriptLine> lines) {
    const lookahead = 4;
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      if (line.lineType != LineType.stageDirection) continue;
      if (line.scene == lines[i - 1].scene) continue; // not a boundary
      if (!_shiftAnnouncementRe.hasMatch(line.text)) continue;

      // Only defer to a direction that names the SAME destination — the
      // arrival that completes this shift ("into First Ball" → "The ball
      // begins"). That keeps the change to moving a boundary a line or two
      // later; it can never create or drop a scene.
      final destination = _extractLocation(line.text);
      if (destination.isEmpty) continue;
      var arrival = -1;
      for (var j = i + 1; j < lines.length && j <= i + lookahead; j++) {
        if (lines[j].lineType != LineType.stageDirection) continue;
        if (_extractLocation(lines[j].text) == destination) {
          arrival = j;
          break;
        }
      }
      if (arrival < 0) continue; // no arrival — keep the existing boundary

      final outgoing = lines[i - 1].scene;
      for (var k = i; k < arrival; k++) {
        lines[k] = lines[k].copyWith(scene: outgoing);
      }
    }
  }

  /// Extract a location label from transition text.
  String _extractLocation(String text) {
    for (final loc in _locationPatterns) {
      if (RegExp(loc.pattern, caseSensitive: false).hasMatch(text)) {
        return loc.location;
      }
    }
    return '';
  }

  /// Leave out an act or scene heading that names the act and scene we are in
  /// already. Many editions print it at the top of every page, and a speech
  /// that runs over the page would end there.
  static List<String> _dropRepeatedHeaders(List<String> lines) {
    ({String number, String title})? act;
    ({String number, String title})? scene;
    final result = <String>[];
    for (final raw in lines) {
      final line = raw.trim().replaceFirst(
        RegExp(r'^\d{1,3}\s+(?=(?:ACT|SCENE)\s)', caseSensitive: false),
        '',
      );
      if (_folgerRunningHeaderRe.hasMatch(line)) {
        result.add(raw);
        continue;
      }
      final (:newAct, :newScene) = _headerParts(line);
      if (newAct == null && newScene == null) {
        result.add(raw);
        continue;
      }
      bool same(
        ({String number, String title})? now,
        ({String number, String title}) next,
      ) =>
          now != null &&
          now.number == next.number &&
          (next.title.isEmpty || next.title == now.title);
      final sameAct = newAct == null || same(act, newAct);
      if (sameAct && (newScene == null || same(scene, newScene))) continue;
      if (newAct != null && !sameAct) {
        act = newAct;
        scene = null;
      }
      if (newScene != null) scene = newScene;
      result.add(raw);
    }
    return result;
  }

  /// The act and scene that a heading names, with the numbers in one form
  /// and without the number of the page.
  static ({
    ({String number, String title})? newAct,
    ({String number, String title})? newScene,
  })
  _headerParts(String line) {
    ({String number, String title}) parts(String heading, String title) => (
      number: _headingNumber(heading.trim().split(RegExp(r'\s+')).last),
      title: title
          .toLowerCase()
          .replaceFirst(RegExp(r'\s\d{1,3}\s*$'), '')
          .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
          .trim(),
    );

    final act = _actHeaderRe.firstMatch(line);
    final rest = act == null
        ? line
        : line
              .substring(act.end)
              .replaceFirst(
                RegExp(r'^[\s,.:;\-–—]+(?=Sc[eo])', caseSensitive: false),
                '',
              );
    final scene = _sceneHeaderRe.firstMatch(rest);
    return (
      newAct: act == null
          ? null
          : parts(act.group(0)!, scene == null ? rest : ''),
      newScene: scene == null
          ? null
          : parts(scene.group(0)!, rest.substring(scene.end)),
    );
  }

  /// "II.", "2" and "SECOND" are the same number.
  static String _headingNumber(String text) {
    final read = text.toLowerCase().replaceFirst(RegExp(r'[.:]+$'), '');
    final key = switch (read) {
      'in' || 'hi' || 'ni' => 'iii',
      'n' || 'h' => 'ii',
      _ => read,
    };
    const words = ['first', 'second', 'third', 'fourth', 'fifth'];
    if (words.contains(key)) return '${words.indexOf(key) + 1}';
    const numbers = [
      'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', //
      'ten',
    ];
    if (numbers.contains(key)) return '${numbers.indexOf(key) + 1}';
    if (!RegExp(r'^[ivx]+$').hasMatch(key)) return key;
    const values = {'i': 1, 'v': 5, 'x': 10};
    var total = 0;
    for (var i = 0; i < key.length; i++) {
      final value = values[key[i]]!;
      final next = i + 1 < key.length ? values[key[i + 1]]! : 0;
      total += value < next ? -value : value;
    }
    return '$total';
  }

  static final _bareNameRe = _nameRe('^($_nameStart[$_nameChars]+)\\.\$');
  static final _sentenceEndRe = RegExp(r'''(?:^|[.!?:)\]"”’…—-]|\s\d{1,4})$''');

  /// Put a name that stands alone on its line in front of its speech, in a
  /// script that has them on the same line elsewhere. Scans break after the
  /// name now and then, and verse can start below it:
  /// "LIZA." / "Never mind.".
  ///
  /// A sentence can end with a name on a line of its own, so the text above
  /// has to be finished. A name between other names belongs to a list.
  List<String> _joinNamesAlone(List<String> lines) {
    if (_format == ScriptFormat.nameOnOwnLine) return lines;
    bool isName(String line) =>
        line.endsWith('.') &&
        line.length < 60 &&
        _detectCharacterCue('$line x')?.dialogue == 'x';

    final result = <String>[];
    var above = '';
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) {
        result.add(line);
        continue;
      }
      if (isName(line) &&
          !_bareNameRe.hasMatch(above) &&
          (i == 0 ||
              lines[i - 1].trim().isEmpty ||
              _sentenceEndRe.hasMatch(above) ||
              _isNoise(above, allowNumberedFurniture: true))) {
        var next = i + 1;
        while (next < lines.length &&
            _isNoise(lines[next], allowNumberedFurniture: false)) {
          next++;
        }
        final speech = next < lines.length ? lines[next].trim() : '';
        if (speech.isNotEmpty &&
            !_bareNameRe.hasMatch(speech) &&
            !isName(speech) &&
            _detectCharacterCue(speech) == null &&
            !_actHeaderRe.hasMatch(speech) &&
            !_sceneHeaderRe.hasMatch(speech) &&
            !_isEnterExitLine(speech)) {
          result.add('$line $speech');
          above = speech;
          i = next;
          continue;
        }
      }
      result.add(line);
      above = line;
    }
    return result;
  }

  /// Put a direction that wraps back on one line, wherever it opens:
  /// "Sir! [BORTSOV retires to a corner of the" / "room] Is that you?", or
  /// "Mrs. Alving (gets up with a" / "cry). Oh". The rules below look at one
  /// line at a time and would read the second half as speech.
  ///
  /// A bracket that is not closed soon, or not before the next cue, heading
  /// or bracket, is noise of a scan and stays as it is.
  List<String> _joinWrappedDirections(List<String> lines) {
    const maxLength = 400;
    final result = <String>[];
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      // "Enter FAUSTUS, a HORSE-COURSER," / "and MEPHISTOPHILIS."
      while (_isEnterExitLine(line) &&
          !_addressRe.hasMatch(line) &&
          line.length < maxLength * 2 &&
          i + 1 < lines.length) {
        final next = lines[i + 1].trim();
        if (!_goesOn(line, next) ||
            _isNoise(next, allowNumberedFurniture: false) ||
            _addressRe.hasMatch(next) ||
            RegExp(r'[?!]').hasMatch(next) ||
            _isEnterExitLine(next) ||
            RegExp(r'^[(\[]').hasMatch(next) ||
            _actHeaderRe.hasMatch(next) ||
            _sceneHeaderRe.hasMatch(next) ||
            _detectCharacterCue(next) != null) {
          break;
        }
        line += ' $next';
        i++;
      }
      // "SCENE--An Alehouse Room. Several shabby fellows" / "with punch."
      while (_newPlaceRe.hasMatch(line) &&
          line.length > 'SCENE changes.'.length &&
          line.length < maxLength * 2 &&
          i + 1 < lines.length) {
        final next = lines[i + 1].trim();
        if (_isNoise(next, allowNumberedFurniture: false) ||
            _isEnterExitLine(next) ||
            RegExp(r'^[(\[]').hasMatch(next) ||
            _actHeaderRe.hasMatch(next) ||
            _sceneHeaderRe.hasMatch(next) ||
            _detectCharacterCue(next) != null) {
          break;
        }
        line += ' $next';
        i++;
      }
      while (true) {
        final close = _unclosedDirection(line);
        if (close == null) break;
        var rest = '';
        var end = -1;
        for (var j = i + 1; j < lines.length && rest.length < maxLength; j++) {
          final next = lines[j].trim();
          // Blank lines and page furniture inside it are dropped.
          if (_isNoise(next, allowNumberedFurniture: false)) continue;
          if (_actHeaderRe.hasMatch(next) ||
              _sceneHeaderRe.hasMatch(next) ||
              _detectCharacterCue(next) != null) {
            break;
          }
          final closeAt = next.indexOf(close);
          final openAt = next.indexOf(close == ']' ? '[' : '(');
          if (openAt >= 0 && (closeAt < 0 || openAt < closeAt)) break;
          rest += ' $next';
          if (closeAt >= 0) {
            end = j;
            break;
          }
        }
        if (end < 0) break;
        line += rest;
        i = end;
      }
      result.add(line);
    }
    return result;
  }

  /// An entrance that stops at a comma or a small word goes on below.
  static final _unfinishedEntranceRe = RegExp(
    r'(?:[,;]|\b(?:and|with|a|an|the|of|in|at|to|from|by|his|her|their))$',
  );
  static final _fullLineRe = RegExp(r'^.{44,}[^.!?:\])_]$');

  /// Whether the entrance on [line] goes on in [next]. One that fills its line
  /// and has no period does when a sentence or a list of names goes on there,
  /// not when a new line of verse starts.
  static bool _goesOn(String line, String next) {
    if (_unfinishedEntranceRe.hasMatch(line)) return true;
    if (!_fullLineRe.hasMatch(line) || next.isEmpty) return false;
    if (!_upperCaseStartRe.hasMatch(next)) return true;
    if (_verseStartRe.hasMatch(next)) return false;
    final words = next.split(' ');
    final capitals = words.where((w) => _upperCaseStartRe.hasMatch(w)).length;
    return words.first == words.first.toUpperCase() ||
        capitals * 10 >= words.length * 3;
  }

  static final _verseStartRe = RegExp(
    r'^(?:The|An?|And|But|For|So|Then|That|This|These|Those|There|Here|What'
    r'|Who|Where|When|Why|How|Is|Are|Was|To|In|On|At|Of|If|As|With|By|From'
    r'|It|He|She|They|His|Her|O|Oh|Nay|Ay|Yes|No|Not|Good|Now|Come|Go)\b',
  );
  static final _upperCaseStartRe = RegExp(r'^\p{Lu}', unicode: true);

  /// Somebody talks to somebody, so it is no direction: "Exit with me, and".
  static final _addressRe = RegExp(
    r"\b(?:I(?=['’]| [a-z])"
    r'|(?:[Mm]e|[Mm]y|[Mm]ine|[Yy]ou|[Yy]ours?|[Ww]e|[Uu]s|[Oo]ur|[Tt]hou'
    r'|[Tt]hee|[Tt]hy|[Tt]hine)\b)',
  );

  static final _cueWithOpenParenRe = RegExp(r'^([^(\[]{2,50}?)\.?\s*\([^)]*$');

  /// What closes the direction that [line] leaves open, or null.
  String? _unclosedDirection(String line) {
    if (line.lastIndexOf('[') > line.lastIndexOf(']')) return ']';
    final name = _cueWithOpenParenRe.firstMatch(line)?.group(1);
    if (name == null) return null;
    final isCue = knownCharacters.contains(
      _format == ScriptFormat.titleCase ? name.toUpperCase() : name,
    );
    return isCue ? ')' : null;
  }

  List<ScriptLine> _parseLines(String rawText) {
    final textLines = _joinWrappedDirections(
      _joinNamesAlone(_dropRepeatedHeaders(rawText.split('\n'))),
    );
    final result = <ScriptLine>[];

    var currentAct = 'ACT I';
    var currentScene = '';
    var currentCharacter = '';
    var dialogueParts = <String>[];
    var cueDirection = '';
    var sceneLineNum = 0;
    var orderIndex = 0;
    var sceneCounter = 0;

    void flushDialogue() {
      if (currentCharacter.isNotEmpty && dialogueParts.isNotEmpty) {
        var fullText = dialogueParts.join(' ');
        fullText = _cleanLine(fullText);
        if (fullText.isEmpty) return;
        if (cueDirection.isNotEmpty) {
          fullText = '$cueDirection $fullText';
          cueDirection = '';
        }

        final extracted = _extractInlineDirection(fullText);
        final charName = _normalizeCharacter(currentCharacter);
        final multiChars = multiCharacterMap[charName] ?? const [];

        sceneLineNum++;
        orderIndex++;
        result.add(
          ScriptLine(
            id: _uuid.v4(),
            act: currentAct,
            scene: currentScene,
            lineNumber: sceneLineNum,
            orderIndex: orderIndex,
            character: charName,
            text: extracted.text.isNotEmpty ? extracted.text : fullText,
            lineType: LineType.dialogue,
            stageDirection: extracted.direction,
            multiCharacters: multiChars,
          ),
        );
      }
    }

    void addStageDirection(String text) {
      text = _cleanLine(text);
      if (text.isEmpty || text.length < 3) return;

      // Check if this direction triggers a new scene
      if (_isSceneTransition(text)) {
        flushDialogue();
        final location = _extractLocation(text);
        sceneCounter++;
        currentScene = location.isNotEmpty ? location : 'Scene $sceneCounter';
        sceneLineNum = 0;
        // Written already. The speaker stays: the next line without a name is
        // what he goes on to say in the new scene.
        dialogueParts = [''];
      }

      sceneLineNum++;
      orderIndex++;
      result.add(
        ScriptLine(
          id: _uuid.v4(),
          act: currentAct,
          scene: currentScene,
          lineNumber: sceneLineNum,
          orderIndex: orderIndex,
          character: '',
          text: text,
          lineType: LineType.stageDirection,
        ),
      );
    }

    // Accumulates a parenthesized stage direction that spans multiple raw
    // lines ("(The ball begins. ELIZABETH sits" … "to one side.)"). Without
    // this, the wrapped continuation lines were glued into the surrounding
    // DIALOGUE as if the speaker said them.
    var pendingDirection = '';

    for (final rawLine in textLines) {
      var line = rawLine.trim();

      // Finish (or keep accumulating) a multi-line parenthetical direction.
      if (pendingDirection.isNotEmpty) {
        final cleanedCont = _cleanLine(line);
        // A new character cue means the direction's ')' was lost by OCR —
        // emit what we have and process the cue normally below.
        final bailToCue =
            cleanedCont.isNotEmpty && _detectCharacterCue(cleanedCont) != null;
        if (!bailToCue) {
          final closeIdx = cleanedCont.indexOf(')');
          if (closeIdx >= 0) {
            addStageDirection(
              '$pendingDirection ${cleanedCont.substring(0, closeIdx + 1)}',
            );
            pendingDirection = '';
            // Dialogue may continue after the direction on the same line;
            // attribute it to the still-current speaker.
            final rest = cleanedCont.substring(closeIdx + 1).trim();
            dialogueParts = [if (rest.isNotEmpty) rest else ''];
            continue;
          }
          if (pendingDirection.length < 400) {
            if (cleanedCont.isNotEmpty) pendingDirection += ' $cleanedCont';
            continue;
          }
        }
        // Bail: runaway accumulation (OCR lost the ')') or a cue arrived.
        addStageDirection(pendingDirection);
        pendingDirection = '';
        dialogueParts = [''];
        // fall through to process this line normally
      }

      // ACT headers — check BEFORE noise filter since "ACT 1" looks like noise.
      // Matches: "ACT I", "ACT 1", "ACT THE FIRST.", "ACT FIRST.",
      // "Actus Primus", but NOT Folger running headers "ACT 2. SC. 1"
      final isRunningHeader = _folgerRunningHeaderRe.hasMatch(line);
      final actMatch = isRunningHeader ? null : _actHeaderRe.firstMatch(line);
      if (actMatch != null) {
        flushDialogue();
        // Stage Partners puts the act and scene on the same line. Keep
        // the act identity separate so thirteen scenes remain two acts,
        // rather than failing the PDF importer's excessive-act guard.
        final afterAct = line
            .substring(actMatch.end)
            .replaceFirst(RegExp(r'^[\s,.:;\-–—]+'), '');
        final hasScene = _sceneHeaderRe.hasMatch(afterAct);
        final nextAct = hasScene ? actMatch.group(0)!.trim() : line.trim();
        final actChanged = nextAct != currentAct;
        currentAct = nextAct;
        currentScene = hasScene ? afterAct : '';
        sceneLineNum = 0;
        sceneCounter = hasScene ? (actChanged ? 1 : sceneCounter + 1) : 0;
        currentCharacter = '';
        dialogueParts = [];
        orderIndex++;
        result.add(
          ScriptLine(
            id: _uuid.v4(),
            act: currentAct,
            scene: currentScene,
            lineNumber: 0,
            orderIndex: orderIndex,
            character: '',
            text: line.trim(),
            lineType: LineType.header,
          ),
        );
        continue;
      }

      // Explicit SCENE headers (supports "SCENE 1", "SCENE IV", "SCENE 1.2",
      // and Latin "Scena Secunda", "Scoena Prima")
      final sceneMatch = _sceneHeaderRe.firstMatch(line);
      if (sceneMatch != null) {
        flushDialogue();
        currentScene = line.trim();
        sceneLineNum = 0;
        sceneCounter++;
        currentCharacter = '';
        dialogueParts = [];
        continue;
      }

      // Scrub any glued-in running header (page-seam OCR joins) BEFORE the
      // noise check, so partially-header lines keep their real content.
      line = _stripInlineHeaders(line);

      // Noise filter (after act/scene checks which look like noise)
      if (_isNoise(
        line,
        // "SOLDIER 1" alone on its line has the shape of a page header.
        allowNumberedFurniture:
            currentCharacter.isEmpty && _detectCharacterCue(line) == null,
      )) {
        continue;
      }

      final cleaned = _cleanLine(line);
      if (cleaned.isEmpty) continue;

      // Character cue
      final cue = _detectCharacterCue(cleaned);
      if (cue != null) {
        flushDialogue();
        currentCharacter = cue.character;
        cueDirection = cue.direction;
        dialogueParts = [cue.dialogue];
        continue;
      }

      // Standalone stage direction (parenthesized)
      if (cleaned.startsWith('(') && _isOnlyDirections(cleaned)) {
        flushDialogue();
        // Acting editions (e.g. Jon Jory's) continue a speech after a
        // centered parenthetical with NO repeated cue — keep the speaker so
        // the continuation is attributed (as its own line) instead of
        // silently dropped, after a scene shift too.
        dialogueParts = [''];
        addStageDirection(cleaned);
        continue;
      }

      // Opening fragment of a multi-line parenthetical direction.
      if (cleaned.startsWith('(') && !cleaned.contains(')')) {
        flushDialogue();
        // The speech is written: a scene shift flushes again when it closes.
        dialogueParts = [''];
        pendingDirection = cleaned;
        continue;
      }

      // Bracketed stage direction: [_Exeunt._] or [Exit.]
      if (cleaned.startsWith('[') && _isOnlyDirections(cleaned)) {
        flushDialogue();
        // A speech often continues after a direction with no repeated cue
        // (Macbeth's "Is this a dagger" after [_Exit Servant._], what Faustus
        // says after [Reads.]), so the speaker stays.
        dialogueParts = [''];
        addStageDirection(cleaned);
        continue;
      }

      // The end of an act, or another place: what follows is no longer the last
      // speaker's.
      if (_actEndRe.hasMatch(cleaned) || _newPlaceRe.hasMatch(cleaned)) {
        flushDialogue();
        currentCharacter = '';
        dialogueParts = [];
        addStageDirection(cleaned);
        continue;
      }

      // Enter/Exit/Exeunt stage directions (common in Shakespeare texts)
      if (_isEnterExitLine(cleaned) &&
          (currentCharacter.isEmpty || !_addressRe.hasMatch(cleaned))) {
        flushDialogue();
        dialogueParts = [''];
        addStageDirection(cleaned);
        continue;
      }

      // Continuation of current dialogue
      if (currentCharacter.isNotEmpty && dialogueParts.isNotEmpty) {
        if (cleaned.length > 2
            ? _letterRe.hasMatch(cleaned)
            : _shortWordRe.hasMatch(cleaned)) {
          dialogueParts.add(cleaned);
        }
        continue;
      }

      // Orphan stage direction
      if (currentCharacter.isEmpty &&
          (cleaned.startsWith('(') ||
              (cleaned.startsWith('[') && cleaned.endsWith(']')))) {
        addStageDirection(cleaned);
      }
    }

    if (pendingDirection.isNotEmpty) addStageDirection(pendingDirection);
    flushDialogue();
    return result;
  }

  /// Detect scenes from parsed lines by finding transition boundaries.
  ///
  /// Strategy:
  /// 1. Scene lines already tagged during parsing (via "Shift begins" etc.)
  /// 2. Group consecutive lines with the same scene tag
  /// 3. For untagged opening sections, create a default scene
  /// 4. Name scenes by location + act
  List<ScriptScene> _detectScenes(List<ScriptLine> lines) {
    if (lines.isEmpty) return [];

    final scenes = <ScriptScene>[];
    var sceneStart = 0;
    var currentSceneTag = lines.first.scene;
    var currentAct = lines.first.act;
    var sceneCounter = 0;

    void closeScene(int endIndex) {
      // Don't create empty scenes
      final sceneLines = lines.sublist(sceneStart, endIndex + 1);
      final dialogueLines = sceneLines
          .where((l) => l.lineType == LineType.dialogue)
          .toList();
      if (dialogueLines.isEmpty) {
        sceneStart = endIndex + 1;
        return;
      }

      sceneCounter++;

      // Gather characters in this scene. For multi-character lines,
      // add each individual character rather than the combined name.
      final chars = <String>{};
      for (final l in dialogueLines) {
        if (l.multiCharacters.isNotEmpty) {
          chars.addAll(l.multiCharacters);
        } else if (l.character.isNotEmpty) {
          chars.add(l.character);
        }
      }

      // Find the transition stage direction for a description.
      // Skip an announcement of the NEXT shift ("(Shift begins into First
      // Ball.)"), which now sits at the tail of this scene — it names where
      // the play is GOING, so using it would label this scene with the next
      // scene's location.
      var description = '';
      for (final l in sceneLines) {
        if (l.lineType == LineType.stageDirection &&
            _isSceneTransition(l.text) &&
            !_shiftAnnouncementRe.hasMatch(l.text)) {
          description = l.text;
          break;
        }
      }

      // Determine location from scene tag or transition text
      var location = currentSceneTag;
      if (location.isEmpty && description.isNotEmpty) {
        location = _extractLocation(description);
      }

      final sceneName = '$currentAct, Scene $sceneCounter';

      scenes.add(
        ScriptScene(
          id: _uuid.v4(),
          act: currentAct,
          sceneName: sceneName,
          location: location,
          description: _cleanDescription(description),
          startLineIndex: sceneStart,
          endLineIndex: endIndex,
          characters: chars.toList()..sort(),
        ),
      );

      sceneStart = endIndex + 1;
    }

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];

      // ACT boundary → close current scene and reset counter
      if (line.lineType == LineType.header && line.act != currentAct) {
        if (i > sceneStart) {
          closeScene(i - 1);
        }
        currentAct = line.act;
        currentSceneTag = '';
        sceneCounter = 0;
        sceneStart = i;
        continue;
      }

      // Scene boundary: scene tag changed
      if (line.scene != currentSceneTag && line.scene.isNotEmpty) {
        if (i > sceneStart) {
          closeScene(i - 1);
        }
        currentSceneTag = line.scene;
        sceneStart = i;
      }
    }

    // Close final scene
    if (sceneStart < lines.length) {
      closeScene(lines.length - 1);
    }

    return scenes;
  }

  /// Clean a transition stage direction into a readable description.
  String _cleanDescription(String text) {
    if (text.isEmpty) return '';
    // Strip parens
    var t = text.trim();
    if (t.startsWith('(')) t = t.substring(1);
    if (t.endsWith(')')) t = t.substring(0, t.length - 1);
    // Truncate if too long
    if (t.length > 120) t = '${t.substring(0, 117)}...';
    return t.trim();
  }
}
