import 'dart:async';

import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import '../../main.dart' show firebaseAvailable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';

import '../../core/app_version.dart';
import '../../core/share_origin.dart';
import '../../data/services/feedback_service.dart';

import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../core/toast.dart';

class DebugLogScreen extends StatefulWidget {
  const DebugLogScreen({super.key});

  @override
  State<DebugLogScreen> createState() => _DebugLogScreenState();
}

class _DebugLogScreenState extends State<DebugLogScreen> {
  final _log = DebugLogService.instance;
  LogCategory? _filter;
  Timer? _refreshTimer;
  final _scrollController = ScrollController();
  int _lastEntryCount = -1;

  @override
  void initState() {
    super.initState();
    // Refresh every 2 seconds to pick up new entries — but only rebuild
    // when something actually arrived.
    _refreshTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!mounted) return;
      final count = _log.entryCount;
      if (count != _lastEntryCount) {
        _lastEntryCount = count;
        setState(() {});
      }
    });
    // Log a memory snapshot when opening the screen
    _log.getMemoryUsage();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  /// Upload the log shown on screen to the developer.
  ///
  /// Signed in, it goes up as this account's raw log. Not signed in, the
  /// server only accepts it in the shape of guest feedback (and only once
  /// the guest-feedback migration is applied) — so that is how it is sent,
  /// and a refusal says what to do instead rather than printing a database
  /// error.
  Future<void> _sendToDeveloper() async {
    final entries = _log.entriesForCategory(_filter);
    final text = entries.map((e) => e.toLine()).join('\n');
    final label = _filter != null ? _filter!.tag : 'full';
    final messenger = ScaffoldMessenger.of(context);
    final supa = SupabaseService.instance;
    try {
      if (!supa.isInitialized) throw Exception('Supabase not initialized');
      final user = supa.currentUser;
      if (user != null) {
        await supa.client.from('debug_reports').insert({
          'user_id': user.id,
          'user_email': user.email ?? 'unknown',
          'label': label,
          'content': text,
          'entry_count': entries.length,
        });
      } else {
        final version = await AppVersion.load();
        await FeedbackService.instance.submit(
          FeedbackDraft(
            id: const Uuid().v4(),
            kind: FeedbackKind.problem,
            message: 'Debug log sent from the Debug Log screen ($label).',
          ),
          FeedbackEnvironment.current(version.tag),
        );
      }
      // Do NOT clear the log here — uploading and wiping in one tap is
      // surprising and destroys the local copy the user may still need. Use
      // the explicit "Clear log" (trash) action to clear.
      if (mounted) setState(() {});
      messenger.showAutoToast(
        SnackBar(content: Text('Sent $label log (${entries.length} entries)')),
      );
    } on FeedbackSendException catch (e) {
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            '${e.userMessage} Use the share button to send the log another '
            'way.',
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    } catch (e) {
      _log.logError(
        LogCategory.network,
        'Debug log upload failed type=${e.runtimeType}',
      );
      messenger.showAutoToast(
        SnackBar(
          content: Text(
            "Couldn't send the log (${e is PostgrestException ? 'server said ${e.code}' : 'no connection'}). "
            'Use the share button to send it another way.',
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = _log.entriesForCategory(_filter);
    final physicalMB = _log.lastPhysicalMB;
    final availableMB = _log.lastAvailableMB;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Debug Log'),
        actions: [
          IconButton(
            icon: const Icon(Icons.cloud_upload),
            tooltip: 'Send to developer',
            onPressed: _sendToDeveloper,
          ),
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: 'Share log',
            onPressed: () {
              final entries = _log.entriesForCategory(_filter);
              final text = entries.map((e) => e.toLine()).join('\n');
              final label = _filter != null
                  ? '${_filter!.tag} log'
                  : 'full log';
              Share.share(
                text,
                subject: 'CastCircle $label',
                sharePositionOrigin: shareOriginOf(context),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: 'Copy log',
            onPressed: () {
              final entries = _log.entriesForCategory(_filter);
              final text = entries.map((e) => e.toLine()).join('\n');
              Clipboard.setData(ClipboardData(text: text));
              final label = _filter != null
                  ? '${_filter!.tag} log'
                  : 'full log';
              ScaffoldMessenger.of(context).showAutoToast(
                SnackBar(
                  content: Text('Copied $label (${entries.length} entries)'),
                ),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear log',
            onPressed: () async {
              await _log.clear();
              if (!mounted) return;
              setState(() {});
            },
          ),
          PopupMenuButton<String>(
            onSelected: (action) async {
              if (action == 'test_nonfatal' && firebaseAvailable) {
                _log.log(
                  LogCategory.firebase,
                  'Sending non-fatal error to Crashlytics...',
                );
                try {
                  await FirebaseCrashlytics.instance.recordError(
                    Exception('Crashlytics test non-fatal'),
                    StackTrace.current,
                    reason: 'test from debug screen',
                  );
                  _log.log(LogCategory.firebase, 'Non-fatal error sent OK');
                } catch (e) {
                  _log.log(LogCategory.firebase, 'Non-fatal error FAILED: $e');
                }
                if (mounted) setState(() {});
              }
              if (action == 'test_log' && firebaseAvailable) {
                _log.log(
                  LogCategory.firebase,
                  'Sending custom log to Crashlytics...',
                );
                FirebaseCrashlytics.instance.log(
                  'Test log from debug screen at ${DateTime.now()}',
                );
                _log.log(LogCategory.firebase, 'Custom log sent');
                try {
                  await FirebaseCrashlytics.instance.setCustomKey(
                    'test_key',
                    'test_value_${DateTime.now().millisecondsSinceEpoch}',
                  );
                  _log.log(LogCategory.firebase, 'Custom key set OK');
                } catch (e) {
                  _log.log(LogCategory.firebase, 'Custom key FAILED: $e');
                }
                if (mounted) setState(() {});
              }
              if (action == 'test_fatal' && firebaseAvailable) {
                _log.log(
                  LogCategory.firebase,
                  'Throwing fatal Dart exception...',
                );
                if (mounted) setState(() {});
                // Small delay so log entry is visible before crash
                await Future.delayed(const Duration(milliseconds: 200));
                throw Exception('Crashlytics test fatal error');
              }
              if (action == 'test_native_crash' && firebaseAvailable) {
                _log.log(
                  LogCategory.firebase,
                  'Triggering native crash (SIGABRT)...',
                );
                if (mounted) setState(() {});
                await Future.delayed(const Duration(milliseconds: 200));
                FirebaseCrashlytics.instance.crash();
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'test_nonfatal',
                child: Text('Send Non-Fatal Error'),
              ),
              const PopupMenuItem(
                value: 'test_log',
                child: Text('Send Custom Log + Key'),
              ),
              const PopupMenuItem(
                value: 'test_fatal',
                child: Text('Test Fatal Exception'),
              ),
              const PopupMenuItem(
                value: 'test_native_crash',
                child: Text('Test Native Crash (SIGABRT)'),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          // Memory status bar
          _buildMemoryBar(physicalMB, availableMB),

          // Category filter chips
          _buildFilterRow(),

          // Log entries
          Expanded(
            child: entries.isEmpty
                ? const Center(
                    child: Text(
                      'No log entries',
                      style: TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.builder(
                    controller: _scrollController,
                    reverse: true, // newest at bottom, scrolls from bottom
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount: entries.length,
                    itemBuilder: (context, index) {
                      // Reverse index so newest is at bottom
                      final entry = entries[entries.length - 1 - index];
                      return _buildLogEntry(entry);
                    },
                  ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.small(
        onPressed: () async {
          final mem = await _log.getMemoryUsage();
          _log.log(
            LogCategory.memory,
            '${mem['physicalFootprintMB']}MB used, ${mem['availableMemoryMB']}MB available (manual check)',
          );
          if (mounted) setState(() {});
        },
        tooltip: 'Check memory now',
        child: const Icon(Icons.memory),
      ),
    );
  }

  Widget _buildMemoryBar(int physicalMB, int availableMB) {
    final totalMB = physicalMB + availableMB;
    final usageRatio = totalMB > 0 ? physicalMB / totalMB : 0.0;
    final color = usageRatio > 0.8
        ? Colors.red
        : usageRatio > 0.6
        ? Colors.orange
        : Colors.green;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: Colors.grey[900],
      child: Row(
        children: [
          Icon(Icons.memory, size: 16, color: color),
          const SizedBox(width: 8),
          Text(
            '${physicalMB}MB',
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.bold,
              fontSize: 14,
            ),
          ),
          const SizedBox(width: 4),
          Text('used', style: TextStyle(color: Colors.grey[500], fontSize: 12)),
          const SizedBox(width: 16),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: usageRatio.clamp(0.0, 1.0),
                minHeight: 6,
                backgroundColor: Colors.grey[800],
                color: color,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '${availableMB}MB free',
            style: TextStyle(color: Colors.grey[500], fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterRow() {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        children: [
          _filterChip('All', null),
          ...LogCategory.values.map((c) => _filterChip(c.tag, c)),
        ],
      ),
    );
  }

  Widget _filterChip(String label, LogCategory? category) {
    final selected = _filter == category;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: FilterChip(
        label: Text(label, style: const TextStyle(fontSize: 11)),
        selected: selected,
        onSelected: (_) => setState(() => _filter = category),
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
      ),
    );
  }

  Widget _buildLogEntry(LogEntry entry) {
    final color = _colorForCategory(entry.category);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            child: Text(
              entry.timeString,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: Colors.grey[600],
              ),
            ),
          ),
          SizedBox(
            width: 28,
            child: Text(
              entry.category.tag,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
          ),
          Expanded(
            child: Text(
              entry.message,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 11,
                color: entry.isError ? Colors.red[300] : Colors.grey[300],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Color _colorForCategory(LogCategory category) {
    switch (category) {
      case LogCategory.memory:
        return Colors.cyan;
      case LogCategory.stt:
        return Colors.orange;
      case LogCategory.tts:
        return Colors.green;
      case LogCategory.rehearsal:
        return Colors.purple;
      case LogCategory.network:
        return Colors.blue;
      case LogCategory.firebase:
        return Colors.amber;
      case LogCategory.general:
        return Colors.grey;
      case LogCategory.ai:
        return Colors.purpleAccent;
      case LogCategory.error:
        return Colors.red;
    }
  }
}
