/// Reads Claude Code's slash commands, Codex's skills and OpenCode's
/// commands over a real SSH connection to a throwaway sshd on 127.0.0.1,
/// from a throwaway CLAUDE_CONFIG_DIR, CODEX_HOME and OpenCode profile,
/// never the user's ~/.claude, ~/.codex or OpenCode's. Skipped when
/// `sshd` is missing; the OpenCode test also when `opencode` is.
/// Run alone with: flutter test test/herdr/slash_commands_live_test.dart
@Tags(['sshd'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/slash_commands.dart';

import '../support/test_sshd.dart';

void main() {
  final skip = TestSshd.binary == null ? 'sshd is not installed' : null;

  late Directory root;
  late TestSshd sshd;
  late SSHClient ssh;
  TestSshd? startedSshd;
  SSHClient? openSsh;

  void put(String path, String content) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  setUpAll(() async {
    if (skip != null) return;
    root = await Directory.systemTemp.createTemp('shellherd-slash-');
    final config = '${root.path}/config';
    put('$config/commands/mine.md', '---\ndescription: Mine\n---\n');
    put('$config/skills/learn/SKILL.md', '---\ndescription: Learn\n---\n');
    put(
      '${root.path}/project/.claude/commands/proj.md',
      '---\nargument-hint: [x]\n---\n',
    );
    final codex = '${root.path}/codex';
    put(
      '$codex/skills/.system/imagegen/SKILL.md',
      '---\nname: imagegen\ndescription: Images\n---\n',
    );
    put(
      '${root.path}/project/.agents/skills/ship/SKILL.md',
      '---\ndescription: Ship it\n---\n',
    );
    put(
      '$codex/plugins/cache/m/tool/1.0.0/skills/hello/SKILL.md',
      '---\nname: hello\ndescription: Hello\n---\n',
    );
    put(
      '$codex/skills/off/SKILL.md',
      '---\nname: off\ndescription: Off\n---\n',
    );
    // A plugin with its own skills directory, read by a second exec.
    put(
      '$codex/plugins/cache/m/flow/1.0.0/.codex-plugin/plugin.json',
      '{"skills": "./flows"}',
    );
    put(
      '$codex/plugins/cache/m/flow/1.0.0/flows/go/SKILL.md',
      '---\nname: go\ndescription: Go\n---\n',
    );
    // The trusted project turns tool@m off.
    final project = Directory(root.path).resolveSymbolicLinksSync();
    put(
      '${root.path}/project/.codex/config.toml',
      '[plugins."tool@m"]\nenabled = false\n',
    );
    put(
      '$codex/config.toml',
      '[plugins."tool@m"]\nenabled = true\n\n'
          '[plugins."flow@m"]\nenabled = true\n\n'
          '[projects."$project/project"]\ntrust_level = "trusted"\n\n'
          '[[skills.config]]\nname = "off"\nenabled = false\n',
    );
    put(
      '${root.path}/opencode/config/opencode/command/files.md',
      '---\ndescription: List files\n---\nList them\n',
    );
    put(
      '${root.path}/project/.opencode/command/greet.md',
      '---\ndescription: Greet\n---\nSay hi\n',
    );
    sshd = startedSshd = await TestSshd.start(
      env: {
        'CLAUDE_CONFIG_DIR': config,
        'CODEX_HOME': codex,
        // OpenCode's data, config, cache and state: all throwaway.
        for (final r in ['DATA', 'CONFIG', 'CACHE', 'STATE'])
          'XDG_${r}_HOME': '${root.path}/opencode/${r.toLowerCase()}',
        'OPENCODE_DISABLE_AUTOUPDATE': '1',
      },
    );
    ssh = openSsh = await sshd.connect();
  });
  tearDownAll(() async {
    openSsh?.close();
    await startedSshd?.stop();
    if (skip == null) await root.delete(recursive: true);
  });

  test('finds the user\'s and the project\'s commands', skip: skip, () async {
    final lookup = sshSlashCommandLookup(ssh);
    expect(await lookup(AgentKind.claude, '${root.path}/project'), const [
      SlashCommand('learn', description: 'Learn'),
      SlashCommand('mine', description: 'Mine'),
      SlashCommand('proj', argumentHint: '[x]'),
    ]);
    expect(await lookup(AgentKind.claude, null), const [
      SlashCommand('learn', description: 'Learn'),
      SlashCommand('mine', description: 'Mine'),
    ]);
  });

  test(
    'finds Codex\'s skills, the project\'s and plugins\' too, less '
    'those config.toml or the project\'s turn off',
    skip: skip,
    () async {
      final lookup = sshSlashCommandLookup(ssh);
      expect(await lookup(AgentKind.codex, '${root.path}/project'), const [
        SlashCommand('flow:go', description: 'Go', sign: r'$'),
        SlashCommand('imagegen', description: 'Images', sign: r'$'),
        SlashCommand('ship', description: 'Ship it', sign: r'$'),
      ]);
      expect(await lookup(AgentKind.codex, null), const [
        SlashCommand('flow:go', description: 'Go', sign: r'$'),
        SlashCommand('imagegen', description: 'Images', sign: r'$'),
        SlashCommand('tool:hello', description: 'Hello', sign: r'$'),
      ]);
    },
  );

  final openCode = Process.runSync('sh', [
    '-c',
    r'command -v opencode || command -v "$HOME/.opencode/bin/opencode"',
  ]);
  test(
    "finds OpenCode's own commands, the user's and the project's",
    skip: skip ??
        (openCode.exitCode == 0 ? false : 'opencode is not installed'),
    () async {
      final lookup = sshSlashCommandLookup(ssh);
      final found = await lookup(AgentKind.opencode, '${root.path}/project');
      final names = [for (final c in found) c.name];
      expect(names, containsAll(['init', 'review', 'files', 'greet']));
      expect(found.firstWhere((c) => c.name == 'greet').description, 'Greet');
      expect(names, isNot(contains('new')), reason: "the TUI's are the app's");
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'the read ends with the script, not with the server it leaves to be '
    'killed 5 s later',
    skip: skip,
    () async {
      final bin = Directory('${root.path}/stand-in')..createSync();
      final log = '${root.path}/stand-in.log';
      // An OpenCode whose server ignores its stdin closing.
      File('${bin.path}/opencode').writeAsStringSync('''
#!/bin/sh
case "\$1" in
serve) echo "\$\$" >"$log"; echo '{"url":"http://127.0.0.1:4242"}'; exec sleep 60 </dev/null ;;
api) case "\$5" in /api/plugin*) echo '{"data":[{"id":"p"}]}' ;; *) echo '{"data":[{"name":"review"}]}' ;; esac ;;
esac
''');
      Process.runSync('chmod', ['+x', '${bin.path}/opencode']);
      final own = await TestSshd.start(env: {'PATH': '${bin.path}:/usr/bin:/bin'});
      addTearDown(own.stop);
      final client = await own.connect();
      addTearDown(client.close);
      final watch = Stopwatch()..start();
      expect(await sshSlashCommandLookup(client)(AgentKind.opencode, null), const [
        SlashCommand('review'),
      ]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      final pid = File(log).readAsStringSync().trim();
      bool alive() => Process.runSync('kill', ['-0', pid]).exitCode == 0;
      expect(alive(), isTrue);
      final end = DateTime.now().add(const Duration(seconds: 10));
      while (alive() && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(alive(), isFalse, reason: 'killed after 5 s');
    },
  );
}
