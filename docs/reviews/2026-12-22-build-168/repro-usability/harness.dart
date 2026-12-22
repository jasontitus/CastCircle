import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:castcircle/app.dart';
import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:castcircle/main.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

const imgDir = 'build/ux-shots';
final shotKey = GlobalKey();
bool _fonts = false;

Future<void> loadFonts() async {
  if (_fonts) return;
  _fonts = true;
  final d =
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
  final r = FontLoader('Roboto');
  for (final f in ['Regular', 'Medium', 'Bold', 'Italic', 'Light']) {
    r.addFont(Future.value(
        ByteData.sublistView(File('$d/Roboto-$f.ttf').readAsBytesSync())));
  }
  await r.load();
  final m = FontLoader('MaterialIcons')
    ..addFont(Future.value(ByteData.sublistView(
        File('$d/MaterialIcons-Regular.otf').readAsBytesSync())));
  await m.load();
}

ParsedScript demoScript() => ScriptParser().parse(
    File('assets/demo/hamlet_demo.txt').readAsStringSync(),
    title: 'Hamlet (Demo)');

Production prod({String id = 'p1', String title = 'Hamlet', String org = 'local',
        String? code}) =>
    Production(
      id: id,
      title: title,
      organizerId: org,
      createdAt: DateTime(2026, 12, 1),
      status: ProductionStatus.scriptImported,
      joinCode: code,
    );

class Ux {
  Ux(this.t, this.container, this.db, this.errors);
  final WidgetTester t;
  final ProviderContainer container;
  final AppDatabase db;
  final List<String> errors;
  void Function(FlutterErrorDetails)? oldOnError;

  GoRouter? _r;
  GoRouter get router => _r ??= GoRouter.of(t.element(find.byType(Scaffold).last));
  Future<void> settle([int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 150));
    }
  }

  void drain() {
    Object? e;
    while ((e = t.takeException()) != null) {
      errors.add(e.toString().split('\n').first);
    }
  }

  Future<void> shot(String name) async {
    await t.runAsync(() async {
      final b = shotKey.currentContext!.findRenderObject()
          as RenderRepaintBoundary;
      final img = await b.toImage(pixelRatio: 1.5);
      final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
      File('$imgDir/$name.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  }
}

/// Pumps the REAL CastCircleApp (its own router), past the auth gate.
Future<Ux> pumpApp(
  WidgetTester t, {
  Size size = const Size(390, 844),
  double scale = 1.0,
  bool authed = true,
  Production? production,
  ParsedScript? script,
  String? character,
  EdgeInsets padding = const EdgeInsets.only(top: 24, bottom: 16),
  Map<String, Object> prefs = const {},
}) async {
  await loadFonts();
  final errors = <String>[];
  final m = t.binding.defaultBinaryMessenger;
  // Quiet stand-ins for platform plugins; system TTS "finishes" after 300 ms.
  const tts = MethodChannel('flutter_tts');
  m.setMockMethodCallHandler(tts, (c) async {
    if (c.method == 'speak') {
      Future.delayed(const Duration(milliseconds: 300), () {
        m.handlePlatformMessage('flutter_tts',
            const StandardMethodCodec().encodeMethodCall(const MethodCall('speak.onComplete')), (_) {});
      });
    }
    if (c.method == 'getVoices') return <Object?>[];
    if (c.method == 'getLanguages') return <Object?>['en-US', 'en-GB'];
    return 1;
  });
  for (final ch in ['com.llfbandit.app_links/events', 'com.llfbandit.app_links/messages',
      'dev.fluttercommunity.plus/share', 'com.tiltastech.castcircle/contacts']) {
    m.setMockMethodCallHandler(MethodChannel(ch), (c) async => null);
  }
  m.setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]));
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(
      '${d.exceptionAsString().split('\n').first} @@ ${d.context ?? ''}');
  addTearDown(() => FlutterError.onError = old);
  t.view.devicePixelRatio = 1.0;
  t.view.physicalSize = size;
  t.view.padding = FakeViewPadding(top: padding.top, bottom: padding.bottom);
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
  SharedPreferences.setMockInitialValues({
    'screenshot_mode': true,
    ...prefs,
  });
  final sp = await SharedPreferences.getInstance();
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final container = ProviderContainer(overrides: [
    databaseProvider.overrideWithValue(db),
    sharedPreferencesProvider.overrideWithValue(sp),
    connectivityChangesProvider.overrideWithValue(const Stream.empty()),
  ]);
  container.read(authGatePassedProvider.notifier).state = authed;
  if (production != null) {
    container.read(currentProductionProvider.notifier).state = production;
  }
  if (script != null) {
    container.read(currentScriptProvider.notifier).state = script;
  }
  if (character != null) {
    container.read(rehearsalCharacterProvider.notifier).state = character;
  }
  await t.pumpWidget(RepaintBoundary(
    key: shotKey,
    child: UncontrolledProviderScope(
        container: container, child: const CastCircleApp()),
  ));
  final ux = Ux(t, container, db, errors)..oldOnError = old;
  await ux.settle();
  return ux;
}

Future<void> done(Ux ux) async {
  await ux.t.pumpWidget(const SizedBox());
  await ux.t.pump(const Duration(seconds: 30));
  ux.container.dispose();
  await ux.t.pump(const Duration(seconds: 1));
  ux.drain();
  FlutterError.onError = ux.oldOnError;
}
