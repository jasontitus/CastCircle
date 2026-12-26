import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/database/app_database.dart' show AppDatabase;
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/main.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:castcircle/providers/script_saver.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Screen sizes that have broken layouts before.
const smallPhone = Size(320, 568);
const phone = Size(390, 844);
const landscapePhone = Size(740, 360);
const tablet = Size(800, 1280);

ParsedScript demoScript() => ScriptParser().parse(
  File('assets/demo/hamlet_demo.txt').readAsStringSync(),
  title: 'Hamlet',
);

Production testProduction({
  String id = 'p1',
  String title = 'Hamlet',
  String organizerId = 'local',
  String? joinCode,
}) => Production(
  id: id,
  title: title,
  organizerId: organizerId,
  createdAt: DateTime(2026, 12, 1),
  status: ProductionStatus.scriptImported,
  joinCode: joinCode,
);

bool _fontsLoaded = false;

/// Real fonts, so that measured widths and contrast mean something.
Future<void> _loadFonts() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  final dir =
      '${Platform.environment['FLUTTER_ROOT']}'
      '/bin/cache/artifacts/material_fonts';
  ByteData read(String name) =>
      ByteData.sublistView(File('$dir/$name').readAsBytesSync());
  final roboto = FontLoader('Roboto');
  for (final weight in ['Regular', 'Medium', 'Bold', 'Italic', 'Light']) {
    roboto.addFont(Future.value(read('Roboto-$weight.ttf')));
  }
  await roboto.load();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(read('MaterialIcons-Regular.otf')))).load();
}

/// Stands in for the server behind the real [SupabaseService] and the real
/// Supabase client. Nothing leaves the process.
class FakeBackend {
  FakeBackend._();
  static final instance = FakeBackend._();

  static const userId = '99999999-9999-4999-8999-999999999999';
  static const email = 'sam@example.com';

  /// Answers by RPC name. A handler may throw [http.ClientException] to act
  /// offline, or return an [http.Response] for an error.
  final rpc = <String, FutureOr<Object?> Function(Map<String, dynamic>)>{};

  /// Rows answered by table name for plain selects.
  final tables = <String, FutureOr<Object?> Function(http.Request)>{};

  /// Paths of every request, such as `rpc/join_production` or `auth/token`.
  final calls = <String>[];
  final bodies = <String, List<Object?>>{};
  FutureOr<Object?> Function(String path, http.Request request)? onAuth;

  void reset() {
    rpc.clear();
    tables.clear();
    calls.clear();
    bodies.clear();
    onAuth = null;
  }

  /// For code that makes its own client: run it in [http.runWithClient].
  http.Client client() => MockClient(_handle);

  /// Call once from `setUpAll`.
  Future<void> start() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // One database per pumped app, never two on the same file.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    SharedPreferences.setMockInitialValues({});
    // The upload queue keeps its own database under the documents folder.
    final documents = Directory.systemTemp.createTempSync('castcircle_shell_');
    _documentsPath = documents.path;
    addTearDown(() => documents.deleteSync(recursive: true));
    _mockPlugins();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-key',
      httpClient: client(),
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
        localStorage: EmptyLocalStorage(),
      ),
      realtimeClientOptions: RealtimeClientOptions(
        transport: (_, __) => _DeadSocket(),
      ),
      debug: false,
    );
    // Reuses the client above: Supabase.initialize ignores a second call.
    await SupabaseService.instance.init(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-key',
    );
  }

  /// Sign in before the app starts, as a restored session would.
  Future<void> signIn(WidgetTester tester) async {
    await tester.runAsync(
      () => SupabaseService.instance.signInWithEmail(email, 'a long password'),
    );
    calls.clear();
  }

  /// What a stale email link or a failed token refresh does.
  void failAuthStream() =>
      Supabase.instance.client.auth
      // ignore: invalid_use_of_internal_member
      .notifyException(const AuthException('Email link is invalid'));

  Future<void> signOut(WidgetTester tester) async {
    if (!SupabaseService.instance.isSignedIn) return;
    await tester.runAsync(SupabaseService.instance.signOut);
  }

  Future<http.Response> _handle(http.Request request) async {
    final segments = request.url.pathSegments;
    final Object? body = request.body.isEmpty
        ? null
        : jsonDecode(request.body) as Object?;
    late final String path;
    FutureOr<Object?> answer;
    if (segments.first == 'auth') {
      path = 'auth/${segments.last}';
      _record(path, body);
      answer = onAuth?.call(segments.last, request) ?? _session();
    } else if (segments.contains('rpc')) {
      path = 'rpc/${segments.last}';
      _record(path, body);
      final handler = rpc[segments.last];
      answer = handler == null
          ? missingFunction(segments.last)
          : handler(body is Map<String, dynamic> ? body : const {});
    } else {
      path = '${request.method} ${segments.last}';
      _record(path, body);
      answer = tables[segments.last]?.call(request) ?? const <Object?>[];
    }
    var result = await answer;
    if (result is List && request.method == 'GET') {
      // Reads that ask for a count get it in this header.
      final range = result.isEmpty ? '*' : '0-${result.length - 1}';
      result = http.Response(
        jsonEncode(result),
        200,
        headers: {
          'content-type': 'application/json',
          'content-range': '$range/${result.length}',
        },
      );
    }
    final response = result is http.Response ? result : jsonResponse(result);
    return http.Response.bytes(
      response.bodyBytes,
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }

  void _record(String path, Object? body) {
    calls.add(path);
    (bodies[path] ??= []).add(body);
  }

  static http.Response jsonResponse(Object? body, [int status = 200]) =>
      http.Response(
        jsonEncode(body),
        status,
        headers: {'content-type': 'application/json'},
      );

  static http.Response missingFunction(String name) => jsonResponse({
    'code': 'PGRST202',
    'message': 'Could not find the function public.$name',
  }, 404);

  static Map<String, Object?> _session() {
    String part(Object json) =>
        base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
    final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 360000;
    return {
      'access_token':
          '${part({'alg': 'HS256', 'typ': 'JWT'})}.'
          '${part({'sub': userId, 'exp': expires, 'role': 'authenticated'})}'
          '.c2ln',
      'token_type': 'bearer',
      'expires_in': 360000,
      'expires_at': expires,
      'refresh_token': 'refresh',
      'user': user(),
    };
  }

  static Map<String, Object?> user() => {
    'id': userId,
    'aud': 'authenticated',
    'role': 'authenticated',
    'email': email,
    'app_metadata': <String, Object?>{},
    'user_metadata': <String, Object?>{},
    'created_at': '2026-01-01T00:00:00Z',
  };
}

/// A realtime socket that never connects and never fails.
class _DeadSocket extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  final _incoming = StreamController<dynamic>();
  final _outgoing = StreamController<dynamic>();

  @override
  Stream<dynamic> get stream => _incoming.stream;
  @override
  late final WebSocketSink sink = _DeadSink(_outgoing.sink);
  @override
  Future<void> get ready => Completer<void>().future;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
  @override
  String? get protocol => null;
}

class _DeadSink implements WebSocketSink {
  _DeadSink(this._sink);
  final StreamSink<dynamic> _sink;
  @override
  void add(dynamic data) {}
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<dynamic> stream) async {}
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  Future<void> get done => _sink.done;
}

/// Text handed to the system share sheet, newest last.
final sharedTexts = <String>[];

/// Set to make the contact picker fail the way a refused permission does.
PlatformException? contactPickerError;

/// What the contact picker returns: name, phone and email.
Map<String, String?>? pickedContact;

late String _documentsPath;

/// The app's documents folder during these tests.
String get documentsPath => _documentsPath;

/// Whether the last share told iPads where to point the share sheet.
bool sharedWithOrigin = false;

void _mockPlugins() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const tts = MethodChannel('flutter_tts');
  messenger.setMockMethodCallHandler(tts, (call) async {
    if (call.method == 'speak') {
      Future.delayed(const Duration(milliseconds: 300), () {
        messenger.handlePlatformMessage(
          'flutter_tts',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('speak.onComplete'),
          ),
          (_) {},
        );
      });
    }
    if (call.method == 'getVoices') return <Object?>[];
    if (call.method == 'getLanguages') return <Object?>['en-US', 'en-GB'];
    return 1;
  });
  for (final name in [
    'com.llfbandit.app_links/events',
    'com.llfbandit.app_links/messages',
  ]) {
    messenger.setMockMethodCallHandler(
      MethodChannel(name),
      (call) async => null,
    );
  }
  messenger.setMockMethodCallHandler(
    const MethodChannel('dev.fluttercommunity.plus/share'),
    (call) async {
      final arguments = call.arguments;
      if (arguments is Map) {
        sharedTexts.add('${arguments['text']}');
        sharedWithOrigin = ((arguments['originWidth'] as num?) ?? 0) > 0;
      }
      return 'shared';
    },
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.tiltastech.castcircle/contacts'),
    (call) async {
      final error = contactPickerError;
      if (error != null) throw error;
      return pickedContact;
    },
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('dev.fluttercommunity.plus/package_info'),
    (call) async => {
      'appName': 'CastCircle',
      'packageName': 'com.tiltastech.castcircle',
      'version': '9.8.7',
      'buildNumber': '654',
      'buildSignature': '',
    },
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (call) async => _documentsPath,
  );
  messenger.setMockMessageHandler(
    'dev.flutter.pigeon.wakelock_plus_platform_interface'
    '.WakelockPlusApi.toggle',
    (_) async => const StandardMessageCodec().encodeMessage(<Object?>[null]),
  );
}

/// The real [CastCircleApp] with its own router, on a chosen screen size.
class ShellApp {
  ShellApp._(this.tester, this.container, this.preferences, this._oldOnError);

  final WidgetTester tester;
  final ProviderContainer container;
  final SharedPreferences preferences;
  final void Function(FlutterErrorDetails)? _oldOnError;

  bool _closed = false;

  /// First line of every Flutter error so far, layout overflow included.
  final errors = <String>[];

  late final GoRouter router = GoRouter.of(
    tester.element(find.byType(Scaffold).last),
  );

  /// The open pages, bottom first, such as `/ > /production`.
  String get stack => router.routerDelegate.currentConfiguration.matches
      .map((match) => match.matchedLocation)
      .join(' > ');

  /// Expect the open pages to become [expected]. Getting there can take real
  /// database work, so a fixed number of frames is not enough on a busy
  /// machine.
  Future<void> expectStack(Object expected) async {
    final matcher = wrapMatcher(expected);
    for (var i = 0; i < 60 && !matcher.matches(stack, {}); i++) {
      await settle();
    }
    expect(stack, matcher);
  }

  Future<void> settle([int frames = 8]) async {
    for (var i = 0; i < frames; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 150));
    }
  }

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await settle();
  }

  List<String> get overflows =>
      errors.where((error) => error.contains('overflowed')).toSet().toList();

  /// Unmount and run out every timer. Call at the end of each test.
  Future<void> close() async {
    _closed = true;
    await tester.pumpWidget(const SizedBox());
    // Realtime channels keep a rejoin timer until they are removed.
    unawaited(Supabase.instance.client.removeAllChannels());
    await settle(2);
    await tester.pump(const Duration(seconds: 30));
    container.dispose();
    await tester.pump(const Duration(seconds: 1));
    FlutterError.onError = _oldOnError;
  }
}

Future<ShellApp> pumpShell(
  WidgetTester tester, {
  Size size = phone,
  double textScale = 1,
  bool passedAuthGate = true,
  Production? production,
  ParsedScript? script,
  String? character,
  Map<String, Object> prefs = const {},
  bool settle = true,
  Stream<List<ConnectivityResult>> network = const Stream.empty(),
}) async {
  await _loadFonts();
  _mockPlugins();
  sharedTexts.clear();
  sharedWithOrigin = false;
  contactPickerError = null;
  pickedContact = null;

  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size
    ..padding = const FakeViewPadding(top: 24, bottom: 16);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(() {
    tester.view.reset();
    tester.platformDispatcher.clearTextScaleFactorTestValue();
  });

  SharedPreferences.setMockInitialValues({'screenshot_mode': true, ...prefs});
  final preferences = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(
        AppDatabase.forTesting(NativeDatabase.memory()),
      ),
      sharedPreferencesProvider.overrideWithValue(preferences),
      connectivityChangesProvider.overrideWithValue(network),
      // Signing in starts the real queue, which uses the real database.
      syncQueueProvider.overrideWithValue(SyncQueue.forTesting(_NoUploads())),
    ],
  );
  container.read(authGatePassedProvider.notifier).state = passedAuthGate;
  if (production != null) {
    container.read(currentProductionProvider.notifier).state = production;
  }
  if (script != null) {
    container.read(currentScriptProvider.notifier).state = script;
  }
  if (character != null) {
    container.read(rehearsalCharacterProvider.notifier).state = character;
  }

  final oldOnError = FlutterError.onError;
  final app = ShellApp._(tester, container, preferences, oldOnError);
  FlutterError.onError = (details) {
    // A failed expect is reported here too, and has to reach the framework or
    // the test hangs instead of failing.
    if (details.library?.toLowerCase() == 'flutter test framework') {
      oldOnError?.call(details);
    } else {
      app.errors.add(details.exceptionAsString().split('\n').first);
    }
  };
  addTearDown(() {
    FlutterError.onError = oldOnError;
    // Only after a failure: leave nothing running for the next test.
    if (!app._closed) container.dispose();
  });

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const CastCircleApp(),
    ),
  );
  if (settle) await app.settle();
  return app;
}

class _NoUploads implements RecordingUploader {
  @override
  bool get isReady => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
