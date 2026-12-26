import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'debug_log_service.dart';
import 'deep_link_service.dart';

/// Keeps an unused invite on the device, so that it is still there after the
/// app was closed to confirm an email address.
class PendingJoinStore {
  const PendingJoinStore(this._prefs);

  final SharedPreferences _prefs;

  static const _key = 'pending_join';

  /// Most invites are used the same day. One this old is only in the way.
  static const _maxAge = Duration(days: 14);

  PendingJoin? load() {
    try {
      final stored = _prefs.getString(_key);
      if (stored == null) return null;
      final {'link': String link, 'savedAt': String savedAt} =
          jsonDecode(stored) as Map<String, dynamic>;
      if (DateTime.now().difference(DateTime.parse(savedAt)) > _maxAge) {
        return null;
      }
      return PendingJoin.fromUri(Uri.parse(link));
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Reading the saved invite failed type=${error.runtimeType}',
        null,
        stack,
      );
      return null;
    }
  }

  /// Remember [invite], or forget the saved one when it is null.
  Future<void> save(PendingJoin? invite) async {
    try {
      if (invite == null) {
        await _prefs.remove(_key);
        return;
      }
      await _prefs.setString(
        _key,
        jsonEncode({
          'link': invite.toUri().toString(),
          'savedAt': DateTime.now().toIso8601String(),
        }),
      );
    } catch (error, stack) {
      DebugLogService.instance.logError(
        LogCategory.general,
        'Saving the invite failed type=${error.runtimeType}',
        null,
        stack,
      );
    }
  }
}
