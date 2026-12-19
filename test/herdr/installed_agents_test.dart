import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/agent_programs.dart';
import 'package:shellherd/herdr/installed_agents.dart';

void main() {
  const programs = ['claude', 'codex', 'opencode'];

  group('parseInstalledPrograms', () {
    test('finds the marked programs, in a greeting and prompt escapes', () {
      const out =
          'Welcome!\n\x1b]0;title\x07rc greeting herdr-has:claude\n'
          'herdr-has:opencode\r\n\nherdr-check-complete\n\x1b[?2004l';
      expect(parseInstalledPrograms(programs, out, 0), {'claude', 'opencode'});
    });

    test('a complete check with no marker is nothing installed', () {
      expect(
        parseInstalledPrograms(programs, '\nherdr-check-complete\n', 0),
        isEmpty,
      );
    });

    test('a marker of a program not asked about counts for nothing', () {
      const out = 'herdr-has:claudex\nherdr-has:vim\n\nherdr-check-complete\n';
      expect(parseInstalledPrograms(programs, out, 0), isEmpty);
    });

    test('a check that did not complete is an error, not nothing', () {
      for (final (out, code) in [
        ('herdr-has:claude\n', 0), // no completion line
        ('', 0),
        ('herdr-has:claude\n\nherdr-check-complete\n', 1),
        ('herdr-has:claude\n\nherdr-check-complete\n', null), // cut
        ('herdr-has:claude herdr-check-complete\n', 0), // not its own line
      ]) {
        expect(
          () => parseInstalledPrograms(programs, out, code),
          throwsA(isA<InstalledAgentsException>()),
          reason: '$out / $code',
        );
      }
    });

    test('property: the result is exactly the marked programs, whatever '
        'noise without a marker surrounds them', () {
      const noise = [
        'Welcome',
        'herdr-has',
        'herdr-has ',
        'herdr-check',
        '\x1b[0m',
        'claude',
        ' ',
        '',
        'herdr-check-complete ',
        'ł€😀',
      ];
      for (var seed = 0; seed < 500; seed++) {
        final rnd = Random(seed);
        String junk() => [
          for (var i = rnd.nextInt(4); i > 0; i--)
            noise[rnd.nextInt(noise.length)],
        ].join(rnd.nextBool() ? '' : '\n');
        final marked = {
          for (final p in programs)
            if (rnd.nextBool()) p,
        };
        final lines = [
          for (final p in marked..toList().shuffle(rnd))
            '${junk()}herdr-has:$p',
          junk(),
        ]..shuffle(rnd);
        final complete = rnd.nextInt(4) > 0;
        final code = rnd.nextInt(4) > 0 ? 0 : rnd.nextInt(3) + 1;
        final out = [
          ...lines,
          '',
          if (complete) 'herdr-check-complete',
          junk(),
        ].join(rnd.nextBool() ? '\n' : '\r\n');
        if (complete && code == 0) {
          expect(
            parseInstalledPrograms(programs, out, code),
            marked,
            reason: 'seed $seed: $out',
          );
        } else {
          expect(
            () => parseInstalledPrograms(programs, out, code),
            throwsA(isA<InstalledAgentsException>()),
            reason: 'seed $seed',
          );
        }
      }
    });
  });

  group('InstalledAgentsCache', () {
    var now = DateTime(2026);
    late InstalledAgentsCache cache;
    var checks = 0;
    setUp(() {
      now = DateTime(2026);
      checks = 0;
      cache = InstalledAgentsCache(now: () => now);
    });

    final KnownAgents codex = (
      agents: [AgentProgram.claude, AgentProgram.codex],
      installed: {AgentProgram.codex},
    );
    Future<KnownAgents> found() async {
      checks++;
      return codex;
    }

    test('keeps an answer for a minute, then asks again', () async {
      expect(await cache.get(found), codex);
      now = now.add(const Duration(seconds: 59));
      expect(await cache.get(found), codex);
      expect(checks, 1);
      now = now.add(const Duration(seconds: 1));
      await cache.get(found);
      expect(checks, 2);
    });

    test('does not keep a failure', () async {
      await expectLater(
        cache.get(() async => throw const InstalledAgentsException('x')),
        throwsA(isA<InstalledAgentsException>()),
      );
      const KnownAgents failed = (agents: [AgentProgram.claude], installed: null);
      expect(await cache.get(() async => failed), failed);
      expect(await cache.get(found), codex);
      expect(checks, 1);
    });

    test('calls while a check runs share it', () async {
      final a = cache.get(found);
      final b = cache.get(found);
      expect(await a, await b);
      expect(checks, 1);
    });
  });

  group('the check in a shell', () {
    late Directory home;
    late Directory bin;

    setUp(() async {
      home = await Directory.systemTemp.createTemp("shellherd-agents 'home");
      bin = await Directory('${home.path}/agent bin').create();
      final agent = File('${bin.path}/fixture_agent')
        ..writeAsStringSync('#!/bin/sh\n');
      await Process.run('chmod', ['755', agent.path]);
      const login = 'export AGENT_BIN="\$HOME/agent bin"\n';
      const rc =
          'export PATH="\$AGENT_BIN:\$PATH"\n'
          "printf 'rc greeting without newline'\n"
          'fixture_function() { :; }\n'
          "alias fixture_alias='printf alias'\n";
      for (final (name, text) in [
        ('.profile', '$login$rc'), // dash and ksh read it as a login shell
        ('.bash_profile', '$login. "\$HOME/.bashrc"\n'),
        ('.bashrc', 'case \$- in *i*) ;; *) return;; esac\n$rc'),
        ('.zprofile', login),
        ('.zshrc', rc),
      ]) {
        File('${home.path}/$name').writeAsStringSync(text);
      }
      Directory('${home.path}/.config/fish').createSync(recursive: true);
      File('${home.path}/.config/fish/config.fish').writeAsStringSync(
        'if status is-interactive\n'
        'set -gx PATH "\$HOME/agent bin" \$PATH\n'
        'echo rc greeting\n'
        'end\n',
      );
    });

    tearDown(() => home.delete(recursive: true));

    const asked = [
      'fixture_agent',
      'fixture_function',
      'fixture_alias',
      'missing_agent',
      "missing'command;false",
    ];

    /// Runs the check as the PC would: [outer], the shell SSH runs the
    /// command in, with [sh] as `sh` and [shell] as the user's `$SHELL`,
    /// in a session of its own (no terminal).
    Future<Set<String>> check(
      String? shell, {
      String sh = '/bin/sh',
      String outer = '/bin/sh',
    }) async {
      final shims = await Directory('${home.path}/shims').create();
      final link = Link('${shims.path}/sh');
      if (link.existsSync()) link.deleteSync();
      link.createSync(sh);
      final r = await Process.run(
        'setsid',
        [outer, '-c', installedProgramsCommand(asked)],
        environment: {
          'HOME': home.path,
          'ZDOTDIR': home.path,
          'PATH': '${shims.path}:/usr/bin:/bin',
          'TERM': 'dumb',
          'SHELL': ?shell,
        },
        includeParentEnvironment: false,
      );
      return parseInstalledPrograms(asked, r.stdout as String, r.exitCode);
    }

    String? which(String path) => File(path).existsSync() ? path : null;

    for (final shell in ['/bin/bash', '/bin/dash', '/bin/zsh', '/bin/ksh']) {
      test('$shell finds programs and functions from its profiles, '
          'not aliases', () async {
        expect(await check(shell), {'fixture_agent', 'fixture_function'});
      }, skip: which(shell) == null ? '$shell is missing' : null);
    }

    test('fish finds programs from its config', () async {
      expect(await check('/usr/bin/fish'), {'fixture_agent'});
    }, skip: which('/usr/bin/fish') == null ? 'fish is missing' : null);

    test('a shell path with a space in it', () async {
      // The home folder's name has a space and a quote.
      final shell = Link('${home.path}/bash')..createSync('/bin/bash');
      expect(await check(shell.path), {'fixture_agent', 'fixture_function'});
    });

    test('no shell is /bin/sh as a login shell', () async {
      expect(await check(null), {'fixture_agent', 'fixture_function'});
    });

    test('an unknown shell falls back to sh without profiles', () async {
      expect(await check('/usr/bin/busybox'), isEmpty);
      expect(
        parseInstalledPrograms(
          ['sh'],
          (await Process.run('/bin/sh', [
            '-c',
            installedProgramsCommand(['sh']),
          ], environment: {'SHELL': '/usr/bin/busybox'})).stdout as String,
          0,
        ),
        {'sh'},
      );
    });

    for (final outer in ['/usr/bin/fish', '/bin/dash', '/bin/bash']) {
      test('the same answer when SSH runs the command in $outer', () async {
        expect(
          await check('/bin/bash', outer: outer),
          {'fixture_agent', 'fixture_function'},
        );
      }, skip: which(outer) == null ? '$outer is missing' : null);
    }

    test('a greeting on stdout beyond the cap fails the check', () async {
      File('${home.path}/.bashrc').writeAsStringSync(
        'case \$- in *i*) head -c 70000 /dev/zero | tr "\\0" x;; esac\n',
      );
      await expectLater(
        check('/bin/bash'),
        throwsA(isA<InstalledAgentsException>()),
      );
    });

    for (final sh in ['/bin/dash', '/bin/bash', '/usr/bin/busybox']) {
      // busybox runs as sh under that name, the link's.
      test('the same answer with $sh as sh', () async {
        expect(
          await check('/bin/bash', sh: sh),
          {'fixture_agent', 'fixture_function'},
        );
      }, skip: which(sh) == null ? '$sh is missing' : null);
    }
  });

  group("the read of the Herdr app's programs.json in a shell", () {
    late Directory home;
    setUp(() async {
      home = await Directory.systemTemp.createTemp("shellherd-table 'home");
    });
    tearDown(() => home.delete(recursive: true));

    /// What [herdrAppProgramsCommand] prints, run by [outer] with [env],
    /// with [sh] as `sh`.
    Future<(String, int)> read(
      Map<String, String> env, {
      String outer = '/bin/sh',
      String sh = '/bin/sh',
    }) async {
      final shims = await Directory('${home.path}/shims').create();
      final link = Link('${shims.path}/sh');
      if (link.existsSync()) link.deleteSync();
      link.createSync(sh);
      final r = await Process.run(
        outer,
        ['-c', herdrAppProgramsCommand],
        environment: {
          'HOME': home.path,
          'PATH': '${shims.path}:/usr/bin:/bin',
          ...env,
        },
        includeParentEnvironment: false,
      );
      return (r.stdout as String, r.exitCode);
    }

    File table(String dir) =>
        File('$dir/programs.json')
          ..createSync(recursive: true)
          ..writeAsStringSync('{"in": "$dir"}');

    test('none is nothing, and no error', () async {
      expect(await read({}), ('', 0));
    });

    test("the Herdr app's folder: HERDR_APP_HOME, else XDG_CONFIG_HOME's, "
        'else ~/.config, an empty variable counting as none', () async {
      final config = table('${home.path}/.config/herdr-app');
      final xdg = table('${home.path}/x dg/herdr-app');
      final own = table('${home.path}/o\'wn');
      expect((await read({})).$1, config.readAsStringSync());
      expect(
        (await read({'XDG_CONFIG_HOME': '', 'HERDR_APP_HOME': ''})).$1,
        config.readAsStringSync(),
      );
      expect(
        (await read({'XDG_CONFIG_HOME': '${home.path}/x dg'})).$1,
        xdg.readAsStringSync(),
      );
      expect(
        (await read({
          'XDG_CONFIG_HOME': '${home.path}/x dg',
          'HERDR_APP_HOME': own.parent.path,
        })).$1,
        own.readAsStringSync(),
      );
    });

    test('a folder named programs.json is none', () async {
      Directory('${home.path}/.config/herdr-app/programs.json')
          .createSync(recursive: true);
      expect(await read({}), ('', 0));
    });

    test('reads at most one byte over 64 KiB', () async {
      File('${home.path}/.config/herdr-app/programs.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('x' * 100000);
      expect((await read({})).$1, hasLength(64 * 1024 + 1));
    });

    for (final sh in ['/bin/dash', '/bin/bash', '/usr/bin/busybox']) {
      test('the same with $sh as sh', () async {
        final config = table('${home.path}/.config/herdr-app');
        final xdg = table('${home.path}/x dg/herdr-app');
        expect((await read({}, sh: sh)).$1, config.readAsStringSync());
        expect(
          (await read({'XDG_CONFIG_HOME': '${home.path}/x dg'}, sh: sh)).$1,
          xdg.readAsStringSync(),
        );
        expect(
          await read({'HERDR_APP_HOME': '${home.path}/none'}, sh: sh),
          ('', 0),
        );
      }, skip: File(sh).existsSync() ? null : '$sh is missing');
    }

    test('the same when SSH runs the command in fish', () async {
      final config = table('${home.path}/.config/herdr-app');
      expect(
        (await read({}, outer: '/usr/bin/fish')).$1,
        config.readAsStringSync(),
      );
    }, skip: File('/usr/bin/fish').existsSync() ? null : 'fish is missing');

    test("what it reads is the table's agents", () async {
      File('${home.path}/.config/herdr-app/programs.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"programs": {"mine": {"run": ["mine"]}}}');
      expect(
        herdrAppAgents((await read({})).$1),
        contains(const AgentProgram('mine', 'mine', ['mine'])),
      );
    });
  });

  test("a read of programs.json the link does not answer fails the check: "
      'no table is made up, and no probe runs', () async {
    final ssh = _SilentSsh();
    final known = await sshKnownAgents(
      ssh,
      timeout: const Duration(milliseconds: 50),
      herdrApp: true,
    );
    expect(known.agents, builtInAgents);
    expect(known.installed, isNull);
    expect(ssh.execs, 1);
  });
}

/// An SSH link whose execs never open.
class _SilentSsh extends Fake implements SSHClient {
  var execs = 0;

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) {
    execs++;
    return Completer<SSHSession>().future;
  }
}
