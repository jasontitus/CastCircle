import 'dart:io';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:castcircle/main.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Screen sizes every studio, editor and import layout has to survive.
const layouts = <String, (Size, double)>{
  'small phone': (Size(320, 568), 1.0),
  'phone': (Size(390, 844), 1.0),
  'landscape': (Size(740, 360), 1.0),
  'small phone, double text': (Size(320, 568), 2.0),
  'phone, double text': (Size(390, 844), 2.0),
  'landscape, double text': (Size(740, 360), 2.0),
};

ParsedScript demoScript() => ScriptParser().parse(
  File('assets/demo/hamlet_demo.txt').readAsStringSync(),
  title: 'Hamlet (Demo)',
);

Production testProduction({
  String id = 'p1',
  String organizerId = 'local',
  String? scriptPath,
}) => Production(
  id: id,
  title: 'Hamlet',
  organizerId: organizerId,
  createdAt: DateTime(2026, 12, 1),
  status: ProductionStatus.scriptImported,
  scriptPath: scriptPath,
);

bool _fontsLoaded = false;

/// Layouts are only worth checking with the real font: the test font's
/// letters are about twice as wide.
Future<void> loadAppFonts() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  final root = Platform.environment['FLUTTER_ROOT'];
  final folder = '$root/bin/cache/artifacts/material_fonts';
  Future<ByteData> font(String name) async =>
      ByteData.sublistView(File('$folder/$name').readAsBytesSync());
  await (FontLoader('Roboto')
        ..addFont(font('Roboto-Regular.ttf'))
        ..addFont(font('Roboto-Medium.ttf'))
        ..addFont(font('Roboto-Bold.ttf')))
      .load();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(font('MaterialIcons-Regular.otf'))).load();
}

/// Deletes the documents folder of a test. The second copy of a script is
/// written after a save, on an isolate the clock of the test does not reach,
/// and can put a file in the folder while it is being deleted. That write is
/// over in no time, so try again, but not for ever.
Future<void> deleteTestFolder(Directory folder, {int tries = 40}) async {
  for (var left = tries - 1; ; left--) {
    try {
      folder.deleteSync(recursive: true);
      return;
    } on FileSystemException {
      if (left <= 0 || !folder.existsSync()) rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// The real app with its real router, past the sign-in gate, on a temporary
/// documents folder and an in-memory database.
class AppHarness {
  AppHarness._(this.tester, this.container, this.documents);

  final WidgetTester tester;
  final ProviderContainer container;
  final Directory documents;

  GoRouter? _router;
  GoRouter get router =>
      _router ??= GoRouter.of(tester.element(find.byType(Scaffold).last));

  String get location => router.routerDelegate.currentConfiguration.matches
      .map((match) => match.matchedLocation)
      .join(' > ');

  /// Fixed pumps: several screens show spinners that never settle. Each one
  /// also lets real file and database work finish.
  Future<void> settle([int frames = 8]) async {
    for (var i = 0; i < frames; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 4)),
      );
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  /// For work on real files, which a busy machine can slow down at will. When
  /// [done] never comes true the test goes on, and fails at what it expects.
  Future<void> settleUntil(bool Function() done) async {
    for (var i = 0; i < 60 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await settle();
  }

  Future<void> open(String route) async {
    router.push(route);
    await settle();
  }

  ParsedScript get script => container.read(currentScriptProvider)!;

  /// Take the app down inside the test, so no timer outlives it.
  Future<void> close() async {
    await tester.pumpWidget(const SizedBox());
    await settle(3);
    await tester.pump(const Duration(seconds: 30));
    container.dispose();
    await tester.pump(const Duration(seconds: 1));
  }

  static Future<AppHarness> pump(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1,
    Production? production,
    ParsedScript? script,
    List<Override> overrides = const [],
  }) async {
    await loadAppFonts();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    final documents = Directory.systemTemp.createTempSync('castcircle-test');
    addTearDown(() => deleteTestFolder(documents));
    Future<Object?> quiet(MethodCall _) async => null;
    final channels = <String, Future<Object?> Function(MethodCall)>{
      'plugins.flutter.io/path_provider': (_) async => documents.path,
      'com.llfbandit.app_links/events': quiet,
      'com.llfbandit.app_links/messages': quiet,
      'flutter_tts': quiet,
    };
    for (final entry in channels.entries) {
      messenger.setMockMethodCallHandler(MethodChannel(entry.key), entry.value);
      addTearDown(
        () =>
            messenger.setMockMethodCallHandler(MethodChannel(entry.key), null),
      );
    }
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface'
      '.WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]),
    );

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(() {
      tester.view.reset();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    SharedPreferences.setMockInitialValues({'screenshot_mode': true});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(
          AppDatabase.forTesting(NativeDatabase.memory()),
        ),
        sharedPreferencesProvider.overrideWithValue(prefs),
        connectivityChangesProvider.overrideWithValue(const Stream.empty()),
        ...overrides,
      ],
    );
    container.read(authGatePassedProvider.notifier).state = true;
    if (production != null) {
      container.read(currentProductionProvider.notifier).state = production;
    }
    if (script != null) {
      container.read(currentScriptProvider.notifier).state = script;
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const CastCircleApp(),
      ),
    );
    final harness = AppHarness._(tester, container, documents);
    await harness.settle();
    // The start screen has its own tests; only what is opened on top counts.
    tester.takeException();
    return harness;
  }
}
