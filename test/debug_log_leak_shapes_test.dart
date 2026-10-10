import 'package:castcircle/data/services/debug_log_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Message shapes that an adversarial review (2026-10-10) found reaching the
/// diagnostic log a tester can attach to feedback. Each is the real shape of
/// a log line or of an exception the app logs with `$e`.
void main() {
  String redact(String message) => DebugLogService.redactForSupportLog(message);

  test('a recording URL does not carry the character name', () {
    final out = redact(
      'upload ok → https://abc.supabase.co/storage/v1/object/public/'
      'recordings/11111111-1111-4111-8111-111111111111/LADY MACBETH/'
      'line-1/1700000000123.m4a',
    );
    expect(out, isNot(contains('LADY')));
    expect(out, isNot(contains('MACBETH')));
    expect(out, contains('[PATH REDACTED]'));
  });

  test('a file name with an apostrophe and a comma is gone entirely', () {
    final out = redact(
      "FileSystemException: Cannot open file, path = '/private/var/mobile/"
      "Containers/Data/Application/X/tmp/Jane's Hamlet, cut v2.pdf' "
      '(OS Error: No such file or directory, errno = 2)',
    );
    expect(out, isNot(contains('Jane')));
    expect(out, isNot(contains('Hamlet')));
    expect(out, isNot(contains('cut v2')));
    // The part that explains the failure survives.
    expect(out, contains('OS Error: No such file or directory'));
  });

  test('macOS temp paths are covered', () {
    final out = redact('could not read /var/folders/ab/T/Our Town draft.txt');
    expect(out, isNot(contains('Our Town')));
  });

  test('a JSON decode error does not quote a script line', () {
    final out = redact(
      'FormatException: Unexpected character (at character 40)\n'
      '{"character":"HAMLET","text":"To be, or not to be","line_text":"x y"}',
    );
    expect(out, isNot(contains('To be')));
    expect(out, isNot(contains('HAMLET')));
    expect(out, isNot(contains('x y')));
  });

  test('a quoted title or name in any message is removed', () {
    for (final message in [
      'Gender update failed for "LADY MACBETH"',
      '_submitProduction: local persistence failed for "Our Town — Spring"',
      'Could not snapshot "Ghost of Hamlet\'s Father" before deletion',
      'running header/footer lines ["our town by thornton wilder"]',
    ]) {
      final out = redact(message);
      expect(out, isNot(contains('MACBETH')), reason: message);
      expect(out, isNot(contains('Our Town')), reason: message);
      expect(out, isNot(contains('Ghost')), reason: message);
      expect(out, isNot(contains('thornton')), reason: message);
    }
  });

  group('what a redacted line must still say', () {
    test('why a model failed to load, after the path', () {
      final out = redact(
        'Load model from /var/mobile/Containers/Data/Application/X/Documents/'
        'models/kokoro.onnx failed:Protobuf parsing failed.',
      );
      expect(out, contains('failed:Protobuf parsing failed.'));
      expect(out, isNot(contains('kokoro')));
    });

    test('an Apple error description', () {
      final out = redact(
        'STT error: Error Domain=kAFAssistantErrorDomain Code=1110 '
        '"No speech detected" UserInfo={}',
      );
      expect(out, contains('"No speech detected"'));
    });

    test('a server error message', () {
      final out = redact('{"code":"PGRST301","message":"JWT expired"}');
      expect(out, contains('"JWT expired"'));
    });

    test('a count that happens to be called text', () {
      expect(redact('OCR page done (text=412 chars)'), contains('412'));
    });

    test('a redacted storage URL after a key stays well-formed', () {
      final out = redact(
        'download failed uri=https://abc.supabase.co/storage/v1/object/'
        'recordings/p1/HAMLET/l1/1.m4a status=404',
      );
      expect(out, isNot(contains('HAMLET')));
      expect(out, isNot(contains('REDACTED] REDACTED]')));
    });

    test('the status of a refused account deletion', () {
      expect(
        redact('Account deletion rejected status=23503 afterUnanswered=false'),
        contains('status=23503'),
      );
    });
  });

  test('a path with no extension stops at the next space', () {
    final out = redact(
      'could not list /var/mobile/Containers/Data/Application/X/Documents/'
      'recording_cache because the directory is gone',
    );
    expect(out, isNot(contains('recording_cache')));
    expect(out, contains('because the directory is gone'));
  });

  test('database identifiers stay readable', () {
    final out = redact(
      'insert or update on table "productions" violates foreign key '
      'constraint "productions_organizer_id_fkey"',
    );
    expect(out, contains('"productions"'));
    expect(out, contains('"productions_organizer_id_fkey"'));
  });
}
