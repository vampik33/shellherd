/// Checks every Herdr app command the app sends against the list the
/// installed herdr-app prints with `herdr-app commands`, which needs no
/// open window. An update that renames a command or an argument fails here
/// before it fails on a phone.
@Tags(['hc'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/herdr_app.dart';
import 'package:shellherd/herdr/server_api.dart';

import '../support/fake_hc.dart';

Future<void> main() async {
  Map<String, Set<String>>? commands;
  try {
    final r = await Process.run('herdr-app', ['commands']);
    if (r.exitCode == 0) {
      commands = {
        for (final c in (jsonDecode(r.stdout as String) as List)
            .cast<Map<String, Object?>>())
          c['name']! as String: {
            for (final a in (c['args']! as List).cast<Map<String, Object?>>())
              a['name']! as String,
          },
      };
    }
  } on ProcessException {
    commands = null;
  }

  test(
    'every command HcSessionControl sends',
    skip: commands == null ? 'herdr-app is not on PATH' : false,
    () async {
      final hc = FakeHc();
      final client = await hc.connect();
      final sent = <(String, Map<String, Object?>)>[];
      // The agent ends at once: a start kills its shell, and closes
      // nothing through the window.
      hc.terminals = [
        hcTerminal('t9', foreground: ['/bin/sh', '-i']),
      ];
      hc.runForeground = ['/bin/sh', '-i'];
      final control = HcSessionControl(
        client,
        herdrApp: (command, args) async {
          sent.add((command, args));
          return {'space': 'sp9', 'tab': 'tb9', 'terminal': 't9'};
        },
        startPoll: Duration.zero,
      );
      await expectLater(
        control.createSpace(name: 'a', folder: '/tmp', agent: AgentProgram.claude),
        throwsA(isA<HerdrAppException>()),
      );
      await control.closeSpace('sp1');
      await expectLater(
        control.startAgent('s1', AgentProgram.claude),
        throwsA(isA<HerdrAppException>()),
      );
      await control.closeAgent('t1');
      await client.close();

      // An agent starts through herdr-core, not the window.
      expect(sent.map((s) => s.$1), ['space.new', 'space.close', 'terminal.kill']);
      expect(hc.count('terminal.kill'), 2);
      for (final (command, args) in sent) {
        final known = commands![command];
        expect(known, isNotNull, reason: 'no command $command');
        expect(
          args.keys.where((a) => !known!.contains(a)),
          isEmpty,
          reason: '$command takes ${known!.join(', ')}',
        );
      }
      // The gate rejects what herdr-app does not take.
      expect(commands!['space.close'], isNot(contains('space')));
    },
  );
}
