import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'harness.dart';

const sizes = {
  'small': (Size(320, 568), 1.0),
  'phone': (Size(390, 844), 1.0),
  'phone2x': (Size(390, 844), 2.0),
  'land': (Size(740, 360), 1.0),
  'tablet': (Size(800, 1280), 1.0),
};
const routes = ['/', '/production', '/import', '/record', '/recording-studio',
  '/cast', '/settings', '/history', '/editor', '/characters', '/scenes', '/voice-config', '/join', '/cast-setup'];

void main() {
  for (final r in routes) {
    testWidgets('render $r', (t) async {
      final script = demoScript();
      for (final e in sizes.entries) {
        final ux = await pumpApp(t, size: e.value.$1, scale: e.value.$2,
            production: prod(code: 'ABC234'), script: script, character: 'HAMLET');
        ux.container.read(selectedSceneProvider.notifier).state = script.scenes.first;
        ux.container.read(recordingCharacterProvider.notifier).state = 'HAMLET';
        if (r == '/') {
          for (var i = 0; i < 4; i++) {
            await ux.container.read(productionsProvider.notifier).add(prod(id: 'x$i', title: ['Hamlet','Pride and Prejudice','The Importance of Being Earnest','Macbeth'][i]));
          }
        } else {
          ux.router.push(r);
        }
        await ux.settle(8);
        await ux.shot('${r == '/' ? 'home' : r.substring(1)}_${e.key}');
        await done(ux);
        final errs = ux.errors.toSet().map((s) => s.length > 150 ? s.substring(0, 150) : s).toList();
        debugPrint('RENDER $r ${e.key}: ${errs.isEmpty ? 'ok' : errs.join(' || ')}');
      }
    }, timeout: const Timeout(Duration(seconds: 90)));
  }
}
