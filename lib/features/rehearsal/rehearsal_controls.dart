import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings/settings_screen.dart'
    show fastModeEnabledProvider, rehearsalFontSizeProvider;
import 'rehearsal_labels.dart';
import 'rehearsal_settings.dart';

/// One of the round buttons under the script. [onTap] null disables it.
class RehearsalControlButton extends StatelessWidget {
  const RehearsalControlButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final color = onTap == null
        ? Colors.grey[500]!
        : primary
        ? accent
        : Colors.white;
    final size = primary ? 56.0 : 48.0;

    return Semantics(
      button: true,
      enabled: onTap != null,
      label: label,
      excludeSemantics: true,
      onTap: onTap,
      child: InkResponse(
        onTap: onTap,
        radius: 36,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  color: primary
                      ? accent.withValues(alpha: 0.2)
                      : Colors.grey[850],
                  shape: BoxShape.circle,
                  border: primary ? Border.all(color: accent, width: 2) : null,
                ),
                child: Icon(icon, color: color, size: primary ? 28 : 22),
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(color: color, fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The bar under the script. Every button gets the same width, so none is
/// pushed off a small screen.
class RehearsalControlBar extends StatelessWidget {
  const RehearsalControlBar({super.key, required this.buttons});

  final List<Widget> buttons;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
    ),
    child: Row(
      children: [
        for (final button in buttons)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: Center(child: button),
            ),
          ),
      ],
    ),
  );
}

/// Something the actor should know that stays until it no longer applies,
/// with at most one thing to do about it. Sits above the controls, where a
/// SnackBar would cover them.
class RehearsalNotice {
  const RehearsalNotice(this.message, {this.actionLabel, this.onAction});

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
}

class RehearsalNoticeStrip extends StatelessWidget {
  const RehearsalNoticeStrip({super.key, required this.notice});

  final RehearsalNotice notice;

  @override
  Widget build(BuildContext context) {
    final message = Semantics(
      liveRegion: true,
      child: Text(
        notice.message,
        style: const TextStyle(color: Colors.white, fontSize: 14),
      ),
    );
    final action = notice.actionLabel == null
        ? null
        : TextButton(
            onPressed: notice.onAction,
            style: TextButton.styleFrom(
              foregroundColor: Colors.amber[200],
              minimumSize: const Size(48, 48),
            ),
            child: Text(notice.actionLabel!),
          );
    // Large text on a phone needs the full width for each.
    final stacked =
        MediaQuery.textScalerOf(context).scale(14) > 18 &&
        MediaQuery.sizeOf(context).width < 600;

    return Container(
      width: double.infinity,
      color: const Color(0xFF263238),
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      // Large, but the script and the controls need room as well.
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.6,
        child: stacked
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: message,
                  ),
                  if (action != null)
                    Align(alignment: Alignment.centerRight, child: action),
                ],
              )
            : Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: message,
                    ),
                  ),
                  ?action,
                ],
              ),
      ),
    );
  }
}

/// Says whose turn it is. Announced only when it is the actor's: a screen
/// reader must not talk over the other parts.
class TurnChip extends StatelessWidget {
  const TurnChip({
    super.key,
    required this.label,
    required this.icon,
    required this.color,
    this.announce = false,
  });

  final String label;
  final IconData icon;
  final Color color;
  final bool announce;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: announce,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(color: color, fontSize: 12)),
        ],
      ),
    ),
  );
}

/// Close, scene, display options, whose turn it is, and progress.
class RehearsalTopBar extends StatelessWidget {
  const RehearsalTopBar({
    super.key,
    required this.sceneName,
    required this.modeLabel,
    required this.linesHidden,
    required this.turn,
    required this.progress,
    required this.onClose,
    required this.onDisplayOptions,
  });

  final String sceneName;
  final String modeLabel;
  final bool linesHidden;
  final Widget turn;
  final double progress;
  final VoidCallback onClose;
  final VoidCallback onDisplayOptions;

  @override
  Widget build(BuildContext context) {
    final subtitleStyle = TextStyle(color: Colors.grey[400], fontSize: 12);
    // The bar has a fixed job in a fixed space. The script itself has its own
    // size control and follows the system setting in full.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white),
              tooltip: 'Leave rehearsal',
              onPressed: onClose,
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    sceneName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                    ),
                  ),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          modeLabel.toUpperCase(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: subtitleStyle,
                        ),
                      ),
                      if (linesHidden) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            linesHiddenLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: subtitleStyle,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.format_size, color: Colors.white),
              tooltip: 'Text size and speed',
              onPressed: onDisplayOptions,
            ),
            turn,
            // The progress bar below says the same thing.
            if (MediaQuery.sizeOf(context).width >= 360) ...[
              const SizedBox(width: 8),
              Text('${(progress * 100).toInt()}%', style: subtitleStyle),
            ],
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

/// Text size, fast mode and what happens when the actor goes quiet.
class RehearsalOptionsSheet extends ConsumerWidget {
  const RehearsalOptionsSheet({
    super.key,
    required this.showQuietSetting,
    required this.recognitionIsPersonal,
  });

  /// False while only listening: the actor has no lines to forget.
  final bool showQuietSetting;

  /// Recognition has been adapted to this actor or production.
  final bool recognitionIsPersonal;

  static const _minSize = 12.0;
  static const _maxSize = 36.0;

  static Future<void> show(
    BuildContext context, {
    required bool showQuietSetting,
    required bool recognitionIsPersonal,
  }) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => RehearsalOptionsSheet(
      showQuietSetting: showQuietSetting,
      recognitionIsPersonal: recognitionIsPersonal,
    ),
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final size = ref.watch(rehearsalFontSizeProvider);
    void resize(double by) =>
        ref.read(rehearsalFontSizeProvider.notifier).state = (size + by).clamp(
          _minSize,
          _maxSize,
        );

    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.format_size),
            title: const Text('Text size'),
            subtitle: Text('${size.round()}'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.text_decrease),
                  tooltip: 'Smaller text',
                  onPressed: size > _minSize ? () => resize(-2) : null,
                ),
                IconButton(
                  icon: const Icon(Icons.text_increase),
                  tooltip: 'Larger text',
                  onPressed: size < _maxSize ? () => resize(2) : null,
                ),
              ],
            ),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.bolt),
            title: const Text('Fast'),
            subtitle: const Text(
              'Other parts speak faster, with less of a gap',
            ),
            value: ref.watch(fastModeEnabledProvider),
            onChanged: (value) =>
                ref.read(fastModeEnabledProvider.notifier).state = value,
          ),
          if (showQuietSetting) const QuietBehaviorTile(),
          if (recognitionIsPersonal)
            const ListTile(
              leading: Icon(Icons.record_voice_over),
              title: Text('Recognition is tuned to your voice'),
            ),
        ],
      ),
    );
  }
}
