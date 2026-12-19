/// Checks which agents the PC can start over a real SSH connection to a
/// throwaway sshd on 127.0.0.1, with a throwaway HOME whose profiles put
/// stand-in agents on PATH, never the user's own. Skipped when `sshd` is
/// missing.
/// Run alone with: flutter test test/herdr/installed_agents_live_test.dart
@Tags(['sshd'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/installed_agents.dart';

import '../support/test_sshd.dart';

void main() {
  final skip = TestSshd.binary == null ? 'sshd is not installed' : null;

  late Directory home;
  TestSshd? sshd;
  SSHClient? ssh;

  setUpAll(() async {
    if (skip != null) return;
    home = await Directory.systemTemp.createTemp('shellherd-agents-');
    final bin = Directory('${home.path}/bin')..createSync();
    // A program for Codex, found through PATH that only the login
    // profile sets; OpenCode as a function of the interactive one; Claude
    // Code as an alias, which the launcher could not run.
    File('${bin.path}/codex').writeAsStringSync('#!/bin/sh\n');
    await Process.run('chmod', ['755', '${bin.path}/codex']);
    File('${home.path}/.bash_profile').writeAsStringSync(
      'export PATH="\$HOME/bin:\$PATH"\n. "\$HOME/.bashrc"\n',
    );
    File('${home.path}/.bashrc').writeAsStringSync(
      // Only where the check reads it: bash over sshd reads this file for
      // every command, and TestSshd's own reads take no greeting.
      'case \$- in *i*) echo welcome back;; esac\n'
      'opencode() { :; }\n'
      "alias claude='echo no'\n",
    );
    sshd = await TestSshd.start(env: {'HOME': home.path, 'SHELL': '/bin/bash'});
    ssh = await sshd!.connect();
  });

  tearDownAll(() async {
    ssh?.close();
    await sshd?.stop();
    if (skip == null) await home.delete(recursive: true);
  });

  test('finds programs and functions from the login and interactive '
      'profiles, not aliases', skip: skip, () async {
    final check = sshInstalledAgentsCheck(
      ssh!,
      timeout: const Duration(seconds: 15),
      cache: InstalledAgentsCache(),
    );
    expect(await check(), {AgentProgram.codex, AgentProgram.opencode});
  });
}
