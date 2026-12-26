// AOT: dart compile exe test/perf/parser_bench.dart -o /tmp/parser_bench && /tmp/parser_bench <files...>
import 'dart:io';
import 'package:castcircle/data/services/script_parser.dart';
void main(List<String> files) {
  for (final f in files) {
    final parts = f.split(':');
    final mult = parts.length > 1 ? int.parse(parts[1]) : 1;
    final text = File(parts[0]).readAsStringSync() * mult;
    final t = <int>[];
    late int n;
    for (var i = 0; i < 5; i++) {
      final sw = Stopwatch()..start();
      n = ScriptParser().parse(text, title: 'x').lines.length;
      t.add(sw.elapsedMilliseconds);
    }
    t.sort();
    print('${parts[0].split('/').last} x$mult ${text.length} chars, ${'\n'.allMatches(text).length} raw lines -> $n lines: median ${t[2]} ms (min ${t[0]}, max ${t[4]})');
  }
}
