import 'package:package_info_plus/package_info_plus.dart';

/// The running build, as a tester would need to quote it.
class AppVersion {
  const AppVersion({required this.version, required this.buildNumber});

  /// Marketing version, e.g. `0.1.1`. Empty when the platform lookup failed.
  final String version;

  /// Build number, e.g. `168`. Empty when the platform lookup failed.
  final String buildNumber;

  bool get isKnown => version.isNotEmpty;

  /// `0.1.1 (168)` — what Settings and the About dialog show.
  String get display => isKnown ? '$version ($buildNumber)' : 'unavailable';

  /// `0.1.1+168` — the pubspec form, used in logs and feedback reports.
  String get tag => isKnown ? '$version+$buildNumber' : 'unknown';

  // Memoized: the version can't change while the app runs, and a fresh
  // PackageInfo future per rebuild made the FutureBuilder flicker through its
  // loading state on every settings rebuild.
  static Future<AppVersion>? _cached;

  /// Never throws: a version lookup that fails must not take the About dialog
  /// or a feedback report down with it.
  static Future<AppVersion> load() => _cached ??= () async {
    try {
      final info = await PackageInfo.fromPlatform();
      return AppVersion(version: info.version, buildNumber: info.buildNumber);
    } catch (_) {
      return const AppVersion(version: '', buildNumber: '');
    }
  }();
}
