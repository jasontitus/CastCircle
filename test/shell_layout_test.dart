import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

const _sizes = {
  'small phone': (smallPhone, 1.0),
  'small phone, double text': (smallPhone, 2.0),
  'phone': (phone, 1.0),
  'phone, double text': (phone, 2.0),
  'landscape phone': (landscapePhone, 1.0),
  'landscape phone, double text': (landscapePhone, 2.0),
  'tablet': (tablet, 1.0),
};

const _routes = [
  '/',
  '/production',
  '/cast',
  '/cast-setup',
  '/voice-config',
  '/editor',
  '/characters',
  '/scenes',
  '/welcome',
  '/setup-models',
  '/ai-models',
  '/kokoro-debug',
  '/settings',
  '/join',
  '/auth',
];

final _joined = CastMemberModel(
  id: 'm1',
  productionId: 'p1',
  userId: 'u1',
  characterName: 'BARNARDO',
  displayName: 'Alexandria Featherstonehaugh',
  role: CastRole.primary,
  invitedAt: DateTime(2026),
  joinedAt: DateTime(2026),
);

Future<ShellApp> _open(
  WidgetTester tester,
  String route, {
  required (Size, double) view,
}) async {
  final app = await pumpShell(
    tester,
    size: view.$1,
    textScale: view.$2,
    passedAuthGate: route != '/auth',
    production: route == '/' || route == '/auth'
        ? null
        : testProduction(organizerId: FakeBackend.userId, joinCode: 'ABC234'),
    script: demoScript(),
    character: 'HAMLET',
  );
  if (route == '/') {
    for (final title in ['Hamlet', 'The Importance of Being Earnest']) {
      await app.container
          .read(productionsProvider.notifier)
          .add(testProduction(id: title, title: title));
    }
  } else if (route != '/auth') {
    app.router.push(route);
    await app.settle();
    await app.container.read(castMembersProvider.notifier).save(_joined);
    await app.container
        .read(castMembersProvider.notifier)
        .save(
          CastMemberModel(
            id: 'm2',
            productionId: 'p1',
            characterName: 'HAMLET',
            displayName: 'Alexandria Featherstonehaugh',
            role: CastRole.primary,
            invitedAt: DateTime(2026),
          ),
        );
  }
  await app.settle();
  return app;
}

void main() {
  setUpAll(FakeBackend.instance.start);
  setUp(FakeBackend.instance.reset);

  for (final route in _routes) {
    for (final MapEntry(key: name, value: view) in _sizes.entries) {
      testWidgets('$route fits on a $name', (tester) async {
        if (route != '/auth') await FakeBackend.instance.signIn(tester);
        final app = await _open(tester, route, view: view);
        final errors = app.errors.toSet().toList();
        await app.close();
        await FakeBackend.instance.signOut(tester);
        expect(errors, isEmpty);
      });
    }

    testWidgets('$route meets the accessibility guidelines', (tester) async {
      final semantics = tester.ensureSemantics();
      if (route != '/auth') await FakeBackend.instance.signIn(tester);
      final app = await _open(tester, route, view: (phone, 1.0));
      try {
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(tester, meetsGuideline(textContrastGuideline));
      } finally {
        await app.close();
        await FakeBackend.instance.signOut(tester);
        semantics.dispose();
      }
    }, semanticsEnabled: false);
  }

  for (final size in [smallPhone, landscapePhone]) {
    testWidgets('the end of the walkthrough fits at double text on $size', (
      tester,
    ) async {
      final app = await pumpShell(tester, size: size, textScale: 2);
      app.router.push('/welcome');
      await app.settle();
      while (find.text('Next').evaluate().isNotEmpty) {
        await app.tap(find.text('Next'));
      }
      expect(find.text('Try the demo').hitTestable(), findsOneWidget);
      expect(app.errors, isEmpty);
      await app.close();
    });
  }
}
