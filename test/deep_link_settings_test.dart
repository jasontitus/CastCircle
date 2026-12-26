import 'dart:io';

import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// app_links delivers invite links. With Flutter's own handling on as well,
/// each link arrives twice, and the second one replaces every open page.
void main() {
  test('iOS leaves links to app_links', () {
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    expect(
      plist,
      matches(RegExp(r'<key>FlutterDeepLinkingEnabled</key>\s*<false/>')),
    );
  });

  test('Android leaves links to app_links', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    final activity = RegExp(
      r'<activity\s.*?</activity>',
      dotAll: true,
    ).firstMatch(manifest)!.group(0)!;
    expect(
      activity,
      matches(
        RegExp(
          r'<meta-data\s+android:name="flutter_deeplinking_enabled"\s+'
          r'android:value="false"\s*/>',
        ),
      ),
    );
  });

  test('a link that starts the iOS app is handed to app_links', () {
    // app_links 6 does not hear about it: iOS gives it to the scene only.
    final scene = File('ios/Runner/SceneDelegate.swift').readAsStringSync();
    expect(scene, contains('willConnectTo'));
    expect(scene, contains('AppLinks.shared.handleLink(url:'));
  });

  test(
    'a new invite wins over the one the app was first opened with',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/messages'),
        (call) async => switch (call.method) {
          'getInitialLink' => 'castcircle://join?code=ABC234',
          'getLatestLink' => 'castcircle://join?code=XYZ567',
          _ => null,
        },
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/events'),
        (_) async => null,
      );
      await DeepLinkService.instance.init();
      expect(DeepLinkService.instance.latestPendingJoin!.code, 'XYZ567');
    },
  );

  test('iOS and macOS open the app for invitation links', () {
    for (final platform in ['ios', 'macos']) {
      expect(
        File('$platform/Runner/Info.plist').readAsStringSync(),
        matches(
          RegExp(
            r'<key>CFBundleURLSchemes</key>\s*<array>\s*'
            r'<string>castcircle</string>',
          ),
        ),
        reason: platform,
      );
    }
  });
}
