import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/services/account_deletion_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, StorageException, SupabaseClient;

/// A server shaped like the account_deletion migration: deleting commits
/// first and hands back the stored recordings; a name leaves the list only
/// when the object is really gone.
class _FakeServer implements AccountDeletionBackend {
  _FakeServer({Iterable<String> stored = const [], this.signedIn = true})
    : stored = {...stored};

  /// Objects in storage that belong to the account.
  final Set<String> stored;
  final bool signedIn;
  final calls = <String>[];
  bool accountExists_ = true;

  /// The server's post-deletion list.
  final listed = <String>{};

  /// Names the Storage API silently declines to remove.
  final stuck = <String>{};

  /// Recordings committed while the account was being deleted.
  final lateArrivals = <String>{};

  /// Thrown instead of deleting (the transaction never runs).
  final refuseDelete = <Object>[];

  /// Thrown AFTER deleting — the response was lost on the way back.
  final loseResponse = <Object>[];

  Object? removeError;
  Object? confirmError;
  Object? ownedError;
  Object? probeError;

  @override
  String? get userId => signedIn ? 'user-1' : null;

  @override
  Future<List<OwnedProduction>> ownedProductions() async {
    calls.add('owned');
    if (ownedError != null) throw ownedError!;
    return const [OwnedProduction(id: 'p1', title: 'Hamlet')];
  }

  @override
  Future<List<String>> deleteAccount() async {
    calls.add('delete');
    if (refuseDelete.isNotEmpty) throw refuseDelete.removeAt(0);
    if (accountExists_) {
      accountExists_ = false;
      listed.addAll(stored);
    }
    if (loseResponse.isNotEmpty) throw loseResponse.removeAt(0);
    return listed.toList()..sort();
  }

  @override
  Future<void> removeObjects(List<String> names) async {
    calls.add('remove:${names.length}');
    if (removeError != null) throw removeError!;
    stored.removeWhere((name) => names.contains(name) && !stuck.contains(name));
  }

  @override
  Future<List<String>> confirmRemoved() async {
    calls.add('confirm');
    if (confirmError != null) throw confirmError!;
    // As complete_account_deletion does: list what landed too late for the
    // first list, then forget what is really gone.
    stored.addAll(lateArrivals);
    listed.addAll(lateArrivals);
    lateArrivals.clear();
    listed.removeWhere((name) => !stored.contains(name));
    return listed.toList()..sort();
  }

  @override
  Future<bool?> accountExists() async {
    calls.add('probe');
    if (probeError != null) throw probeError!;
    return accountExists_;
  }
}

/// Wraps a server so one call can be made to fail before it runs.
class _Intercept implements AccountDeletionBackend {
  _Intercept(this._inner, {required this.onDelete});

  final _FakeServer _inner;
  final void Function() onDelete;

  @override
  String? get userId => _inner.userId;
  @override
  Future<List<String>> deleteAccount() async {
    onDelete();
    return _inner.deleteAccount();
  }

  @override
  Future<bool?> accountExists() => _inner.accountExists();
  @override
  Future<List<String>> confirmRemoved() => _inner.confirmRemoved();
  @override
  Future<List<OwnedProduction>> ownedProductions() => _inner.ownedProductions();
  @override
  Future<void> removeObjects(List<String> names) => _inner.removeObjects(names);
}

AccountDeletionService _service(AccountDeletionBackend backend) =>
    AccountDeletionService.forTesting(backend);

Matcher _fails(AccountDeletionFailure failure, {String? detail}) {
  var matcher = isA<AccountDeletionException>().having(
    (e) => e.failure,
    'failure',
    failure,
  );
  if (detail != null) {
    matcher = matcher.having((e) => e.detail, 'detail', detail);
  }
  return throwsA(matcher);
}

void main() {
  group('deleteAccount', () {
    test('deletes the account first, then removes its recordings', () async {
      final server = _FakeServer(stored: ['p1/a/1.m4a', 'p1/b/2.m4a']);

      final result = await _service(server).deleteAccount();

      expect(server.calls, ['delete', 'remove:2', 'confirm']);
      expect(server.accountExists_, isFalse);
      expect(server.stored, isEmpty);
      expect(server.listed, isEmpty);
      expect(result.recordingsPending, 0);
    });

    test(
      'an account with no recordings still asks once for latecomers',
      () async {
        final server = _FakeServer();

        final result = await _service(server).deleteAccount();

        expect(server.calls, ['delete', 'confirm']);
        expect(result.recordingsPending, 0);
      },
    );

    test('a recording uploaded in the instant of deletion is picked up by '
        'the confirmation and removed', () async {
      final server = _FakeServer();
      // Not there when the account was deleted, so not on the first list;
      // the server adds it when asked to confirm.
      server.lateArrivals.add('p1/castmate/late.m4a');

      final result = await _service(server).deleteAccount();

      expect(server.calls, ['delete', 'confirm', 'remove:1', 'confirm']);
      expect(server.stored, isEmpty);
      expect(result.recordingsPending, 0);
    });

    test('removes recordings in batches', () async {
      final server = _FakeServer(
        stored: [for (var i = 0; i < 250; i++) 'p1/a/$i.m4a'],
      );

      final result = await _service(server).deleteAccount();

      expect(server.calls, [
        'delete',
        'remove:100',
        'remove:100',
        'remove:50',
        'confirm',
      ]);
      expect(result.recordingsPending, 0);
    });

    group('when the server says no', () {
      for (final code in ['PGRST202', '23503', '42501', 'P0001']) {
        test('$code: nothing was deleted, and nothing is removed', () async {
          final server = _FakeServer(stored: ['p1/a/1.m4a'])
            ..refuseDelete.add(PostgrestException(message: 'no', code: code));

          await expectLater(
            _service(server).deleteAccount(),
            _fails(AccountDeletionFailure.rejected, detail: code),
          );

          // The claim the message makes ("Nothing was deleted").
          expect(server.accountExists_, isTrue);
          expect(server.stored, {'p1/a/1.m4a'});
          expect(server.calls, ['delete']);
        });
      }
    });

    group('when the server does not answer', () {
      test(
        'a lost response is not a failure: the repeat confirms it',
        () async {
          final server = _FakeServer(stored: ['p1/a/1.m4a'])
            ..loseResponse.add(const SocketException('reset'));

          final result = await _service(server).deleteAccount();

          expect(server.calls, ['delete', 'delete', 'remove:1', 'confirm']);
          expect(server.accountExists_, isFalse);
          expect(result.recordingsPending, 0);
        },
      );

      test('an unreadable success is repeated, not taken as failure', () async {
        final server = _FakeServer()..loseResponse.add(StateError('bad body'));

        await _service(server).deleteAccount();

        expect(server.calls, ['delete', 'delete', 'confirm']);
        expect(server.accountExists_, isFalse);
      });

      for (final code in [
        '503',
        '502',
        '57014',
        '40P01',
        '57P01',
        'PGRST002',
      ]) {
        test('$code is sent again', () async {
          final server = _FakeServer()
            ..refuseDelete.add(PostgrestException(message: 'x', code: code));

          await _service(server).deleteAccount();

          expect(server.calls, ['delete', 'delete', 'confirm']);
          expect(server.accountExists_, isFalse);
        });
      }

      test(
        'gives up as "unconfirmed", never as "nothing was deleted"',
        () async {
          final server = _FakeServer(stored: ['p1/a/1.m4a']);
          for (var i = 0; i < AccountDeletionService.maxDeleteAttempts; i++) {
            server.refuseDelete.add(TimeoutException('slow'));
          }

          Object? thrown;
          try {
            await _service(server).deleteAccount();
          } catch (e) {
            thrown = e;
          }

          expect(thrown, isA<AccountDeletionException>());
          final failure = thrown! as AccountDeletionException;
          expect(failure.failure, AccountDeletionFailure.unconfirmed);
          expect(failure.userMessage, isNot(contains('Nothing was deleted')));
          expect(failure.userMessage, contains('trying again is safe'));
          expect(server.calls, [
            ...List.filled(AccountDeletionService.maxDeleteAttempts, 'delete'),
            // It asked before giving up.
            'probe',
          ]);
          // No recording is touched before the account is confirmed gone.
          expect(server.stored, {'p1/a/1.m4a'});
        },
      );

      test('every response lost: asks the server, finds the account gone, '
          'and finishes the job', () async {
        final server = _FakeServer(stored: ['p1/a/1.m4a']);
        for (var i = 0; i < AccountDeletionService.maxDeleteAttempts; i++) {
          server.loseResponse.add(const SocketException('reset'));
        }

        final result = await _service(server).deleteAccount();

        expect(server.accountExists_, isFalse);
        expect(result.recordingsPending, 0);
        expect(server.stored, isEmpty);
        expect(
          server.calls,
          containsAllInOrder(['probe', 'confirm', 'remove:1']),
        );
      });

      test('a refusal AFTER an unanswered attempt is not "nothing was '
          'deleted": the first attempt may have done it', () async {
        // Attempt 1 deletes the account; its answer is lost. Attempt 2 is
        // refused: the server no longer knows the token's user.
        final server = _FakeServer(stored: ['p1/a/1.m4a'])
          ..loseResponse.add(const SocketException('reset'));
        var deletes = 0;
        final guarded = _Intercept(
          server,
          onDelete: () {
            if (++deletes == 2) {
              throw const PostgrestException(message: 'denied', code: '42501');
            }
          },
        );

        final result = await _service(guarded).deleteAccount();

        expect(server.accountExists_, isFalse);
        expect(result.recordingsPending, 0);
        expect(
          server.calls,
          containsAllInOrder(['delete', 'probe', 'confirm']),
        );
      });

      test('a refusal after an unanswered attempt, with the account still '
          'there, is "unconfirmed": a late request could yet land', () async {
        final server = _FakeServer()
          ..refuseDelete.add(TimeoutException('slow'))
          ..refuseDelete.add(
            const PostgrestException(message: 'no', code: '23503'),
          );

        await expectLater(
          _service(server).deleteAccount(),
          _fails(AccountDeletionFailure.unconfirmed, detail: '23503'),
        );
        expect(server.accountExists_, isTrue);
      });

      test(
        'when the server cannot even be asked, it stays unconfirmed',
        () async {
          final server = _FakeServer()
            ..probeError = const SocketException('offline');
          for (var i = 0; i < AccountDeletionService.maxDeleteAttempts; i++) {
            server.loseResponse.add(const SocketException('reset'));
          }

          await expectLater(
            _service(server).deleteAccount(),
            _fails(AccountDeletionFailure.unconfirmed),
          );
        },
      );
    });

    group('once the account is gone, recordings that will not go', () {
      test('are reported, not thrown', () async {
        final server = _FakeServer(stored: ['p1/a/1.m4a', 'p1/a/2.m4a'])
          ..stuck.add('p1/a/2.m4a');

        final result = await _service(server).deleteAccount();

        expect(result.recordingsPending, 1);
        expect(server.accountExists_, isFalse);
        // Still on the server's list for someone to remove.
        expect(server.listed, {'p1/a/2.m4a'});
        expect(
          server.calls.where((call) => call == 'confirm').length,
          AccountDeletionService.maxRemovalPasses,
        );
      });

      test('a storage error leaves them listed', () async {
        final server = _FakeServer(stored: ['p1/a/1.m4a'])
          ..removeError = const StorageException('denied', statusCode: '403');

        final result = await _service(server).deleteAccount();

        expect(result.recordingsPending, 1);
        expect(server.listed, {'p1/a/1.m4a'});
      });

      test('an unanswered confirmation counts them as pending', () async {
        final server = _FakeServer(stored: ['p1/a/1.m4a', 'p1/a/2.m4a'])
          ..confirmError = const SocketException('offline');

        final result = await _service(server).deleteAccount();

        expect(result.recordingsPending, 2);
      });
    });

    test('signed out: nothing is attempted', () async {
      final server = _FakeServer(signedIn: false);

      await expectLater(
        _service(server).deleteAccount(),
        _fails(AccountDeletionFailure.notSignedIn),
      );
      expect(server.calls, isEmpty);
    });
  });

  group('after an interrupted deletion', () {
    test('accountExists reports what the server says', () async {
      final server = _FakeServer();
      expect(await _service(server).accountExists(), isTrue);
      server.accountExists_ = false;
      expect(await _service(server).accountExists(), isFalse);
    });

    test('accountExists is unknown when the server cannot be asked', () async {
      final server = _FakeServer()
        ..probeError = const SocketException('offline');
      expect(await _service(server).accountExists(), isNull);
      expect(
        await _service(_FakeServer(signedIn: false)).accountExists(),
        isNull,
      );
    });

    test('removeRemainingRecordings drains the list without deleting '
        'anything else', () async {
      final server = _FakeServer(stored: ['p1/a/1.m4a'])
        ..accountExists_ = false
        ..listed.add('p1/a/1.m4a');

      final result = await _service(server).removeRemainingRecordings();

      expect(server.calls, ['confirm', 'remove:1', 'confirm']);
      expect(result.recordingsPending, 0);
    });

    test('removeRemainingRecordings never sends the delete request', () async {
      final server = _FakeServer(stored: ['p1/a/1.m4a']);

      await _service(server).removeRemainingRecordings();

      expect(server.calls, isNot(contains('delete')));
      expect(server.accountExists_, isTrue);
    });
  });

  group('ownedProductions', () {
    test('lists what the server says the user organizes', () async {
      final owned = await _service(_FakeServer()).ownedProductions();
      expect(owned.single.title, 'Hamlet');
    });

    test('a failed lookup is an error, not an empty list', () async {
      final server = _FakeServer()
        ..ownedError = const SocketException('offline');
      await expectLater(
        _service(server).ownedProductions(),
        _fails(AccountDeletionFailure.unconfirmed),
      );
    });

    test('signed out is an error', () async {
      await expectLater(
        _service(_FakeServer(signedIn: false)).ownedProductions(),
        _fails(AccountDeletionFailure.notSignedIn),
      );
    });
  });

  test('every failure has something to tell the user', () {
    for (final failure in AccountDeletionFailure.values) {
      expect(AccountDeletionException(failure).userMessage, isNotEmpty);
    }
  });

  // The real Supabase-backed operations, over a mock HTTP client: function
  // names, response shapes and error mapping.
  group('wire contract', () {
    late List<http.Request> requests;

    AccountDeletionService wired(
      Future<http.Response> Function(http.Request request) handler,
    ) {
      requests = [];
      final client = SupabaseClient(
        'http://127.0.0.1:54321',
        'local-test-key',
        httpClient: MockClient((request) async {
          requests.add(request);
          final response = await handler(request);
          return http.Response.bytes(
            response.bodyBytes,
            response.statusCode,
            headers: response.headers,
            request: request,
          );
        }),
      );
      return AccountDeletionService.forClient(client, userId: 'user-1');
    }

    http.Response json(Object? body, {int statusCode = 200}) => http.Response(
      jsonEncode(body),
      statusCode,
      headers: {'content-type': 'application/json'},
    );

    test('deletes, removes the listed objects, then confirms', () async {
      final service = wired((request) async {
        final path = request.url.path;
        if (path.endsWith('/rpc/delete_my_account')) {
          return json({
            'deleted': true,
            'objects': ['p1/a/1.m4a', 'p1/b/2.m4a'],
          });
        }
        if (path.endsWith('/storage/v1/object/recordings')) {
          return json([]);
        }
        if (path.endsWith('/rpc/complete_account_deletion')) {
          return json({'remaining': <String>[]});
        }
        return json({'message': 'unexpected $path'}, statusCode: 500);
      });

      final result = await service.deleteAccount();

      expect(result.recordingsPending, 0);
      expect(
        [for (final r in requests) '${r.method} ${r.url.path}'],
        [
          'POST /rest/v1/rpc/delete_my_account',
          'DELETE /storage/v1/object/recordings',
          'POST /rest/v1/rpc/complete_account_deletion',
        ],
      );
      expect(jsonDecode(requests[1].body), {
        'prefixes': ['p1/a/1.m4a', 'p1/b/2.m4a'],
      });
    });

    test('a missing function is a refusal with nothing deleted', () async {
      final service = wired(
        (request) async => json({
          'code': 'PGRST202',
          'message': 'Could not find the function public.delete_my_account',
        }, statusCode: 404),
      );

      await expectLater(
        service.deleteAccount(),
        _fails(AccountDeletionFailure.rejected, detail: 'PGRST202'),
      );
      expect(requests, hasLength(1));
    });

    test('a foreign-key rollback is a refusal', () async {
      final service = wired(
        (request) async => json({
          'code': '23503',
          'message': 'violates foreign key constraint',
        }, statusCode: 409),
      );

      await expectLater(
        service.deleteAccount(),
        _fails(AccountDeletionFailure.rejected, detail: '23503'),
      );
    });

    test('a success without "deleted": true is not believed', () async {
      final service = wired((request) async => json({'objects': <String>[]}));

      await expectLater(
        service.deleteAccount(),
        _fails(AccountDeletionFailure.unconfirmed),
      );
      expect(
        requests.where((r) => r.url.path.endsWith('/rpc/delete_my_account')),
        hasLength(AccountDeletionService.maxDeleteAttempts),
      );
    });

    test('names the server still lists are reported as pending', () async {
      final service = wired((request) async {
        final path = request.url.path;
        if (path.endsWith('/rpc/delete_my_account')) {
          return json({
            'deleted': true,
            'objects': ['p1/a/1.m4a'],
          });
        }
        if (path.endsWith('/rpc/complete_account_deletion')) {
          return json({
            'remaining': ['p1/a/1.m4a'],
          });
        }
        return json([]);
      });

      final result = await service.deleteAccount();

      expect(result.recordingsPending, 1);
    });

    test('owned productions are asked for by organizer', () async {
      final service = wired(
        (request) async => json([
          {'id': 'p1', 'title': 'Hamlet'},
        ]),
      );

      final owned = await service.ownedProductions();

      expect(owned.single.id, 'p1');
      expect(requests.single.url.path, '/rest/v1/productions');
      expect(requests.single.url.queryParameters['organizer_id'], 'eq.user-1');
    });
  });
}
