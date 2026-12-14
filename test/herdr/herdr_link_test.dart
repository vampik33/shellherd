import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_link.dart';

void main() {
  group('herdrSocketPath', () {
    test('default and named sessions', () {
      expect(herdrSocketPath('/h/.config'), '/h/.config/herdr/herdr.sock');
      expect(
        herdrSocketPath('/h/.config', session: 'default'),
        '/h/.config/herdr/herdr.sock',
        reason: 'herdr keeps "default" at the top, not under sessions',
      );
      expect(
        herdrSocketPath('/h/.config', session: '${'a' * 62}.-'),
        '/h/.config/herdr/sessions/${'a' * 62}.-/herdr.sock',
      );
      expect(
        herdrSocketPath('/h/.config', session: 'work'),
        '/h/.config/herdr/sessions/work/herdr.sock',
      );
    });

    test('rejects the names herdr refuses', () {
      for (final bad in [
        '',
        '.',
        '..',
        'a/b',
        '../x',
        'a b',
        'work\n',
        'été',
        r'$x',
        'a' * 65,
      ]) {
        expect(
          () => herdrSocketPath('/h/.config', session: bad),
          throwsArgumentError,
          reason: bad,
        );
      }
    });
  });

  group('herdrSocketLookup', () {
    test('refuses a bad session name before the SSH round trip', () async {
      final ssh = _SilentSsh();
      await expectLater(
        herdrSocketLookup(
          ssh,
          session: 'a b',
          timeout: const Duration(milliseconds: 10),
        ),
        throwsArgumentError,
      );
      expect(ssh.execs, isEmpty);
      // A good name goes on to the lookup.
      await expectLater(
        herdrSocketLookup(
          ssh,
          session: 'work',
          timeout: const Duration(milliseconds: 10),
        ),
        throwsA(isA<HerdrTimeoutException>()),
      );
      expect(ssh.execs, hasLength(1));
    });
  });
}

/// An SSH connection whose execs never open; it keeps their commands.
class _SilentSsh extends Fake implements SSHClient {
  final execs = <String>[];

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) {
    execs.add(command);
    return Completer<SSHSession>().future;
  }
}
