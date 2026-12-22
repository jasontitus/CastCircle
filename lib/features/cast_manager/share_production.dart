import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/toast.dart';
import '../../data/models/cast_member_model.dart';
import '../../data/models/production_models.dart';
import '../../data/services/debug_log_service.dart';
import '../../data/services/demo_production_service.dart';
import '../../providers/production_providers.dart';

/// Made signed out and never shared: no server has heard of it, so its join
/// code opens nothing.
bool isOnThisDeviceOnly(Production production) =>
    production.organizerId.isEmpty || production.organizerId == 'local';

/// The bundled demo is never shareable.
bool canShareWithCast(Production production) =>
    isOnThisDeviceOnly(production) && !DemoProductionService.isDemo(production);

/// Ask, then turn a device-only [production] into a shared one. Returns
/// whether it is now shared. Scripts can be licensed, so nothing is uploaded
/// before the organizer has read what goes and agreed.
Future<bool> offerToShareWithCast(
  BuildContext context,
  WidgetRef ref,
  Production production, {
  @visibleForTesting
  Future<Production> Function(WidgetRef, Production) share =
      shareLocalProduction,
}) async {
  final agreed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text('Share "${production.title}" with a cast?'),
      content: const Text(
        'Right now it is only on this device. Sharing uploads the script, '
        'your cast list and any lines you have recorded, so the people you '
        'invite can use them.\n\n'
        'Only share scripts you have permission to share.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Upload and share'),
        ),
      ],
    ),
  );
  if (agreed != true || !context.mounted) return false;

  final messenger = ScaffoldMessenger.of(context);
  try {
    final shared = await share(ref, production);
    if (!context.mounted) return true;
    if (ref.read(currentProductionProvider)?.id == shared.id) {
      setCurrentProduction(
        ref,
        shared,
        script: ref.read(currentScriptProvider),
      );
    }
    // Parts assigned before sharing exist only on this device. The queue
    // creates them on the server; sending the same id twice is harmless.
    final invitations = [
      for (final member in ref.read(castMembersProvider))
        if (member.productionId == shared.id &&
            !member.hasJoined &&
            member.role != CastRole.organizer)
          member,
    ];
    await ref
        .read(castMembersProvider.notifier)
        .savePendingInvitations(invitations);
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          'Sharing "${shared.title}". You can invite your cast from '
          'Cast & Roles.',
        ),
      ),
    );
    return true;
  } catch (error, stack) {
    DebugLogService.instance.logError(
      LogCategory.error,
      'Sharing a device-only production failed',
      error,
      stack,
    );
    messenger.showAutoToast(
      SnackBar(
        content: Text(
          'Couldn\'t share "${production.title}". It is still safe on this '
          'device. Check your connection and try again.',
        ),
        duration: const Duration(seconds: 6),
      ),
    );
    return false;
  }
}
