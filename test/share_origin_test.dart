import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// iOS will not present the share sheet without an anchor rectangle, and the
/// refusal is an unhandled platform error: the button just does nothing
/// (field: Debug Log → Share, build 169). Every share call must pass one.
void main() {
  test('every Share call in lib/ passes sharePositionOrigin', () {
    final call = RegExp(r'Share\.(?:share|shareXFiles)\(');
    final offenders = <String>[];
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      for (final match in call.allMatches(source)) {
        // The argument list: from the opening paren to its matching close.
        var depth = 0;
        var end = match.end - 1;
        for (; end < source.length; end++) {
          final c = source[end];
          if (c == '(') depth++;
          if (c == ')' && --depth == 0) break;
        }
        final arguments = source.substring(match.end, end);
        if (!arguments.contains('sharePositionOrigin:')) {
          final line = '\n'.allMatches(source.substring(0, match.start)).length;
          offenders.add('${file.path}:${line + 1}');
        }
      }
    }
    expect(offenders, isEmpty);
  });
}
