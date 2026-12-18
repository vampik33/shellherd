/// Starts OpenCode as the app starts it in the Herdr app, as plain
/// `opencode` on its background service, in a throwaway herdr-core and a
/// throwaway OpenCode profile whose background service is the test's own,
/// against a stand-in model endpoint (test/support/opencode_stub.dart).
/// Skipped when `opencode` or `hc` is not on PATH.
/// Run alone with: flutter test test/herdr/opencode_hc_live_test.dart
@Tags(['opencode', 'hc'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/server_api.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/opencode_session.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

import '../support/hc_test_session.dart';
import '../support/opencode_stub.dart';
import '../support/poll.dart';

void main() {
  final opencode = _which('opencode');
  final hc = _which('hc');
  final skip = opencode == null
      ? 'opencode is not on PATH'
      : hc == null
      ? 'hc is not on PATH'
      : false;

  late Directory profile;
  late OpenCodeStub stub;
  late Map<String, String> env;
  late HcClient client;

  /// Runs `opencode` with [args] in the profile.
  Future<ProcessResult> run(List<String> args) => Process.run(
    opencode!,
    args,
    workingDirectory: '${profile.path}/work',
    environment: env,
    includeParentEnvironment: false,
  );

  /// What `opencode service status` says: the service's URL, or `stopped`.
  Future<String> serviceStatus() async {
    final r = await run(['service', 'status']);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    return (r.stdout as String).trim();
  }

  /// The page [openCodeMessagesCommand] reads of [session], run by `sh`
  /// with the profile, through a stand-in `opencode` first on the PATH
  /// that logs each call's args to `calls` and runs the real one.
  Future<OpenCodePage> read(String session) async {
    final r = await Process.run(
      'sh',
      ['-c', openCodeMessagesCommand(session, limit: 50)],
      environment: {...env, 'PATH': '${profile.path}/logged:${env['PATH']}'},
      includeParentEnvironment: false,
      stdoutEncoding: null,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return openCodePageOf(r.stdout as List<int>);
  }

  List<String> calls() {
    final f = File('${profile.path}/calls');
    return f.existsSync() ? f.readAsLinesSync() : [];
  }

  setUp(() async {
    if (skip != false) return;
    final leaked = Platform.environment.keys.where(
      (k) => k.startsWith('OPENCODE_'),
    );
    if (leaked.isNotEmpty) {
      fail('${leaked.toList()} would reach the throwaway OpenCode');
    }
    // Each resource's cleanup is registered once it exists, so a failed
    // step of setUp, the test or another cleanup skips none of them; they
    // run in reverse order.
    profile = await Directory.systemTemp.createTemp('opencode hc profile');
    addTearDown(() => profile.delete(recursive: true));
    addTearDown(
      () => eventually(
        () async => !_running(profile.path),
        'no process of the profile left',
        within: const Duration(seconds: 10),
      ),
    );
    stub = await OpenCodeStub.start();
    addTearDown(() {
      if (stub.hold case final hold? when !hold.isCompleted) hold.complete();
      return stub.close();
    });
    // OpenCode's data, config, cache, state and temporary files, and its
    // service's registration, go under the XDG roots and TMPDIR (opencode
    // v2.5.1 cli-rs local/src/paths.rs): all of them throwaway. Its TUI
    // runs in the user's shell, here sh, whose login profile is the
    // throwaway HOME's.
    env = {
      'PATH': '${File(opencode!).parent.path}:/usr/bin:/bin',
      'HOME': '${profile.path}/home',
      for (final root in ['DATA', 'CONFIG', 'CACHE', 'STATE'])
        'XDG_${root}_HOME': '${profile.path}/${root.toLowerCase()}',
      'TMPDIR': '${profile.path}/tmp',
      'OPENCODE_DISABLE_AUTOUPDATE': '1',
      'SHELL': '/bin/sh',
    };
    File('${profile.path}/config/opencode/opencode.jsonc')
      ..createSync(recursive: true)
      ..writeAsStringSync(stub.config);
    for (final d in ['home', 'tmp', 'work', 'logged']) {
      Directory('${profile.path}/$d').createSync();
    }
    File('${profile.path}/logged/opencode').writeAsStringSync(
        '#!/bin/sh\n'
        'printf "%s\\n" "\$*" >> \'${profile.path}/calls\'\n'
        'exec \'$opencode\' "\$@"\n',
      );
    Process.runSync('chmod', ['+x', '${profile.path}/logged/opencode']);
    addTearDown(() => run(['service', 'stop']));
    final started = await run(['service', 'start']);
    expect(started.exitCode, 0, reason: '${started.stdout}${started.stderr}');
    expect(await serviceStatus(), startsWith('http'));
    final core = await HcTestSession.start(program: hc!, environment: env);
    addTearDown(core.stop);
    client = await core.connect();
    addTearDown(client.close);
    addTearDown(() async {
      for (final t in await client.terminals()) {
        await client.request('terminal.kill', {'terminal': t.address});
      }
    });
  });

  test(
    'started on its background service, its status records name its '
    'session, which the service runs and the chat reads through it; with '
    'the service stopped, the chat reads on a private server and starts '
    'no service',
    skip: skip,
    () async {
      final c = client;
      await c.writeLayout([]);
      await HcSessionControl(c).startAgent('s1', AgentProgram.opencode);
      final t = (await c.terminals()).single;
      expect(
        (await c.terminal(t.address)).foregroundArgv?.last,
        'opencode',
        reason: 'the agent in front, with no args',
      );
      await eventually(
        () async => (await c.terminal(t.address)).status?.app == 'opencode',
        'OpenCode reporting its status',
        within: const Duration(seconds: 30),
      );
      // It reports before its input is on the screen, and a prompt sent
      // then is not sent on.
      await eventually(
        () async =>
            (await c.read(t.address, lines: 0)).text.contains('Stub Coder'),
        'its input, with the stand-in model',
        within: const Duration(seconds: 30),
      );

      // The reply waits: the session stays working, so its record stays.
      stub.hold = Completer<void>();
      await c.send(t.address, 'say hello');
      String? id;
      await eventually(
        () async {
          id = openCodeSessionIn((await c.terminal(t.address)).recordKeys, null);
          return id != null;
        },
        'a status record of its session',
        within: const Duration(seconds: 30),
      );
      final active = await run(['api', 'GET', '/api/session/active']);
      expect(active.exitCode, 0, reason: '${active.stdout}${active.stderr}');
      expect(
        (jsonDecode(active.stdout as String) as Map)['data'],
        contains(id),
        reason: 'the background service runs the session',
      );
      stub.hold!.complete();

      List<ChatItem> items(OpenCodePage page) {
        final transcript = Transcript(AgentKind.opencode);
        for (final m in page.messages.reversed) {
          transcript.addParsed(m.parsed);
        }
        return transcript.items;
      }

      late List<ChatItem> shown;
      await eventually(
        () async {
          shown = items(await read(id!));
          return shown.contains(const ChatReply(OpenCodeStub.reply));
        },
        'the reply read through the service',
        within: const Duration(seconds: 30),
        every: const Duration(milliseconds: 500),
      );
      expect(shown.first, const ChatPrompt('say hello'));
      expect(calls(), isNotEmpty);
      for (final [status, api] in _pairs(calls())) {
        expect(status, 'service status');
        expect(api, startsWith('api GET /api/session/$id/message'));
      }

      await c.request('terminal.kill', {'terminal': t.address});
      final stopped = await run(['service', 'stop']);
      expect(stopped.exitCode, 0, reason: '${stopped.stdout}${stopped.stderr}');
      expect(await serviceStatus(), 'stopped');
      File('${profile.path}/calls').deleteSync();
      expect(items(await read(id!)), shown);
      expect(calls(), [
        'service status',
        startsWith('api --standalone GET /api/session/$id/message'),
      ]);
      expect(await serviceStatus(), 'stopped', reason: 'the read started none');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// [lines] two by two.
List<List<String>> _pairs(List<String> lines) => [
  for (var i = 0; i + 1 < lines.length; i += 2) [lines[i], lines[i + 1]],
];

/// Where [program] is on the PATH; null when it is not.
String? _which(String program) {
  final r = Process.runSync('sh', ['-c', 'command -v $program']);
  return r.exitCode == 0 ? (r.stdout as String).trim() : null;
}

/// Whether a process of this user runs with [marker] in its environment,
/// as one started with the throwaway profile does.
bool _running(String marker) {
  for (final dir in Directory('/proc').listSync()) {
    if (int.tryParse(dir.uri.pathSegments.where((s) => s.isNotEmpty).last) ==
        null) {
      continue;
    }
    try {
      final environ = File('${dir.path}/environ').readAsStringSync();
      if (environ.contains(marker)) return true;
    } on FileSystemException {
      // Another user's, or gone.
    }
  }
  return false;
}
