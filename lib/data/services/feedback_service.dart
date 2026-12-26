import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../../core/constants.dart';
import 'debug_log_service.dart';
import 'supabase_service.dart';

/// What the tester is telling us. [label] is what they see; [tag] is what the
/// report carries, so reports can be filtered without parsing prose.
enum FeedbackKind {
  problem('Something broke', 'problem'),
  idea('Idea', 'idea'),
  other('Something else', 'other');

  const FeedbackKind(this.label, this.tag);
  final String label;
  final String tag;
}

/// Why a report did not reach the server. Each one is shown to the user —
/// feedback that vanishes is worse than feedback that visibly fails, because
/// the tester believes they told us.
enum FeedbackFailure {
  /// Supabase never initialised (no network at launch, or still starting).
  cloudUnavailable,

  /// The server refused the row. For a guest this means the server does not
  /// accept account-less feedback (see the `guest_feedback` migration).
  rejected,

  /// The request timed out or the connection dropped.
  network,
}

class FeedbackSendException implements Exception {
  const FeedbackSendException(this.failure, [this.detail]);

  final FeedbackFailure failure;
  final String? detail;

  /// Plain-language reason, written for an actor rather than a developer.
  String get userMessage => switch (failure) {
    FeedbackFailure.cloudUnavailable =>
      "CastCircle couldn't reach its server, so this wasn't sent.",
    FeedbackFailure.rejected =>
      "The server didn't accept this from inside the app.",
    FeedbackFailure.network =>
      "CastCircle couldn't confirm this was sent — the connection dropped.",
  };

  @override
  String toString() => 'FeedbackSendException(${failure.name}, $detail)';
}

/// One piece of feedback, as typed.
class FeedbackDraft {
  const FeedbackDraft({
    required this.id,
    required this.kind,
    required this.message,
    this.replyTo,
    this.includeLog = true,
  });

  /// A UUID chosen by the form for this piece of feedback and reused when
  /// the same feedback is sent again. It is the row's primary key, so a
  /// retry of a send that did land ("the connection dropped" after the
  /// server had it) is recognised instead of stored twice.
  final String id;
  final FeedbackKind kind;
  final String message;

  /// Address the tester would like a reply at. Optional.
  final String? replyTo;
  final bool includeLog;
}

/// The build and device a report came from.
class FeedbackEnvironment {
  const FeedbackEnvironment({required this.appVersion, required this.platform});

  /// `0.1.1+168`.
  final String appVersion;

  /// `ios Version 26.0 (Build 24A335)`.
  final String platform;

  static FeedbackEnvironment current(String appVersion) => FeedbackEnvironment(
    appVersion: appVersion,
    platform: '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
  );
}

typedef FeedbackInsert = Future<void> Function(Map<String, dynamic> row);

/// Sends tester feedback to the developer.
///
/// Reports go to the same `debug_reports` table as the debug-log upload, with
/// `label = 'feedback'`, so there is one place to read both. The typed message
/// leads the report and the (already redacted) diagnostic log follows it.
///
/// When the server can't be reached or won't take the row, callers fall back to
/// [emailUri] — the report must have somewhere to go.
class FeedbackService {
  FeedbackService._()
    : _insertOverride = null,
      _userIdOverride = null,
      _userEmailOverride = null,
      _cloudReadyOverride = null,
      _logLinesOverride = null;

  /// Isolated instance for tests: no Supabase, no on-disk log.
  @visibleForTesting
  FeedbackService.forTesting({
    required FeedbackInsert insert,
    String? Function()? userId,
    String? Function()? userEmail,
    bool Function()? cloudReady,
    List<String> Function()? logLines,
  }) : _insertOverride = insert,
       _userIdOverride = userId ?? (() => null),
       _userEmailOverride = userEmail ?? (() => null),
       _cloudReadyOverride = cloudReady ?? (() => true),
       _logLinesOverride = logLines ?? (() => const []);

  static final instance = FeedbackService._();

  /// `label` value marking a row as tester feedback rather than a raw log.
  static const reportLabel = 'feedback';

  /// Longest message accepted. Enforced by the form; repeated here so the
  /// report can never exceed [maxContentBytes] on the message alone.
  static const maxMessageLength = 4000;

  /// Upper bound on the uploaded report, in UTF-8 bytes. The server's guest
  /// policy rejects anything over 120,000, so the log is trimmed (oldest
  /// first) to fit with room to spare.
  static const maxContentBytes = 100000;

  /// Postgres unique-violation: a row with this draft's id already exists.
  static const _duplicateKey = '23505';

  /// How much of the log rides along in an email. A `mailto:` link is a URL,
  /// and mail apps silently refuse very long ones.
  static const maxEmailLogLength = 3000;

  static const _sendTimeout = Duration(seconds: 20);

  final FeedbackInsert? _insertOverride;
  final String? Function()? _userIdOverride;
  final String? Function()? _userEmailOverride;
  final bool Function()? _cloudReadyOverride;
  final List<String> Function()? _logLinesOverride;

  SupabaseService get _supabase => SupabaseService.instance;

  bool get _cloudReady =>
      _cloudReadyOverride?.call() ?? _supabase.isInitialized;

  String? get _userId =>
      _userIdOverride != null ? _userIdOverride() : _supabase.currentUser?.id;

  /// The signed-in account's address, used to pre-fill the reply-to field.
  String? get accountEmail => _userEmailOverride != null
      ? _userEmailOverride()
      : _supabase.currentUser?.email;

  bool get isSignedIn => _userId != null;

  /// Log lines as they would be attached. Already redacted: [LogEntry.toLine]
  /// is the same boundary the debug-log export goes through.
  List<String> logLines() =>
      _logLinesOverride?.call() ??
      DebugLogService.instance.entries.map((e) => e.toLine()).toList();

  /// Send [draft] to the developer. Throws [FeedbackSendException] on any
  /// failure — never returns normally unless the server accepted the row.
  Future<void> submit(FeedbackDraft draft, FeedbackEnvironment env) async {
    final dlog = DebugLogService.instance;
    if (!_cloudReady) {
      dlog.log(LogCategory.network, 'Feedback not sent: cloud unavailable');
      throw const FeedbackSendException(FeedbackFailure.cloudUnavailable);
    }

    final lines = draft.includeLog ? logLines() : const <String>[];
    final report = composeReport(draft, env, lines);
    final replyTo = _clean(draft.replyTo);
    final row = <String, dynamic>{
      'id': draft.id,
      'user_id': _userId,
      // Only what is in the reply field. The form pre-fills it with the
      // account address; a tester who clears it is asking not to be
      // contacted, and gets that.
      'user_email': replyTo,
      'label': reportLabel,
      'content': report.content,
      'entry_count': report.logEntryCount,
    };

    try {
      await (_insertOverride ?? _insertIntoSupabase)(row).timeout(_sendTimeout);
    } on TimeoutException {
      dlog.log(LogCategory.network, 'Feedback not sent: timed out');
      throw const FeedbackSendException(FeedbackFailure.network, 'timeout');
    } on PostgrestException catch (e) {
      if (e.code == _duplicateKey) {
        // An earlier attempt with this id was stored after all; its
        // response never arrived. The feedback is there — this is success.
        dlog.log(
          LogCategory.network,
          'Feedback already stored by an earlier attempt',
        );
        return;
      }
      // Log the shape of the refusal, never the message the user typed.
      dlog.logError(
        LogCategory.network,
        'Feedback rejected status=${e.code} signedIn=$isSignedIn',
      );
      throw FeedbackSendException(FeedbackFailure.rejected, e.code);
    } catch (e) {
      dlog.logError(
        LogCategory.network,
        'Feedback not sent type=${e.runtimeType}',
      );
      throw FeedbackSendException(FeedbackFailure.network, '${e.runtimeType}');
    }

    dlog.log(
      LogCategory.network,
      'Feedback sent kind=${draft.kind.tag} logEntries=${report.logEntryCount} '
      'signedIn=$isSignedIn',
    );
  }

  Future<void> _insertIntoSupabase(Map<String, dynamic> row) =>
      _supabase.client.from('debug_reports').insert(row);

  /// Build the uploaded report: a header a human can scan, the message, then
  /// as much of the newest log as fits under [maxContentBytes].
  @visibleForTesting
  ({String content, int logEntryCount}) composeReport(
    FeedbackDraft draft,
    FeedbackEnvironment env,
    List<String> logLines,
  ) {
    final head = _header(draft, env);
    if (logLines.isEmpty) {
      return (content: head, logEntryCount: 0);
    }

    // Keep the NEWEST entries: what happened just before the tester opened
    // this form is what explains the report. Measured in bytes, as the
    // server measures it — an accented name or an emoji is several.
    final budget = maxContentBytes - utf8.encode(head).length - 120;
    final kept = <String>[];
    var used = 0;
    for (final line in logLines.reversed) {
      final size = utf8.encode(line).length + 1;
      if (used + size > budget) break;
      kept.add(line);
      used += size;
    }
    final dropped = logLines.length - kept.length;
    final title = dropped == 0
        ? '--- Diagnostic log (${kept.length} entries) ---'
        : '--- Diagnostic log (newest ${kept.length} of ${logLines.length} '
              'entries) ---';
    return (
      content: '$head\n$title\n${kept.reversed.join('\n')}',
      logEntryCount: kept.length,
    );
  }

  String _header(FeedbackDraft draft, FeedbackEnvironment env) {
    final replyTo = _clean(draft.replyTo);
    return [
      'CastCircle feedback',
      'Kind: ${draft.kind.tag}',
      'App: ${env.appVersion}',
      'Platform: ${env.platform}',
      'Account: ${isSignedIn ? 'signed in' : 'guest'}',
      'Reply-to: ${replyTo ?? '(none given)'}',
      '',
      'Message:',
      _boundedMessage(draft.message),
      '',
    ].join('\n');
  }

  /// A `mailto:` link carrying the same report, for when the in-app send
  /// can't work. The log is cut to its newest [maxEmailLogLength] characters.
  Uri emailUri(FeedbackDraft draft, FeedbackEnvironment env) {
    // Built by hand: Uri(queryParameters:) encodes spaces as '+', which mail
    // apps show literally — "It+stopped+listening".
    final subject = Uri.encodeComponent(emailSubject(draft, env));
    final body = Uri.encodeComponent(emailBody(draft, env));
    return Uri.parse(
      'mailto:${AppConstants.feedbackEmail}?subject=$subject&body=$body',
    );
  }

  String emailSubject(FeedbackDraft draft, FeedbackEnvironment env) =>
      'CastCircle feedback (${draft.kind.tag}, ${env.appVersion})';

  String emailBody(FeedbackDraft draft, FeedbackEnvironment env) {
    final head = _header(draft, env);
    if (!draft.includeLog) return head;
    final log = logLines().join('\n');
    if (log.isEmpty) return head;
    final tail = log.length > maxEmailLogLength
        ? log.substring(log.length - maxEmailLogLength)
        : log;
    return '$head\n--- Diagnostic log (most recent) ---\n$tail';
  }

  static String _boundedMessage(String message) {
    final trimmed = message.trim();
    return trimmed.length > maxMessageLength
        ? trimmed.substring(0, maxMessageLength)
        : trimmed;
  }

  static String? _clean(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
