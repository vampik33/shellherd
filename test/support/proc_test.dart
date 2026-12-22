import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'proc.dart';

void main() {
  test(
    'runningWith finds a process by its environment while others end',
    skip: Platform.isLinux ? false : 'reads /proc',
    () async {
      final marker = 'shellherd-proc-test-${DateTime.now().microsecondsSinceEpoch}';
      final marked = await Process.start(
        'sleep',
        ['60'],
        environment: {'SHELLHERD_PROC_TEST': marker},
      );
      addTearDown(marked.kill);
      // Processes that start and end all the time, as in a full test run.
      final churn = await Process.start('sh', [
        '-c',
        'while :; do /bin/true & /bin/true & /bin/true & wait; done',
      ]);
      addTearDown(churn.kill);
      // listSync failed about one listing in a hundred here.
      for (var i = 0; i < 300; i++) {
        expect(await runningWith(marker), isTrue, reason: 'listing $i');
      }
      expect(await runningWith('$marker-absent'), isFalse);
    },
  );
}
