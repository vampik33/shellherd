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
import 'package:shellherd/herdr/agent_programs.dart';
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
    // An agent of the user's own in the Herdr app's programs.json, and a
    // name of theirs for Codex.
    File('${bin.path}/mine-agent').writeAsStringSync('#!/bin/sh\n');
    await Process.run('chmod', ['755', '${bin.path}/mine-agent']);
    File('${home.path}/.config/herdr-app/programs.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '{"programs": {"mine": {"name": "Mine", "run": ["mine-agent", "--go"]},'
        ' "codex": {"name": "Codex!"}}}',
      );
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

  test("herdr's agents: finds programs and functions from the login and "
      'interactive profiles, not aliases', skip: skip, () async {
    final check = sshInstalledAgentsCheck(
      ssh!,
      timeout: const Duration(seconds: 15),
      cache: InstalledAgentsCache(),
      herdrApp: false,
    );
    final known = await check();
    expect(known.agents, herdrAgents);
    expect(known.installed, {AgentProgram.codex, AgentProgram.opencode});
  });

  test("the Herdr app's agents, with the user's programs.json over them",
      skip: skip, () async {
    final check = sshInstalledAgentsCheck(
      ssh!,
      timeout: const Duration(seconds: 15),
      cache: InstalledAgentsCache(),
      herdrApp: true,
    );
    const codex = AgentProgram('codex', 'Codex!', ['codex', '--no-daemon']);
    const mine = AgentProgram('mine', 'Mine', ['mine-agent', '--go']);
    final known = await check();
    expect(known.agents, [
      AgentProgram.claude,
      codex,
      // By key: after kiro, before omp, pig and qoder.
      ...builtInAgents.skip(2).take(builtInAgents.length - 2 - 3),
      mine,
      ...builtInAgents.skip(builtInAgents.length - 3),
    ]);
    expect(known.installed, {codex, AgentProgram.opencode, mine});
  });
}
