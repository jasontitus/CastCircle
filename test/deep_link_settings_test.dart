import 'dart:io';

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
}
