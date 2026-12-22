// Real ProductionRepository + AppDatabase (file-backed, background isolate,
// production pragmas) and real matching services. JIT (flutter test).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/database/app_database.dart' hide ScriptLine;
import 'package:castcircle/data/models/production_models.dart' as m;
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/repositories/production_repository.dart';
import 'package:castcircle/data/services/debug_log_service.dart';
import 'package:castcircle/data/services/script_parser.dart';
import 'package:castcircle/data/services/stt_service.dart';
import 'package:castcircle/data/services/stt_vocabulary_service.dart';
import 'package:castcircle/data/services/voice_config_service.dart';
import 'package:drift/drift.dart' show Value, InsertMode, Variable;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

double med(List<int> us) => (us..sort())[us.length ~/ 2] / 1000.0;

/// Runs [f] n times; returns (median ms, median longest event-loop stall ms).
Future<(double, double)> timed(Future<void> Function(int) f, {int n = 9}) async {
  final t = <int>[], stalls = <int>[];
  for (var i = 0; i < n; i++) {
    var last = 0, worst = 0;
    final sw = Stopwatch()..start();
    final tick = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = sw.elapsedMicroseconds;
      if (now - last > worst) worst = now - last;
      last = now;
    });
    await f(i);
    final e = sw.elapsedMicroseconds;
    if (e - last > worst) worst = e - last;
    tick.cancel();
    t.add(e);
    stalls.add(worst);
  }
  return (med(t), med(stalls));
}

ScriptLinesCompanion comp(String pid, ScriptLine l) => ScriptLinesCompanion(
      id: Value(l.id), productionId: Value(pid), act: Value(l.act),
      scene: Value(l.scene), lineNumber: Value(l.lineNumber),
      orderIndex: Value(l.orderIndex), character: Value(l.character),
      lineText: Value(l.text), lineType: Value(l.lineType.name),
      stageDirection: Value(l.stageDirection), ocrConfidence: Value(l.ocrConfidence),
      sourcePage: Value(l.sourcePage), sourceLineOnPage: Value(l.sourceLineOnPage),
      multiCharacters: Value(l.multiCharacters.join(',')),
    );

void main() {
  test('bench', () async {
    final text = File('sample-scripts/pride_and_prejudice_final.md').readAsStringSync();
    final parsed = ScriptParser().parse(text, title: 'P&P');
    final base = parsed.lines;
    List<ScriptLine> make(int n) => [
          for (var i = 0; i < n; i++)
            base[i % base.length].copyWith(id: const Uuid().v4(), orderIndex: i),
        ];
    final dir = await Directory.systemTemp.createTemp('bench');
    final db = AppDatabase.forTestingFile(File('${dir.path}/a.sqlite'));
    final repo = ProductionRepository(db);
    for (final n in [1200, 4000]) {
      final pid = const Uuid().v4();
      await repo.saveProduction(m.Production(id: pid, title: 't', organizerId: 'x',
          createdAt: DateTime.now(), status: m.ProductionStatus.draft));
      var lines = make(n);
      await repo.saveScriptLines(pid, lines);
      final full = await timed((i) async {
        lines = [...lines]..[i] = lines[i].copyWith(text: 'edited $i');
        await repo.saveScriptLines(pid, lines);
      });
      var saved = lines;
      final incr = await timed((i) async {
        final next = [...lines]..[i + 20] = lines[i + 20].copyWith(text: 'edited $i');
        // Prototype: diff by identity against the last list written.
        final old = {for (final l in saved) l.id: l};
        final changed = [for (final l in next) if (!identical(old.remove(l.id), l)) l];
        await db.transaction(() async {
          for (final id in old.keys) {
            await db.customStatement('DELETE FROM script_lines WHERE id=?', [id]);
          }
          await db.insertScriptLines([for (final l in changed) comp(pid, l)]);
        });
        saved = lines = next;
      });
      final load = await timed((_) => repo.getScriptLines(pid));
      late String js;
      final json = await timed((_) async {
        js = jsonEncode([for (final l in lines) l.toJson()]);
      });
      final maps = await timed((_) async {
        final x = [for (final l in lines) l.toJson()];
        expect(x.length, n);
      });
      print('RESULT $n lines: full save ${full.$1.toStringAsFixed(1)} ms (stall ${full.$2.toStringAsFixed(1)}), '
          'diff save ${incr.$1.toStringAsFixed(1)} ms (stall ${incr.$2.toStringAsFixed(1)}), '
          'load ${load.$1.toStringAsFixed(1)} ms (stall ${load.$2.toStringAsFixed(1)}), '
          'backup JSON ${js.length} bytes encode ${json.$1.toStringAsFixed(1)} ms, toJson maps ${maps.$1.toStringAsFixed(1)} ms');
      // Startup: SharedPreferences.getAll() decode with k such backups.
      for (final k in [1, 5]) {
        final enc = const StandardMessageCodec().encodeMessage(
            {for (var i = 0; i < k; i++) 'flutter.script_backup_$i': js})!;
        final d = await timed((_) async => const StandardMessageCodec().decodeMessage(enc));
        print('RESULT   prefs getAll decode with $k backup(s): ${enc.lengthInBytes} bytes, ${d.$1.toStringAsFixed(1)} ms');
      }
    }
    // Rehearsal-start work and per-partial matching.
    final vocab = SttVocabularyService.instance;
    final v = await timed((_) async => vocab.buildFromScript('p', base));
    final a = await timed((_) async => VoiceConfigService.assignVoicesFromScript(
        lines: base, characters: parsed.characters,
        femaleVoices: const ['af_heart', 'af_bella', 'bf_emma'],
        maleVoices: const ['am_adam', 'bm_george', 'bm_lewis']));
    print('RESULT vocab build ${v.$1.toStringAsFixed(1)} ms, assignVoices ${a.$1.toStringAsFixed(1)} ms');
    final long = base.reduce((x, y) => x.text.length > y.text.length ? x : y).text;
    final words = long.split(' ');
    final t = <int>[];
    for (var r = 0; r < 5; r++) {
      vocab.buildFromScript('p', base);
      for (var k = 1; k <= words.length; k++) {
        final partial = [for (var i = 0; i < k; i++) i % 7 == 3 ? '${words[i]}x' : words[i]].join(' ');
        final sw = Stopwatch()..start();
        final c = vocab.correct(recognized: partial, expectedText: long, productionId: 'p');
        SttService.matchScore(long, c);
        t.add(sw.elapsedMicroseconds);
      }
    }
    t.sort();
    print('RESULT per-partial correct+score, ${words.length}-word speech: median ${t[t.length ~/ 2]} us, p99 ${t[(t.length * .99).floor()]} us, max ${t.last} us');
    // Log call cost on the caller.
    final msg = 'Kokoro: using 1 prefetched chunk future(s) for line 1234 gen=17';
    final sw = Stopwatch()..start();
    for (var i = 0; i < 20000; i++) {
      DebugLogService.redactForSupportLog(msg);
    }
    print('RESULT log redaction ${(sw.elapsedMicroseconds / 20000).toStringAsFixed(1)} us/call');
    final f = File('${dir.path}/log.txt');
    sw.reset();
    for (var i = 0; i < 2000; i++) {
      f.writeAsStringSync('$msg\n', mode: FileMode.append);
    }
    print('RESULT log append ${(sw.elapsedMicroseconds / 2000).toStringAsFixed(1)} us/call');
    await db.close();
  }, timeout: const Timeout(Duration(minutes: 3)));
}
