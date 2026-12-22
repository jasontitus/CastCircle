import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _production = '11111111-1111-4111-8111-111111111111';
const _lineId = '22222222-2222-4222-8222-222222222222';
const _user = '55555555-5555-4555-8555-555555555555';

/// Answers like PostgREST: tables with a row limit and an exact count, and
/// functions that may not exist.
class _FakeRest {
  /// `max_rows` of the server.
  int maxRows = 1000;
  final Map<String, List<Map<String, dynamic>>> tables = {};
  final Map<String, Object? Function(Map<String, dynamic> params)> functions =
      {};
  final List<(String, Map<String, dynamic>)> calls = [];
  final List<String> queries = [];

  /// Runs after every table response.
  void Function(String table)? afterRead;

  late final SupabaseClient client = SupabaseClient(
    'http://127.0.0.1:54321',
    'local-test-key',
    httpClient: MockClient((request) async {
      final response = _answer(request);
      return http.Response.bytes(
        response.bodyBytes,
        response.statusCode,
        headers: response.headers,
        request: request,
      );
    }),
  );

  late final service = SupabaseService.forTesting(client);

  Future<void> signIn() => client.auth.recoverSession(
    jsonEncode({
      'access_token': [
        for (final part in [
          {'alg': 'none', 'typ': 'JWT'},
          {'sub': _user, 'exp': 4102444800},
        ])
          base64Url.encode(utf8.encode(jsonEncode(part))).replaceAll('=', ''),
        'signature',
      ].join('.'),
      'token_type': 'bearer',
      'expires_in': 1000000,
      'refresh_token': 'refresh',
      'user': {
        'id': _user,
        'aud': 'authenticated',
        'app_metadata': <String, dynamic>{},
        'user_metadata': <String, dynamic>{},
        'created_at': '2026-01-01T00:00:00Z',
      },
    }),
  );

  http.Response _answer(http.Request request) {
    final path = request.url.path;
    if (path.startsWith('/storage/')) {
      return _json(request.method == 'DELETE' ? [] : {'Key': path, 'Id': 'x'});
    }
    final name = path.split('/').last;
    if (path.contains('/rpc/')) {
      final body = request.body.isEmpty ? null : jsonDecode(request.body);
      final params = Map<String, dynamic>.from(body as Map? ?? const {});
      calls.add((name, params));
      final function = functions[name];
      if (function == null) return _missing(name);
      final result = function(params);
      return result is http.Response ? result : _json(result);
    }
    queries.add(request.url.query);
    final rows = tables[name] ?? const [];
    final offset = int.parse(request.url.queryParameters['offset'] ?? '0');
    final limit = int.parse(request.url.queryParameters['limit'] ?? '$maxRows');
    if (offset > 0 && offset >= rows.length) {
      return _json({
        'code': 'PGRST103',
        'message': 'Requested range not satisfiable',
        'details': null,
        'hint': null,
      }, statusCode: 416);
    }
    final page = rows.skip(offset).take(min(limit, maxRows)).toList();
    final response = _json(
      page,
      headers: {
        'content-range': page.isEmpty
            ? '*/${rows.length}'
            : '$offset-${offset + page.length - 1}/${rows.length}',
      },
    );
    afterRead?.call(name);
    return response;
  }
}

http.Response _missing(String name) => _json({
  'code': 'PGRST202',
  'message': 'Could not find the function public.$name in the schema cache',
  'details': null,
  'hint': null,
}, statusCode: 404);

http.Response _raise(String code, String message, [String? detail]) => _json({
  'code': code,
  'message': message,
  'details': detail,
  'hint': null,
}, statusCode: 400);

http.Response _json(
  Object? body, {
  int statusCode = 200,
  Map<String, String> headers = const {},
}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  statusCode,
  headers: {'content-type': 'application/json; charset=utf-8', ...headers},
);

Map<String, dynamic> _line(int i) => {
  'id': 'line-$i',
  'production_id': _production,
  'order_index': i,
  'line_number': i,
  'character': 'A',
  'line_text': 'line $i',
  'line_type': 'dialogue',
};

void main() {
  late _FakeRest rest;
  setUp(() => rest = _FakeRest());

  void script(int lines, {String? revision = 'r1', int? count}) {
    rest.tables['script_lines'] = [for (var i = 0; i < lines; i++) _line(i)];
    rest.tables['productions'] = [
      {
        'id': _production,
        'script_revision': revision,
        'script_line_count': count ?? lines,
      },
    ];
  }

  group('reading a script', () {
    // Both a page smaller than the server's limit and the reverse.
    for (final maxRows in [1000, 200]) {
      test('gets all of a long one, $maxRows rows at a time', () async {
        rest.maxRows = maxRows;
        script(1400);
        final result = await rest.service.fetchScript(_production);
        expect(result.lines, hasLength(1400));
        expect(result.lines.last.text, 'line 1399');
        expect(result.revision, 'r1');
      });
    }

    test('refuses fewer lines than the server counts', () async {
      script(1000, count: 1400);
      await expectLater(
        rest.service.fetchScript(_production),
        throwsA(isA<IncompleteReadException>()),
      );
    });

    test('refuses a line that arrives twice in place of another', () async {
      script(1400);
      // The lines moved by one between the two pages.
      rest.tables['script_lines']![1000] = _line(999);
      await expectLater(
        rest.service.fetchScript(_production),
        throwsA(isA<IncompleteReadException>()),
      );
    });

    test('does not trust the count of a script without a revision', () async {
      script(3, revision: null, count: 0);
      final result = await rest.service.fetchScript(_production);
      expect(result.lines, hasLength(3));
      expect(result.revision, isNull);
    });

    test('starts again when somebody saves in between', () async {
      script(1400);
      var saved = false;
      rest.afterRead = (table) {
        if (table != 'script_lines' || saved) return;
        saved = true;
        script(600, revision: 'r2');
      };
      final result = await rest.service.fetchScript(_production);
      expect(result.lines, hasLength(600));
      expect(result.revision, 'r2');
    });

    test('never returns a mix when it keeps changing', () async {
      script(10);
      var revision = 1;
      rest.afterRead = (table) {
        if (table == 'script_lines') script(10, revision: 'r${++revision}');
      };
      await expectLater(
        rest.service.fetchScript(_production),
        throwsA(isA<IncompleteReadException>()),
      );
    });

    test('nothing shared yet is an empty script', () async {
      script(0, revision: null);
      expect((await rest.service.fetchScript(_production)).lines, isEmpty);
    });
  });

  test(
    'recordings and progress are read completely, in a fixed order',
    () async {
      rest.tables['recordings'] = [
        for (var i = 0; i < 2300; i++)
          {'line_id': 'line-$i', 'user_id': _user, 'audio_url': 'u'},
      ];
      expect(await rest.service.fetchRecordings(_production), hasLength(2300));
      expect(
        await rest.service.fetchRecordingProgress(_production),
        hasLength(2300),
      );
      expect(
        rest.queries,
        everyElement(contains('order=line_id.asc.nullslast%2Cuser_id.asc')),
      );
    },
  );

  test('a person with two parts sees the production once', () async {
    await rest.signIn();
    rest.tables['cast_members'] = [
      {'production_id': _production},
      {'production_id': _production},
    ];
    rest.tables['productions'] = [
      {'id': _production, 'title': 'Hamlet'},
    ];
    await rest.service.fetchMyProductions();
    final query = Uri.decodeQueryComponent(rest.queries.last);
    expect(_production.allMatches(query), hasLength(1));
  });

  group('saving a script', () {
    const committed = {'revision': 'r2', 'line_count': 1, 'scene_count': 0};

    Future<String> save({
      String? base = 'r1',
      List<String> remove = const [],
    }) => rest.service.saveScript(
      productionId: _production,
      lines: [_line(0)],
      scenes: const [],
      baseRevision: base,
      removeRecorded: remove,
    );

    Future<String> saveChanges() => rest.service.saveScriptChanges(
      productionId: _production,
      baseRevision: 'r1',
      upserts: [_line(0)],
      deletedIds: ['line-9'],
      scenes: const [],
      lineCount: 1,
    );

    test('sends the revision it is based on', () async {
      rest.functions['replace_script'] = (_) => committed;
      expect(await save(), 'r2');
      expect(rest.calls.single.$2['p_base_revision'], 'r1');
    });

    test('changes only', () async {
      rest.functions['save_script_changes'] = (_) => committed;
      expect(await saveChanges(), 'r2');
      final params = rest.calls.single.$2;
      expect(params['p_base_revision'], 'r1');
      expect(params['p_upserts'], hasLength(1));
      expect(params['p_deleted_ids'], ['line-9']);
      expect(params['p_line_count'], 1);
    });

    test('a newer cloud version is a conflict', () async {
      final raise = _raise('CC001', 'Script changed elsewhere', '');
      rest.functions['replace_script'] = (_) => raise;
      rest.functions['save_script_changes'] = (_) => raise;
      await expectLater(save(), throwsA(isA<ScriptConflictException>()));
      await expectLater(saveChanges(), throwsA(isA<ScriptConflictException>()));
    });

    test('recorded lines come with their text and people', () async {
      rest.functions['replace_script'] = (_) => _raise(
        'CC002',
        'Recorded script lines cannot be removed',
        jsonEncode([
          {
            'line_id': 'line-7',
            'character': 'ÉMILE',
            'line_text': 'Adieu',
            'recorded_by': ['Ann', 'Bo'],
          },
        ]),
      );
      final error = await save().then<Object>((r) => r, onError: (e) => e);
      final line = (error as RecordedLinesException).lines.single;
      expect(line.lineId, 'line-7');
      expect(line.character, 'ÉMILE');
      expect(line.recordedBy, ['Ann', 'Bo']);
    });

    test('names the recorded lines to remove', () async {
      rest.functions['replace_script'] = (_) => committed;
      await save(remove: ['line-7']);
      expect(rest.calls.single.$2['p_remove_recorded'], ['line-7']);
    });

    test('changes that do not add up ask for the whole script', () async {
      rest.functions['save_script_changes'] = (_) =>
          _raise('CC003', 'Script changes do not add up');
      await expectLater(
        saveChanges(),
        throwsA(isA<ScriptChangesRejectedException>()),
      );
    });

    group('on a server without the new functions', () {
      setUp(() {
        rest.functions['replace_script'] = (params) =>
            params.containsKey('p_base_revision')
            ? _missing('replace_script')
            : committed;
      });

      test('falls back to the old call and remembers it', () async {
        script(1);
        expect(await save(), 'r2');
        expect(await save(), 'r2');
        expect(
          [for (final call in rest.calls) call.$2.length],
          [5, 3, 3],
          reason: 'the new call is tried once',
        );
        expect(rest.service.canRemoveRecordedLines, isFalse);
      });

      test('still notices that somebody else saved', () async {
        script(1, revision: 'r7');
        await expectLater(save(), throwsA(isA<ScriptConflictException>()));
      });

      test('reports that changes cannot be sent on their own', () async {
        for (var i = 0; i < 2; i++) {
          await expectLater(
            saveChanges(),
            throwsA(isA<ServerTooOldException>()),
          );
        }
        expect(rest.calls, hasLength(1));
      });

      test('recognizes the old message about recorded lines', () async {
        rest.functions['replace_script'] = (_) =>
            _raise('23503', 'Recorded script lines cannot be removed');
        await expectLater(
          save(base: null),
          throwsA(isA<RecordedLinesException>()),
        );
      });
    });
  });

  group('account deletion', () {
    test('lists the productions that go with it', () async {
      rest.functions['account_deletion_impact'] = (_) => [
        {'production_id': _production, 'title': 'Hamlet', 'cast_count': 7},
      ];
      final impact = await rest.service.fetchAccountDeletionImpact();
      expect(impact.single.title, 'Hamlet');
      expect(impact.single.castCount, 7);
    });

    test('removes files first and repeats until the server agrees', () async {
      await rest.signIn();
      final files = [
        {'id': 'c1', 'object_name': '$_production/a.m4a'},
        {'id': 'c2', 'object_name': '$_production/b.m4a'},
      ];
      rest.functions['prepare_account_deletion'] = (_) => [...files];
      var refused = 0;
      rest.functions['complete_recording_cleanup'] = (params) {
        if (params['p_cleanup_id'] == 'c1' && refused++ == 0) return false;
        files.removeWhere((file) => file['id'] == params['p_cleanup_id']);
        return true;
      };
      rest.functions['delete_account'] = (_) => files.isEmpty;

      await rest.service.deleteAccount();
      expect(files, isEmpty);
      expect(
        rest.calls.where((call) => call.$1 == 'delete_account'),
        hasLength(2),
      );
    });

    test('says so when files remain', () async {
      await rest.signIn();
      rest.functions['prepare_account_deletion'] = (_) => [];
      rest.functions['delete_account'] = (_) => false;
      await expectLater(
        rest.service.deleteAccount(),
        throwsA(isA<AccountDeletionIncompleteException>()),
      );
    });

    test('touches nothing on a server that cannot do it', () async {
      await rest.signIn();
      await expectLater(
        rest.service.deleteAccount(),
        throwsA(isA<ServerTooOldException>()),
      );
      expect(rest.calls.map((call) => call.$1), ['prepare_account_deletion']);
    });
  });

  group('deleting a production', () {
    Future<bool> deleteWithReply(Object? reply) async {
      await rest.signIn();
      rest.functions['delete_production'] = (_) => reply;
      rest.functions['claim_recording_cleanup'] = (_) => [];
      return rest.service.deleteProductionEverywhere(_production);
    }

    test('one that is already gone can be removed here too', () async {
      expect(await deleteWithReply({'deleted': false}), isFalse);
      // Servers before the migration of December 2026 answer null.
      expect(await deleteWithReply({'deleted': null}), isFalse);
    });

    test('an answer that says nothing is an error', () async {
      await expectLater(deleteWithReply({}), throwsStateError);
    });
  });

  group('recording objects', () {
    const bucket =
        'http://127.0.0.1:54321/storage/v1/object/public/recordings/';

    test('new keys do not depend on the name of the part', () async {
      await rest.signIn();
      for (final name in ['ÉMILE', 'O’BRIEN', 'GUARD #2', 'WHO?', 'A/B', '']) {
        final url = await rest.service.uploadRecordingBytes(
          productionId: _production,
          characterName: name,
          lineId: _lineId,
          bytes: Uint8List(3),
        );
        final key = SupabaseService.objectPathFromUrl(url)!;
        expect(key, startsWith('$_production/lines/$_lineId/'));
        expect(key, matches(RegExp(r'^[A-Za-z0-9/_.-]+$')));
      }
    });

    test('older keys are found again', () {
      for (final (url, key) in [
        ('p/HAMLET/l1/x.m4a', 'p/HAMLET/l1/x.m4a'),
        ('p/LADY%20MACBETH/l1/x.m4a', 'p/LADY MACBETH/l1/x.m4a'),
        ('p/WHO?/l1/x.m4a', 'p/WHO?/l1/x.m4a'),
        ('p/WHO%3F/l1/x.m4a?token=1', 'p/WHO?/l1/x.m4a'),
        ('p/50% OFF/l1/x.m4a', 'p/50% OFF/l1/x.m4a'),
        ('p/GUARD #2/l1/x.m4a', 'p/GUARD #2/l1/x.m4a'),
      ]) {
        expect(SupabaseService.objectPathFromUrl('$bucket$url'), key);
      }
      expect(SupabaseService.objectPathFromUrl('https://x/other.m4a'), isNull);
    });

    test('a take older than the one in the cloud is reported', () async {
      rest.functions['save_recording_metadata'] = (_) => {
        'saved': false,
        'superseded': true,
      };
      rest.functions['claim_recording_cleanup'] = (_) => [];
      await expectLater(
        rest.service.saveRecordingMetadata(
          productionId: _production,
          lineId: 'line-1',
          userId: _user,
          audioUrl: '${bucket}p/lines/line-1/x.m4a',
          durationMs: 1,
        ),
        throwsA(isA<RecordingSupersededException>()),
      );
    });

    test('a take whose file has been deleted is reported', () async {
      rest.functions['save_recording_metadata'] = (_) => _raise(
        'P0001',
        'Recording URL must identify the caller-owned uploaded object',
      );
      await expectLater(
        rest.service.saveRecordingMetadata(
          productionId: _production,
          lineId: 'line-1',
          userId: _user,
          audioUrl: '${bucket}p/lines/line-1/x.m4a',
          durationMs: 1,
        ),
        throwsA(isA<RecordingFileGoneException>()),
      );
    });
  });
}
