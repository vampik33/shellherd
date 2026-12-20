import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/hc_link.dart';

void main() {
  group('hcSessionName', () {
    test('null, empty and blank are the default session', () {
      for (final s in [null, '', '  ']) {
        expect(hcSessionName(s), 'default', reason: '$s');
      }
    });

    test('drops spaces around the name and keeps a leading dot', () {
      expect(hcSessionName(' work '), 'work');
      expect(hcSessionName('.hidden'), '.hidden');
      expect(hcSessionName('a.b-c_d'), 'a.b-c_d');
    });

    test('rejects what cannot be a folder name, as hc does', () {
      for (final bad in [
        '.',
        '..',
        'a/b',
        r'a\b',
        'a:b',
        'a*',
        'a?',
        'a"b',
        '<a>',
        'a|b',
        'a\tb',
        'a\u{85}b',
      ]) {
        expect(() => hcSessionName(bad), throwsArgumentError, reason: bad);
      }
    });
  });

  group('hcSocketPath', () {
    test("HC_SOCKET is the socket of every session, as it is hc's", () {
      for (final session in ['default', 'work']) {
        expect(hcSocketPath('socket /x/core.sock', session), '/x/core.sock');
      }
      expect(hcSocketPath('socket /a b/c.sock', 'w'), '/a b/c.sock');
    });

    test('a relative HC_SOCKET, or none after the word, is no path', () {
      for (final bad in ['socket ', 'socket', 'socket core.sock', 'socket ./c.sock', 'socket ~/c.sock']) {
        expect(hcSocketPath(bad, 'default'), isNull, reason: bad);
      }
    });

    test('beside the other sessions in the runtime dir', () {
      expect(
        hcSocketPath('run /run/user/1000', 'default'),
        '/run/user/1000/herdr-core/default.sock',
      );
    });

    test('in a folder of its own under the state home', () {
      expect(
        hcSocketPath('state /home/u/.local/state', 'work'),
        '/home/u/.local/state/herdr-core/work/work.sock',
      );
      expect(
        hcSocketPath('state /a b/state', 'w'),
        '/a b/state/herdr-core/w/w.sock',
      );
    });

    test('anything else is not a base', () {
      for (final bad in ['', 'run', 'run ', 'run relative', '/run/user/1', 'x /a']) {
        expect(hcSocketPath(bad, 'default'), isNull, reason: bad);
      }
    });
  });

  group('hcSocket', () {
    test('says whether HC_SOCKET named the socket, also at the default '
        'session\'s path', () {
      expect(hcSocket('socket /tmp/x/herdr-core/default.sock', 'default'), (
        path: '/tmp/x/herdr-core/default.sock',
        named: true,
      ));
      expect(hcSocket('run /run/user/1000', 'default'), (
        path: '/run/user/1000/herdr-core/default.sock',
        named: false,
      ));
      expect(hcSocket('state /s', 'w'), (path: '/s/herdr-core/w/w.sock', named: false));
      expect(hcSocket('socket core.sock', 'default'), isNull);
    });
  });

  group('hcSocketBase in sh', () {
    Future<String> base(
      Map<String, String?> env, {
      String expression = hcSocketBase,
    }) async {
      // Unless a test sets it, not the developer's own.
      final environment = {...Platform.environment}..remove('HC_SOCKET');
      env.forEach((k, v) => v == null ? environment.remove(k) : environment[k] = v);
      final r = await Process.run(
        'sh',
        ['-c', 'printf "%s" "$expression"'],
        environment: environment,
        includeParentEnvironment: false,
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return r.stdout as String;
    }

    test('a set XDG_RUNTIME_DIR wins', () async {
      expect(await base({'XDG_RUNTIME_DIR': '/x/run'}), 'run /x/run');
    });

    test('a set HC_SOCKET wins over all, in every sh there is, and one '
        'with a newline gives no path', () async {
      final shells = [
        for (final s in ['sh', 'dash', 'bash', 'busybox'])
          if (Process.runSync('sh', ['-c', 'command -v "\$1"', 'sh', s]).exitCode == 0) s,
      ];
      expect(shells, contains('sh'));
      for (final shell in shells) {
        for (final (value, out) in [
          ('/x/a b.sock', 'socket /x/a b.sock'),
          ('/x/a\nb.sock', 'socket'),
          ('/x/a.sock\r', 'socket'),
        ]) {
          final r = await Process.run(
            shell,
            [if (shell == 'busybox') 'sh', '-c', 'printf "%s" "$hcSocketBase"'],
            environment: {'HC_SOCKET': value, 'XDG_RUNTIME_DIR': '/x/run', 'PATH': '/usr/bin:/bin'},
            includeParentEnvironment: false,
          );
          expect(r.stdout, out, reason: '$shell: $value');
        }
      }
    });

    test('one the lookup could not bring back whole gives no path', () async {
      final long = '/${'a' * 106}';
      expect(await base({'HC_SOCKET': long}), 'socket $long', reason: '107 bytes');
      for (final bad in ['/a\nb.sock', '/a.sock\n', '/a\r.sock', '$long/']) {
        final got = await base({'HC_SOCKET': bad});
        expect(got, 'socket', reason: bad);
        expect(hcSocketPath(got, 'default'), isNull, reason: bad);
      }
    });

    test('an empty HC_SOCKET counts as none', () async {
      expect(await base({'HC_SOCKET': '', 'XDG_RUNTIME_DIR': '/x/run'}), 'run /x/run');
    });

    final uid = (Process.runSync('id', ['-u']).stdout as String).trim();
    final runUser = Directory('/run/user/$uid').existsSync();

    test('unset or empty, /run/user/<uid> if it exists', () async {
      for (final run in [null, '']) {
        expect(await base({'XDG_RUNTIME_DIR': run}), 'run /run/user/$uid');
      }
    }, skip: runUser ? false : 'no /run/user/$uid here');

    test('else the state home', () async {
      // As on a host with no /run/user/<uid>.
      final noRunUser = hcSocketBase.replaceAll(
        '/run/user/',
        '/shellherd-no-such-dir/',
      );
      expect(
        await base({
          'XDG_RUNTIME_DIR': null,
          'XDG_STATE_HOME': '/x/state',
        }, expression: noRunUser),
        'state /x/state',
      );
      expect(
        await base({
          'XDG_RUNTIME_DIR': '',
          'XDG_STATE_HOME': '',
          'HOME': '/h',
        }, expression: noRunUser),
        'state /h/.local/state',
      );
    });
  });
}
