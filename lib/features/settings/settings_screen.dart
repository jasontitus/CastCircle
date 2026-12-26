import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_version.dart';
import '../../core/constants.dart';
import '../../core/responsive.dart';
import '../../core/share_origin.dart';
import '../../core/toast.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/supabase_service.dart';
import '../../data/services/tts_service.dart';
import '../../main.dart' show sharedPreferencesProvider;
import '../auth/auth_screen.dart';
import 'account_deletion_flow.dart';
import '../rehearsal/rehearsal_settings.dart';
import 'sign_out.dart';

const _rehearsalSettingsKey = 'rehearsal_settings_v1';

class RehearsalSettingController<T> extends StateNotifier<T> {
  RehearsalSettingController(
    this._preferences,
    this._settingKey,
    super.initialState,
  );

  final SharedPreferences _preferences;
  final String _settingKey;

  @override
  set state(T value) {
    if (value == super.state) return;
    super.state = value;

    final settings = _readRehearsalSettings(_preferences);
    settings[_settingKey] = value;
    unawaited(
      _preferences
          .setString(
            _rehearsalSettingsKey,
            jsonEncode({'version': 1, 'settings': settings}),
          )
          .then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              DebugLogService.instance.logError(
                LogCategory.general,
                'Could not save rehearsal setting $_settingKey',
                error,
                stack,
              );
            },
          ),
    );
  }
}

Map<String, dynamic> _readRehearsalSettings(SharedPreferences preferences) {
  final raw = preferences.getString(_rehearsalSettingsKey);
  if (raw == null) return {};
  try {
    final record = jsonDecode(raw);
    if (record is! Map<String, dynamic> || record['version'] != 1) return {};
    final settings = record['settings'];
    return settings is Map<String, dynamic>
        ? Map<String, dynamic>.from(settings)
        : {};
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.general,
      'Could not read rehearsal settings',
      error,
      stack,
    );
    return {};
  }
}

T _settingValue<T>(Object? value, T fallback) {
  if (fallback is int && value is num) return value.toInt() as T;
  if (fallback is double && value is num) return value.toDouble() as T;
  return value is T ? value : fallback;
}

StateNotifierProvider<RehearsalSettingController<T>, T>
_persistedRehearsalSetting<T>(String key, T fallback) {
  return StateNotifierProvider<RehearsalSettingController<T>, T>((ref) {
    final preferences = ref.watch(sharedPreferencesProvider);
    final saved = _readRehearsalSettings(preferences)[key];
    return RehearsalSettingController<T>(
      preferences,
      key,
      _settingValue(saved, fallback),
    );
  });
}

final jumpBackLinesProvider = _persistedRehearsalSetting(
  'jumpBackLines',
  AppConstants.defaultJumpBackLines,
);
final playbackSpeedProvider = _persistedRehearsalSetting(
  'playbackSpeed',
  AppConstants.defaultPlaybackSpeed,
);
final matchThresholdProvider = _persistedRehearsalSetting(
  'matchThreshold',
  AppConstants.defaultMatchThreshold,
);

/// Silence (ms) the actor must hold after a confirmed match before the
/// rehearsal auto-advances to the next line.
final rehearsalAdvanceSilenceMsProvider = _persistedRehearsalSetting(
  'advanceSilenceMs',
  500,
);

/// Speed multiplier used when fast mode is active.
final fastModeSpeedProvider = _persistedRehearsalSetting(
  'fastModeSpeed',
  AppConstants.defaultFastModeSpeed,
);

/// Delay between lines in normal mode (milliseconds).
final lineDelayProvider = _persistedRehearsalSetting(
  'lineDelay',
  AppConstants.defaultLineDelay,
);

/// Delay between lines in fast mode (milliseconds).
final fastModeLineDelayProvider = _persistedRehearsalSetting(
  'fastModeLineDelay',
  AppConstants.defaultFastModeLineDelay,
);

/// When true, fast mode is active — TTS plays faster with shorter gaps.
final fastModeEnabledProvider = _persistedRehearsalSetting(
  'fastModeEnabled',
  false,
);

/// When true, fall back to understudy recordings when the primary actor
/// hasn't recorded a line.
final understudyFallbackProvider = _persistedRehearsalSetting(
  'understudyFallback',
  true,
);

/// Rehearsal script font size (adjustable via +/- in rehearsal top bar).
final rehearsalFontSizeProvider = _persistedRehearsalSetting('fontSize', 18.0);

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jumpBackLines = ref.watch(jumpBackLinesProvider);
    final playbackSpeed = ref.watch(playbackSpeedProvider);
    final matchThreshold = ref.watch(matchThresholdProvider);
    // Rebuild when a session starts or ends.
    ref.watch(authStateProvider);
    final user = SupabaseService.instance.currentUser;
    final understudyFallback = ref.watch(understudyFallbackProvider);
    final fastModeSpeed = ref.watch(fastModeSpeedProvider);
    final lineDelay = ref.watch(lineDelayProvider);
    final fastModeLineDelay = ref.watch(fastModeLineDelayProvider);
    final advanceSilenceMs = ref.watch(rehearsalAdvanceSilenceMsProvider);

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: () {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            } else {
              GoRouter.of(context).go('/');
            }
          },
        ),
        title: const Text('Settings'),
      ),
      body: ContentConstraint(
        maxWidth: 640,
        child: ListView(
          children: [
            // First, above the sliders: someone who opened Settings because
            // something went wrong shouldn't have to scroll to say so.
            _sectionHeader(context, 'Help & Feedback'),
            ListTile(
              leading: const Icon(Icons.feedback_outlined),
              title: const Text('Send feedback'),
              subtitle: const Text(
                'Report a problem or suggest an idea — this is a beta',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => context.push('/feedback'),
            ),
            ListTile(
              leading: const Icon(Icons.help_outline),
              title: const Text('How it works'),
              subtitle: const Text('Replay the introduction'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => context.push('/welcome'),
            ),
            _sectionHeader(context, 'Rehearsal'),
            ListTile(
              title: const Text('Jump back'),
              subtitle: Text(
                jumpBackLines == 1
                    ? 'The jump-back button goes back 1 line'
                    : 'The jump-back button goes back $jumpBackLines lines',
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.remove),
                    tooltip: 'Fewer lines',
                    onPressed: jumpBackLines > 1
                        ? () => ref.read(jumpBackLinesProvider.notifier).state--
                        : null,
                  ),
                  Text(
                    '$jumpBackLines',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  IconButton(
                    icon: const Icon(Icons.add),
                    tooltip: 'More lines',
                    onPressed: jumpBackLines < 20
                        ? () => ref.read(jumpBackLinesProvider.notifier).state++
                        : null,
                  ),
                ],
              ),
            ),
            ListTile(
              title: const Text('Playback speed'),
              subtitle: Slider(
                value: playbackSpeed,
                min: 0.5,
                max: 2.0,
                divisions: 6,
                label: '${playbackSpeed}x',
                onChanged: (v) =>
                    ref.read(playbackSpeedProvider.notifier).state = v,
              ),
              trailing: Text('${playbackSpeed}x'),
            ),
            ListTile(
              title: const Text('Fast mode speed'),
              subtitle: Slider(
                value: fastModeSpeed,
                min: 1.0,
                max: 3.0,
                divisions: 8,
                label: '${fastModeSpeed}x',
                onChanged: (v) =>
                    ref.read(fastModeSpeedProvider.notifier).state = v,
              ),
              trailing: Text('${fastModeSpeed}x'),
            ),
            _StrictnessTile(
              threshold: matchThreshold,
              onChanged: (value) =>
                  ref.read(matchThresholdProvider.notifier).state = value,
            ),
            const QuietBehaviorTile(),
            _sectionHeader(context, 'Voices'),
            SwitchListTile(
              title: const Text('Use understudy recordings'),
              subtitle: const Text(
                'When the main actor hasn\'t recorded a line',
              ),
              value: understudyFallback,
              onChanged: (v) =>
                  ref.read(understudyFallbackProvider.notifier).state = v,
              secondary: const Icon(Icons.people_outline),
            ),
            if (Platform.isAndroid || Platform.isIOS)
              ValueListenableBuilder<bool>(
                valueListenable: TtsService.instance.kokoroLoadedListenable,
                builder: (context, loaded, _) => ListTile(
                  title: const Text('Character voices'),
                  subtitle: Text(
                    loaded
                        ? 'Ready'
                        : 'Not ready yet. Using your device\'s own voice',
                  ),
                  leading: Icon(
                    loaded ? Icons.record_voice_over : Icons.voice_over_off,
                    color: loaded ? Colors.green : Colors.orange,
                  ),
                ),
              )
            else
              const ListTile(
                title: Text('System text-to-speech'),
                subtitle: Text('Using voices provided by the operating system'),
                leading: Icon(Icons.record_voice_over, color: Colors.green),
              ),
            ListTile(
              leading: const Icon(Icons.smart_toy),
              title: const Text('Voice downloads'),
              subtitle: Text(
                Platform.isAndroid || Platform.isIOS
                    ? 'Download voices so they work offline'
                    : 'Your computer\'s own voices need no download',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => context.push('/ai-models'),
            ),
            _sectionHeader(context, 'Web Editor'),
            ListTile(
              leading: const Icon(Icons.language),
              title: const Text('Edit on the Web'),
              subtitle: const Text('Open the script editor in your browser'),
              trailing: const Icon(Icons.share),
              onTap: () {
                final email = SupabaseService.instance.currentUser?.email ?? '';
                final text =
                    'Edit your CastCircle script on the web:\n'
                    'https://castcircle-app.web.app'
                    '${email.isNotEmpty ? '\n\nSign in with: $email' : ''}';
                Share.share(
                  text,
                  subject: 'CastCircle Web Editor',
                  sharePositionOrigin: shareOriginOf(context),
                );
              },
            ),
            _sectionHeader(context, 'Account'),
            if (user == null)
              ListTile(
                leading: const Icon(Icons.login),
                title: const Text('Sign in or create an account'),
                subtitle: const Text(
                  'Join a cast, or share your production with one',
                ),
                onTap: () => openSignIn(context, ref),
              )
            else ...[
              ListTile(
                leading: const Icon(Icons.person_outline),
                title: const Text('Signed in'),
                subtitle: Text(user.email ?? 'Your CastCircle account'),
              ),
              ListTile(
                leading: const Icon(Icons.logout),
                title: const Text('Sign Out'),
                onTap: () => _confirmSignOut(context, ref),
              ),
              ListTile(
                key: const Key('settings-delete-account'),
                leading: const Icon(Icons.delete_forever_outlined),
                title: const Text('Delete account'),
                subtitle: const Text('See what goes first, then decide'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => context.push('/delete-account'),
              ),
            ],
            _sectionHeader(context, 'About'),
            FutureBuilder<AppVersion>(
              future: AppVersion.load(),
              builder: (context, snap) => ListTile(
                title: const Text('CastCircle'),
                subtitle: Text(
                  'Beta · Version ${snap.data?.display ?? 'unavailable'}',
                ),
                leading: const Icon(Icons.theater_comedy),
              ),
            ),
            ExpansionTile(
              title: const Text('Advanced'),
              subtitle: const Text('Timing, matching and troubleshooting'),
              children: [
                ListTile(
                  title: const Text('Pause between lines'),
                  subtitle: Slider(
                    value: lineDelay.toDouble(),
                    min: 0,
                    max: 2000,
                    divisions: 20,
                    label: '${lineDelay}ms',
                    onChanged: (v) =>
                        ref.read(lineDelayProvider.notifier).state = v.round(),
                  ),
                  trailing: Text('${lineDelay}ms'),
                ),
                ListTile(
                  title: const Text('Pause between lines in fast mode'),
                  subtitle: Slider(
                    value: fastModeLineDelay.toDouble(),
                    min: 0,
                    max: 500,
                    divisions: 10,
                    label: '${fastModeLineDelay}ms',
                    onChanged: (v) =>
                        ref.read(fastModeLineDelayProvider.notifier).state = v
                            .round(),
                  ),
                  trailing: Text('${fastModeLineDelay}ms'),
                ),
                ListTile(
                  title: const Text('Words that must match'),
                  subtitle: Slider(
                    value: matchThreshold.toDouble(),
                    min: 30,
                    max: 100,
                    divisions: 14,
                    label: '$matchThreshold%',
                    onChanged: (v) =>
                        ref.read(matchThresholdProvider.notifier).state = v
                            .round(),
                  ),
                  trailing: Text('$matchThreshold%'),
                ),
                ListTile(
                  title: const Text('Wait after your line'),
                  subtitle: Slider(
                    value: advanceSilenceMs.toDouble(),
                    min: 200,
                    max: 1000,
                    divisions: 16,
                    label: '${advanceSilenceMs}ms',
                    onChanged: (v) =>
                        ref
                            .read(rehearsalAdvanceSilenceMsProvider.notifier)
                            .state = v
                            .round(),
                  ),
                  trailing: Text('${advanceSilenceMs}ms'),
                ),
                ListTile(
                  leading: const Icon(Icons.bug_report),
                  title: const Text('Voice test'),
                  subtitle: const Text(
                    'Try the voices and see how they perform',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => context.push('/kokoro-debug'),
                ),
                ListTile(
                  leading: const Icon(Icons.terminal),
                  title: const Text('Debug log'),
                  subtitle: const Text(
                    'What the app has been doing, to send with a problem report',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => context.push('/debug-log'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmSignOut(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Sign out?'),
        content: const Text(
          'Your productions stay on this device and come back when you sign '
          'in again. Recordings still waiting to upload are sent then.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Sign Out'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    // Signing out ends the only session that can ask the server what became
    // of a deletion the app never saw finish.
    final container = ProviderScope.containerOf(context, listen: false);
    final router = GoRouter.of(context);
    final messenger = ScaffoldMessenger.of(context);
    if (await settleAccountDeletionBeforeSignOut(container)) {
      messenger.showAutoToast(
        const SnackBar(
          content: Text('Your account was deleted.'),
          duration: Duration(seconds: 6),
        ),
      );
      router.go('/auth');
      return;
    }
    if (!context.mounted) return;

    final problem = await signOutOfAccount(ref);
    if (!context.mounted) return;
    if (problem != null) {
      ScaffoldMessenger.of(context).showAutoToast(
        SnackBar(
          content: Text(switch (problem) {
            SignOutProblem.serverUnreachable =>
              'Signed out on this device, but the server couldn\'t be '
                  'reached. Sign in and out again later to be sure the '
                  'session is closed.',
            SignOutProblem.localCleanup =>
              'Signed out, but some files on this device could not be '
                  'cleared.',
          }),
          duration: const Duration(seconds: 8),
        ),
      );
    }
    context.go('/auth');
  }

  Widget _sectionHeader(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}

/// How closely a spoken line has to match, in words rather than a percentage.
class _StrictnessTile extends StatelessWidget {
  const _StrictnessTile({required this.threshold, required this.onChanged});

  final int threshold;
  final ValueChanged<int> onChanged;

  static const _levels = {
    55: 'Relaxed',
    AppConstants.defaultMatchThreshold: 'Normal',
    90: 'Exact',
  };

  @override
  Widget build(BuildContext context) => ListTile(
    title: const Text('How strict'),
    subtitle: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _levels.containsKey(threshold)
              ? 'How closely your line has to match the script'
              : 'Set to $threshold% in Advanced',
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: [
            for (final MapEntry(key: value, value: label) in _levels.entries)
              ChoiceChip(
                label: Text(label),
                selected: value == threshold,
                onSelected: (_) => onChanged(value),
              ),
          ],
        ),
      ],
    ),
  );
}
