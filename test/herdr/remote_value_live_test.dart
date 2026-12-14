/// Runs [remoteValue] over a real SSH connection to a throwaway sshd on
/// 127.0.0.1. Skipped when `sshd` is missing.
@Tags(['sshd'])
@Timeout(Duration(seconds: 60))
library;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_link.dart';

import '../support/test_sshd.dart';

void main() {
  final skip = TestSshd.binary == null ? 'sshd is not installed' : null;
  const timeout = Duration(seconds: 10);

  late SSHClient ssh;
  TestSshd? startedSshd;
  SSHClient? openSsh;

  setUpAll(() async {
    if (skip != null) return;
    final sshd = startedSshd = await TestSshd.start();
    ssh = openSsh = await sshd.connect();
  });
  tearDownAll(() async {
    openSsh?.close();
    await startedSshd?.stop();
  });

  group('remoteValue', skip: skip ?? false, () {
    test('stops reading output past its cap, and says so', () async {
      final watch = Stopwatch()..start();
      await expectLater(
        remoteValue(
          ssh,
          r'$(head -c 50000000 /dev/zero | tr -c x x)',
          (v) => v,
          what: 'test lookup',
          timeout: timeout,
        ),
        throwsA(
          isA<HerdrProtocolException>().having(
            (e) => e.message,
            'message',
            'test lookup: more than $remoteValueMaxBytes bytes of output',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(timeout));
    });

    test('an error quotes only the end of the output', () async {
      await expectLater(
        remoteValue(
          ssh,
          r'$(head -c 20000 /dev/zero | tr -c x x)y',
          (_) => null,
          what: 'test lookup',
          timeout: timeout,
        ),
        throwsA(
          isA<HerdrProtocolException>().having(
            (e) => e.message,
            'message',
            'test lookup: unexpected output: …${'x' * 299}y',
          ),
        ),
      );
    });

    test('bytes that are not UTF-8 do not fail the read', () async {
      expect(
        await remoteValue(
          ssh,
          r'$(printf "\377")ok',
          (v) => v,
          what: 'test lookup',
          timeout: timeout,
        ),
        '\u{FFFD}ok',
      );
    });
  });
}
