import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../../core/app_version.dart';
import '../../core/constants.dart';
import '../../core/responsive.dart';
import '../../core/toast.dart';
import '../../data/services/analytics_service.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/feedback_service.dart';

/// Where a beta tester tells us what happened.
///
/// One screen, reachable from everywhere a tester might be when something
/// goes wrong (home, a production's menu, Settings, the sign-in screen). It
/// asks for the one thing only they know — what they were doing — and attaches
/// the rest itself: build, platform and the diagnostic log.
///
/// A send that fails stays on screen with the text intact and offers email
/// instead. Feedback must never appear sent when it wasn't.
class FeedbackScreen extends StatefulWidget {
  const FeedbackScreen({
    super.key,
    this.service,
    this.environment,
    this.launchEmail,
  });

  /// Test hook: replaces the Supabase-backed service.
  @visibleForTesting
  final FeedbackService? service;

  /// Test hook: replaces the platform version lookup.
  @visibleForTesting
  final Future<FeedbackEnvironment>? environment;

  /// Test hook: replaces `launchUrl` for the email fallback.
  @visibleForTesting
  final Future<bool> Function(Uri uri)? launchEmail;

  @override
  State<FeedbackScreen> createState() => _FeedbackScreenState();
}

class _FeedbackScreenState extends State<FeedbackScreen> {
  final _messageController = TextEditingController();
  final _emailController = TextEditingController();
  late final FeedbackService _service =
      widget.service ?? FeedbackService.instance;
  late final Future<FeedbackEnvironment> _environment =
      widget.environment ??
      AppVersion.load().then((v) => FeedbackEnvironment.current(v.tag));

  FeedbackKind _kind = FeedbackKind.problem;
  bool _includeLog = true;
  bool _sending = false;
  FeedbackSendException? _failure;

  /// The id the current text was last sent under, and that text. Sending
  /// the same thing again reuses the id, so a retry after "couldn't confirm
  /// this was sent" cannot store it twice; changing anything makes it new
  /// feedback with a new id.
  String? _draftId;
  String? _draftFingerprint;

  @override
  void initState() {
    super.initState();
    _emailController.text = _service.accountEmail ?? '';
    // The Send button's enabled state follows the text.
    _messageController.addListener(_onMessageChanged);
  }

  @override
  void dispose() {
    _messageController.removeListener(_onMessageChanged);
    _messageController.dispose();
    _emailController.dispose();
    super.dispose();
  }

  void _onMessageChanged() => setState(() {});

  bool get _hasMessage => _messageController.text.trim().isNotEmpty;

  FeedbackDraft get _draft {
    final fingerprint = [
      _kind.tag,
      _messageController.text.trim(),
      _emailController.text.trim(),
      _includeLog,
    ].join('\u0000');
    if (_draftId == null || fingerprint != _draftFingerprint) {
      _draftId = const Uuid().v4();
      _draftFingerprint = fingerprint;
    }
    return FeedbackDraft(
      id: _draftId!,
      kind: _kind,
      message: _messageController.text,
      replyTo: _emailController.text,
      includeLog: _includeLog,
    );
  }

  /// Show exactly the log lines that would be attached. Read-only, and
  /// in place: the developer log screen has upload, clear and crash-test
  /// tools that have no business in front of a signed-out tester.
  void _showLog() {
    final lines = _service.logLines();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Diagnostic log'),
        content: SizedBox(
          width: 560,
          child: lines.isEmpty
              ? const Text('The log is empty.')
              : Scrollbar(
                  child: SingleChildScrollView(
                    child: SelectableText(
                      lines.join('\n'),
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  String get _prompt => switch (_kind) {
    FeedbackKind.problem => 'What were you doing, and what happened instead?',
    FeedbackKind.idea => 'What would make rehearsing easier?',
    FeedbackKind.other => 'Tell us anything.',
  };

  Future<void> _send() async {
    if (!_hasMessage || _sending) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _sending = true;
      _failure = null;
    });
    final draft = _draft;
    try {
      await _service.submit(draft, await _environment);
    } on FeedbackSendException catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _failure = e;
      });
      return;
    }
    AnalyticsService.instance.logFeedbackSent(
      kind: draft.kind.tag,
      channel: 'in_app',
    );
    if (!mounted) return;
    _finish('Thanks — your feedback was sent.');
  }

  /// Hand the same report to the mail app; if there isn't one, to the share
  /// sheet. Stays on this screen: we can't know whether they pressed Send in
  /// the mail app, so we must not claim it went.
  Future<void> _sendByEmail() async {
    final draft = _draft;
    final env = await _environment;
    final uri = _service.emailUri(draft, env);
    var opened = false;
    try {
      opened = await (widget.launchEmail ?? launchUrl)(uri);
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Opening mail app for feedback failed type=${e.runtimeType}',
      );
    }
    if (!mounted) return;
    if (opened) {
      AnalyticsService.instance.logFeedbackSent(
        kind: draft.kind.tag,
        channel: 'email',
      );
      ScaffoldMessenger.of(context).showAutoToast(
        const SnackBar(
          content: Text('Press send in your mail app to finish.'),
          duration: Duration(seconds: 6),
        ),
      );
      return;
    }

    // No mail app set up. The share sheet can still reach Messages, Gmail,
    // Notes — anything that gets the text to us.
    final box = context.findRenderObject() as RenderBox?;
    try {
      await Share.share(
        'To: ${AppConstants.feedbackEmail}\n\n${_service.emailBody(draft, env)}',
        subject: _service.emailSubject(draft, env),
        sharePositionOrigin: box != null
            ? box.localToGlobal(Offset.zero) & box.size
            : null,
      );
      AnalyticsService.instance.logFeedbackSent(
        kind: draft.kind.tag,
        channel: 'share',
      );
    } catch (e) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Sharing feedback failed type=${e.runtimeType}',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(
            "Couldn't open mail or sharing. Please email "
            '${AppConstants.feedbackEmail} directly.',
          ),
          duration: const Duration(seconds: 10),
        ),
      );
    }
  }

  void _finish(String message) {
    // Capture before leaving: this screen's messenger lookup dies with it.
    final messenger = ScaffoldMessenger.of(context);
    final router = GoRouter.maybeOf(context);
    if (router != null && router.canPop()) {
      router.pop();
    } else if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      router?.go('/');
    }
    messenger.showAutoToast(
      SnackBar(content: Text(message), duration: const Duration(seconds: 4)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);

    return PopScope(
      // Leaving mid-send would hide a failure and drop the text.
      canPop: !_sending,
      child: Scaffold(
        appBar: AppBar(title: const Text('Send feedback')),
        body: SafeArea(
          child: ContentConstraint(
            maxWidth: 640,
            // A scroll view over a Column, not a lazy ListView: the form is
            // short, and a field scrolled out of a ListView is torn down —
            // taking keyboard focus with it mid-sentence.
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'CastCircle is in beta. What worked, what didn’t, what’s '
                    'missing — all of it helps, and a real person reads it.',
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.4),
                  ),
                  const SizedBox(height: 20),
                  // Wrap, not SegmentedButton: three labels don't fit one row on a
                  // narrow phone at a large text scale.
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final kind in FeedbackKind.values)
                        ChoiceChip(
                          label: Text(kind.label),
                          selected: _kind == kind,
                          onSelected: _sending
                              ? null
                              : (_) => setState(() => _kind = kind),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const Key('feedback-message'),
                    controller: _messageController,
                    enabled: !_sending,
                    minLines: 5,
                    maxLines: 10,
                    maxLength: FeedbackService.maxMessageLength,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: InputDecoration(
                      labelText: 'Your feedback',
                      hintText: _prompt,
                      // Keep the label up so the prompt shows before the field
                      // is focused — it is the instruction, not decoration.
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      alignLabelWithHint: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('feedback-email'),
                    controller: _emailController,
                    enabled: !_sending,
                    keyboardType: TextInputType.emailAddress,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Email (optional)',
                      helperText: 'Only if you’d like a reply.',
                      border: OutlineInputBorder(),
                      prefixIcon: Icon(Icons.email_outlined),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _includeLog,
                    onChanged: _sending
                        ? null
                        : (v) => setState(() => _includeLog = v),
                    title: const Text('Attach diagnostic log'),
                    subtitle: const Text(
                      'Recent app activity and errors from this device. It is '
                      'filtered to leave out script lines, emails and join '
                      'codes, but can include character names, production '
                      'titles or file names.',
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      key: const Key('feedback-view-log'),
                      onPressed: _showLog,
                      child: const Text('See what’s in the log'),
                    ),
                  ),
                  FutureBuilder<FeedbackEnvironment>(
                    future: _environment,
                    builder: (context, snap) => Text(
                      (snap.hasData
                              ? 'Also sent: app version '
                                    '${snap.data!.appVersion} and your device’s '
                                    'system version.'
                              : 'Also sent: app version and your device’s '
                                    'system version.') +
                          (_service.isSignedIn
                              ? ' Linked to your account.'
                              : ''),
                      style: theme.textTheme.bodySmall?.copyWith(color: muted),
                    ),
                  ),
                  if (_failure != null) ...[
                    const SizedBox(height: 16),
                    _buildFailure(theme, _failure!),
                  ],
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    key: const Key('feedback-send'),
                    onPressed: _hasMessage && !_sending ? _send : null,
                    icon: _sending
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send),
                    label: Text(
                      _sending
                          ? 'Sending…'
                          : _failure != null
                          ? 'Try again'
                          : 'Send feedback',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFailure(ThemeData theme, FeedbackSendException failure) {
    final onError = theme.colorScheme.onErrorContainer;
    return Card(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Not sent',
              style: theme.textTheme.titleSmall?.copyWith(
                color: onError,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${failure.userMessage} Your text is still here — try again, '
              'or send it by email instead.',
              style: theme.textTheme.bodyMedium?.copyWith(color: onError),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('feedback-email-fallback'),
              onPressed: _sendByEmail,
              style: OutlinedButton.styleFrom(foregroundColor: onError),
              icon: const Icon(Icons.email_outlined),
              label: const Text('Send by email'),
            ),
          ],
        ),
      ),
    );
  }
}
