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
      final control = HcSessionControl(
        client,
        (command, args) async => sent.add((command, args)),
      );
      await control.createSpace(name: 'a', folder: '/tmp', agent: AgentKind.claude);
      await control.closeSpace('sp1');
      await control.startAgent('sp1', AgentKind.claude);
      await control.closeAgent('t1');
      await client.close();

      expect(sent.map((s) => s.$1), ['space.new', 'space.close', 'tab.new', 'terminal.kill']);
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
