import 'dart:async';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/services/recording_sync_service.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/shell_harness.dart';

const _title = 'My Play';

void main() {
  final backend = FakeBackend.instance;
  setUpAll(() async {
    await backend.start();
    // Done once per app. In a test it would belong to that test's clock.
    await RecordingSyncService.instance.hydrateCache();
  });

  /// What castmates have recorded, by line id.
  late Set<String> inCloud;
  late bool offline;
  late int reads;
  late StreamController<List<ConnectivityResult>> network;

  setUp(() {
    backend.reset();
    inCloud = {};
    offline = false;
    reads = 0;
    network = StreamController.broadcast();
    backend.tables['recordings'] = (_) {
      reads++;
      // Not an exception: the client tries again after those, for seconds.
      if (offline) return FakeBackend.jsonResponse({'message': 'down'}, 500);
      return [
        for (final line in inCloud)
          {
            'line_id': line,
            'user_id': 'castmate',
            'audio_url':
                'http://127.0.0.1:1/storage/v1/object/public/recordings/'
                'p/HAMLET/$line.m4a',
            'duration_ms': 1000,
            'recorded_at': '2026-12-20T10:00:00Z',
          },
      ];
    };
  });
  tearDown(() => network.close());

  void castmateRecords(String line) {
    inCloud.add(line);
    backend.tables['$line.m4a'] = (_) =>
        http.Response.bytes([1, 2, 3], 200, headers: {});
  }

  /// The app with a production that was opened from Home.
  Future<ShellApp> open(WidgetTester tester, int number) async {
    final id = '2222222$number-2222-4222-8222-222222222222';
    await backend.signIn(tester);
    final app = await pumpShell(tester, network: network.stream);
    await app.container
        .read(productionsProvider.notifier)
        .add(testProduction(id: id, title: _title, organizerId: 'director'));
    await tester.runAsync(
      () => app.container
          .read(productionRepositoryProvider)
          .saveScriptLines(id, demoScript().lines),
    );
    await app.settle();
    await app.tap(find.text(_title));
    await app.expectStack('/ > /production');
    await app.settle();
    return app;
  }

  Set<String> takes(ShellApp app) =>
      app.container.read(understudyRecordingsProvider).keys.toSet();

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) =>
      states.forEach(tester.binding.handleAppLifecycleStateChanged);

  Future<void> goAway(WidgetTester tester) async => lifecycle(tester, [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]);

  Future<void> comeBack(WidgetTester tester) async => lifecycle(tester, [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]);

  testWidgets('a production opened offline gets the takes when the network '
      'returns', (tester) async {
    offline = true;
    castmateRecords('net1');
    final app = await open(tester, 1);
    expect(takes(app), isEmpty);
    expect(find.textContaining("Couldn't check for castmates'"), findsOne);

    network.add([ConnectivityResult.none]);
    await app.settle();
    offline = false;
    network.add([ConnectivityResult.wifi]);
    await app.settle();
    expect(takes(app), {'net1'});

    // Nothing new to look for: another event does not read the list again.
    final before = reads;
    network.add([ConnectivityResult.wifi, ConnectivityResult.vpn]);
    await app.settle();
    expect(reads, before);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('opening it again from Home gets them, too', (tester) async {
    offline = true;
    castmateRecords('home1');
    final app = await open(tester, 2);
    expect(takes(app), isEmpty);
    offline = false;
    app.router.pop();
    await app.settle();
    await app.tap(find.text(_title));
    await app.expectStack('/ > /production');
    await app.settle();
    expect(takes(app), {'home1'});
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('coming back to the app brings what was missed', (tester) async {
    castmateRecords('back1');
    final app = await open(tester, 3);
    expect(takes(app), {'back1'});
    final before = reads;

    // Only the control centre was open.
    lifecycle(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await app.settle();
    expect(reads, before);

    await goAway(tester);
    castmateRecords('back2');
    inCloud.remove('back1');
    await comeBack(tester);
    await app.settle();
    expect(takes(app), {'back2'});

    // Offline, nobody is told again and again.
    await tester.pump(const Duration(seconds: 10));
    offline = true;
    await goAway(tester);
    await comeBack(tester);
    await app.settle();
    expect(find.textContaining("Couldn't check for castmates'"), findsNothing);
    expect(takes(app), {'back2'});
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('sharing the open production starts to follow the cast', (
    tester,
  ) async {
    await backend.signIn(tester);
    const id = '22222229-2222-4222-8222-222222222222';
    backend.rpc['create_production'] = (_) => {'id': id, 'join_code': 'ABC234'};
    final app = await pumpShell(tester);
    await app.container
        .read(productionsProvider.notifier)
        .add(testProduction(id: id, title: _title));
    await app.settle();
    await app.tap(find.text(_title));
    await app.settle();
    final before = reads;
    castmateRecords('shared1');
    await tester.runAsync(
      () => shareLocalProduction(
        tester.element(find.byType(CastCircleApp)) as WidgetRef,
        app.container.read(currentProductionProvider)!,
      ),
    );
    await app.settle();
    expect(reads, greaterThan(before));
    expect(takes(app), {'shared1'});
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a wish during a sync that fails is not forgotten', (
    tester,
  ) async {
    castmateRecords('again1');
    final answer = Completer<Object?>();
    var first = true;
    final rows = backend.tables['recordings']!;
    backend.tables['recordings'] = (request) {
      if (!first) return rows(request);
      first = false;
      return answer.future;
    };
    final app = await open(tester, 4);
    network.add([ConnectivityResult.wifi]);
    await app.settle();
    expect(takes(app), isEmpty);
    answer.complete(FakeBackend.jsonResponse({'message': 'down'}, 500));
    await app.settle();
    expect(takes(app), {'again1'});
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('what is recorded while the app is away during a sync arrives', (
    tester,
  ) async {
    final answer = Completer<Object?>();
    var first = true;
    final rows = backend.tables['recordings']!;
    backend.tables['recordings'] = (request) {
      if (!first) return rows(request);
      first = false;
      return answer.future;
    };
    final app = await open(tester, 5);
    await goAway(tester);
    castmateRecords('away1');
    await comeBack(tester);
    await app.settle();
    expect(takes(app), isEmpty);
    // The list as it was before.
    answer.complete(<Object?>[]);
    await app.settle();
    expect(takes(app), {'away1'});

    // Once is enough.
    final before = reads;
    network.add([ConnectivityResult.wifi]);
    await app.settle();
    expect(reads, before);
    await app.close();
    await backend.signOut(tester);
  });

  for (final (number, what) in [(6, 'recordings'), (7, 'hang7.m4a')]) {
    testWidgets('an answer that never comes does not end syncing ($what)', (
      tester,
    ) async {
      castmateRecords('hang$number');
      var first = true;
      final real = backend.tables[what]!;
      backend.tables[what] = (request) {
        if (!first) return real(request);
        first = false;
        return Completer<Object?>().future;
      };
      final app = await open(tester, number);
      expect(first, isFalse);
      expect(takes(app), isEmpty);
      await tester.pump(const Duration(minutes: 3));
      await app.settle();
      await goAway(tester);
      await comeBack(tester);
      await app.settle();
      expect(takes(app), {'hang$number'});
      await app.close();
      await backend.signOut(tester);
    });
  }
}
