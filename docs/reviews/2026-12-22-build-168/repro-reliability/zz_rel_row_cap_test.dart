// R1: Supabase returns at most `max_rows` (1000) rows per request, and the app
// never pages. Runs the real SupabaseService against a real PostgREST 12 with
// db-max-rows = 1000 (supabase/config.toml) in front of a Postgres that has
// all migrations applied.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'dart:io';

class _Rewrite extends http.BaseClient {
  final _inner = http.Client();
  final String jwt;
  _Rewrite(this.jwt);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) async {
    final src = r as http.Request;
    final out = http.Request(src.method,
        src.url.replace(path: src.url.path.replaceFirst('/rest/v1', '')))
      ..headers.addAll(src.headers)
      ..headers['Authorization'] = 'Bearer $jwt'
      ..bodyBytes = src.bodyBytes;
    return _inner.send(out);
  }
}

String _jwt(String sub) {
  String b(Object o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  final h = '${b({'alg': 'HS256', 'typ': 'JWT'})}.${b({'role': 'authenticated', 'sub': sub})}';
  final s = Hmac(sha256, utf8.encode('reallyreallyreallyreallyverysafe')).convert(utf8.encode(h));
  return '$h.${base64Url.encode(s.bytes).replaceAll('=', '')}';
}

String _id(int i) => 'bbbbbbbb-0000-4000-8000-${i.toString().padLeft(12, '0')}';

void main() {
  test('a 1,400-line script comes back as 1,000 lines, and re-pushing it '
      'deletes the other 400 from the cloud', () async {
    HttpOverrides.global = null;
    const user = '00000000-0000-4000-8000-0000000000aa';
    final production = _id(900000 + DateTime.now().second * 1000 + DateTime.now().millisecond);
    final service = SupabaseService.forTesting(SupabaseClient(
        'http://127.0.0.1:3543', 'anon', httpClient: _Rewrite(_jwt(user))));
    final prefix = production.substring(production.length - 6);
    String lid(int i) => 'cccccccc-0000-4000-8000-$prefix${i.toString().padLeft(6, '0')}';
    await service.createProduction(title: 'Long play', id: production, joinCode: prefix);
    await service.saveScript(productionId: production, scenes: const [], lines: [
      for (var i = 0; i < 1400; i++)
        {'id': lid(i), 'production_id': production, 'order_index': i, 'line_number': i, 'line_text': 'line $i'},
    ]);

    final fetched = await service.fetchScriptLines(production);
    print('pushed 1400 lines, fetched ${fetched.length}');

    // What the organizer's new phone does: adopt that copy, fix one typo, save.
    final result = await service.saveScript(
        productionId: production, scenes: const [], lines: fetched);
    final row = await service.client.from('productions').select('script_line_count').eq('id', production).single();
    print('cloud line count after a one-line edit from that device: ${row['script_line_count']} ($result)');
    expect(fetched, hasLength(1400));
  });
}
