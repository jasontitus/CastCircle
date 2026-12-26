import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';

/// A folder that gets a new file during the first [busy] attempts to delete it.
class _BusyFolder extends Fake implements Directory {
  _BusyFolder(this.busy, {this.there = true});

  final int busy;
  bool there;
  int attempts = 0;

  @override
  bool existsSync() => there;

  @override
  void deleteSync({bool recursive = false}) {
    if (++attempts <= busy) {
      throw const FileSystemException('Deletion failed', 'Directory not empty');
    }
    there = false;
  }
}

void main() {
  test('the clean-up waits for a file that is still being written', () async {
    final folder = _BusyFolder(3);
    await deleteTestFolder(folder);
    expect(folder.there, isFalse);
  });

  test('a folder that cannot be deleted still fails the test', () async {
    final folder = _BusyFolder(1000);
    await expectLater(
      deleteTestFolder(folder, tries: 3),
      throwsA(isA<FileSystemException>()),
    );
    expect(folder.attempts, 3);
  });

  test('a folder that is gone already fails at once', () async {
    final folder = _BusyFolder(1000, there: false);
    await expectLater(
      deleteTestFolder(folder),
      throwsA(isA<FileSystemException>()),
    );
    expect(folder.attempts, 1);
  });
}
