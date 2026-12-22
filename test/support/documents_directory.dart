import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Make path_provider report [current] as the documents directory. Returns a
/// function that moves it, like an app update on iOS.
void Function(Directory) useDocumentsDirectory(Directory current) {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var directory = current;
  messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return (moved) => directory = moved;
}
