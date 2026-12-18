import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/server_api.dart';

/// Runs [hcAgentArgv] as herdr-core does, under each login shell there is,
/// with a stand-in agent that only the login profiles put on the PATH, as
/// herdr-app's remote_shell.rs tests its launch.
void main() {
  late Directory home;

  setUpAll(() {
    // The missing-agent cases must not find a real one.
    for (final agent in ['claude', 'codex']) {
      final found = Process.runSync('sh', [
        '-c',
        'command -v $agent',
      ], environment: {'PATH': '/usr/bin:/bin'}, includeParentEnvironment: false);
      if (found.exitCode == 0) {
        fail('$agent is on /usr/bin:/bin: a test would start the real one');
      }
    }
  });

  setUp(() async {
    home = await Directory.systemTemp.createTemp("hc agent's home");
    final bin = Directory('${home.path}/agent bin')..createSync();
    // The stand-in prints its arguments, and that the profiles ran.
    for (final name in ['claude', 'codex']) {
      final agent = File('${bin.path}/$name')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          r'printf "<%s>\n" "$HC_TEST_LOGIN" "$0" "$@"'
          '\n',
        );
      Process.runSync('chmod', ['+x', agent.path]);
    }
    const login = 'export HC_TEST_LOGIN=loaded\n';
    // Set, not prepended: a system profile can add directories (macOS's
    // path_helper), where a real agent could be.
    const path = r'export PATH="$HOME/agent bin:/usr/bin:/bin"' '\n';
    File('${home.path}/.profile').writeAsStringSync('$login$path');
    File('${home.path}/.bash_profile').writeAsStringSync('$login$path');
    File('${home.path}/.zprofile').writeAsStringSync('$login$path');
    File('${home.path}/.config/fish/config.fish')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        'set -gx HC_TEST_LOGIN loaded\n'
        r'set -gx PATH "$HOME/agent bin" /usr/bin /bin'
        '\n',
      );
  });

  tearDown(() => home.delete(recursive: true));

  String? find(String program) {
    final r = Process.runSync('sh', ['-c', 'command -v $program']);
    return r.exitCode == 0 ? (r.stdout as String).trim() : null;
  }

  /// Runs [kind]'s argv with [shell] as $SHELL. The shell that takes over
  /// from the agent reads [input] on its stdin.
  Future<(int, String)> launch(
    String shell,
    AgentProgram kind, {
    String input = 'echo the shell took over\n',
  }) async {
    final [program, ...args] = hcAgentArgv(kind);
    final p = await Process.start(
      program,
      args,
      environment: {
        'HOME': home.path,
        'PATH': '/usr/bin:/bin',
        'SHELL': shell,
        'TERM': 'dumb',
      },
      includeParentEnvironment: false,
    );
    p.stdin.write(input);
    await p.stdin.close();
    final out = StringBuffer();
    await Future.wait([
      p.stdout.transform(utf8.decoder).forEach(out.write),
      p.stderr.transform(utf8.decoder).forEach(out.write),
    ]);
    return (await p.exitCode, out.toString());
  }

  final shells = [
    for (final s in ['sh', 'dash', 'bash', 'zsh', 'ksh', 'fish']) ?find(s),
  ];

  for (final shell in shells) {
    test('under $shell the agent runs from the login PATH, with its args, '
        'and the shell takes over', () async {
      final (code, out) = await launch(shell, AgentProgram.codex);
      expect(code, 0, reason: out);
      expect(
        out,
        contains(
          '<loaded>\n<${home.path}/agent bin/codex>\n<--no-daemon>\n',
        ),
      );
      expect(out, contains('the shell took over'));
    });

    test('under $shell a missing agent leaves the shell', () async {
      File('${home.path}/agent bin/claude').deleteSync();
      final (code, out) = await launch(shell, AgentProgram.claude);
      expect(code, 0, reason: out);
      expect(out, contains('claude'));
      expect(out, contains('the shell took over'));
    });
  }

  test('another shell runs the agent under sh, then takes over', () async {
    final busybox = find('busybox');
    if (busybox == null) {
      markTestSkipped('busybox is not installed');
      return;
    }
    // busybox's ash, by a name the launch does not know.
    final ash = '${home.path}/ash';
    await Link(ash).create(busybox);
    final (code, out) = await launch(ash, AgentProgram.claude);
    expect(code, 0, reason: out);
    // sh reads no login profile: the agent is not found there.
    expect(out, contains('claude'));
    expect(out, contains('the shell took over'));
  });
}
