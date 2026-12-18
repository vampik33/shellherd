/// Runs the Herdr app backend against a real herdr-core in a throwaway
/// session: directly on its socket, and over SSH to a throwaway sshd on
/// 127.0.0.1. It never touches the user's own core (see
/// [HcTestSession]). Skipped when `hc` or `sshd` is missing.
@Tags(['hc', 'sshd'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_cache.dart';
import 'package:shellherd/herdr/hc_link.dart';
import 'package:shellherd/herdr/hc_screen.dart';
import 'package:shellherd/herdr/hc_snapshot.dart';
import 'package:shellherd/herdr/herdr_app.dart';
import 'package:shellherd/herdr/pane_history.dart';
import 'package:shellherd/herdr/pane_poller.dart';
import 'package:shellherd/herdr/pane_stream.dart';
import 'package:shellherd/herdr/server_api.dart';
import 'package:shellherd/herdr/transcript/claude_sessions.dart';
import 'package:shellherd/herdr/transcript/codex_sessions.dart';

import '../support/fake_hc.dart';
import '../support/hc_test_session.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

Future<void> main() async {
  final skip = !await HcTestSession.available()
      ? 'hc is not on PATH'
      : TestSshd.binary == null
      ? 'sshd is not installed'
      : null;

  late HcTestSession core;
  late HcClient client;
  HcTestSession? startedCore;

  setUpAll(() async {
    if (skip != null) return;
    core = startedCore = await HcTestSession.start();
  });
  tearDownAll(() async => startedCore?.stop());

  Future<HcTerminal> terminal(String address) async =>
      (await client.terminals()).singleWhere((t) => t.address == address);

  group('herdr-core', skip: skip ?? false, () {
    setUp(() async => client = await core.connect());
    tearDown(() async {
      final live = await client.terminals();
      for (final t in live) {
        await client.request('terminal.kill', {'terminal': t.address});
      }
      await client.close();
    });

    test('closing an agent ends its terminal', () async {
      final shell = await client.run(['sh']);
      expect((await terminal(shell)).live, isTrue);
      await HcSessionControl(client).closeAgent(shell);
      await eventually(
        () async => !(await client.terminals()).any(
          (t) => t.address == shell && t.live,
        ),
        'the terminal to end',
      );
      await expectLater(
        HcSessionControl(client).closeAgent('t999'),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found'),
        ),
      );
    });

    test('a pin is the herdr.pinned label, and unpinning removes it', () async {
      final agent = await client.run(['sh', '-c', HcTestSession.agentScript]);
      final control = HcSessionControl(client);
      await control.pinAgent(agent, pinned: true);
      expect((await terminal(agent)).labels[HcTerminal.pinnedLabel], '1');
      expect((await terminal(agent)).pinned, isTrue);
      await control.pinAgent(agent, pinned: false);
      final t = await terminal(agent);
      expect(t.labels, isNot(contains(HcTerminal.pinnedLabel)));
      expect(t.pinned, isFalse);
      await expectLater(
        control.pinAgent('t999', pinned: true),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found'),
        ),
      );
    });

    test('a pin and an unpin reach the cache by their labels event', () async {
      final agent = await client.run(['sh', '-c', HcTestSession.agentScript]);
      await client.writeLayout([agent]);
      await HcPaneApi(client).submit(
        agent,
        HcTestSession.report('idle'),
        toAgent: false,
      );
      final snapshots = <HerdrSnapshot>[];
      final cache = HcCache(client, onSnapshot: snapshots.add);
      addTearDown(cache.close);
      await cache.start();
      bool? pinned() => snapshots.last.agents.singleOrNull?.pinned;
      await until(() => pinned() == false, 'the agent');
      final control = HcSessionControl(client);
      await control.pinAgent(agent, pinned: true);
      await until(() => pinned() == true, 'the pin');
      await control.pinAgent(agent, pinned: false);
      await until(() => pinned() == false, 'the unpin');
    });

    test('the events, applied to the terminals the subscription came with, '
        'give what terminal.list gives', () async {
      final subscription = await client.subscribe();
      final events = HcTerminalEvents(subscription.snapshot);
      final notes = subscription.notes.listen(events.apply);
      Future<void> same(String what) => eventually(() async {
        // What the app reads: `records` and `status_ms` can differ, as
        // the record leaves out empty `records`, and a status event of
        // herdr-core 0.1.21 can have a null `status_ms` where the record
        // has one.
        String live(List<HcTerminal> terminals) => jsonEncode([
          for (final t in terminals.toList()
            ..sort((a, b) => a.address.compareTo(b.address)))
            if (t.live) {...hcTerminalView(t)}..remove('status_ms'),
        ]);
        final want = live(await client.terminals());
        final got = live(events.terminals());
        if (want != got) printOnFailure('$what\nlisted  $want\napplied $got');
        return want == got;
      }, what);
      try {
        final shell = await client.run(['sh']);
        final agent = await client.run(['sh', '-c', HcTestSession.agentScript]);
        await same('two new terminals');
        await client.label(shell, {'herdr.space': 's1', 'herdr.tab': 'b1'});
        final api = HcPaneApi(client);
        await api.submit(
          agent,
          HcTestSession.report(
            'working',
            msg: 'reading x.rs',
            app: 'claude-code',
          ),
          toAgent: false,
        );
        await api.submit(agent, HcTestSession.report('idle'), toAgent: false);
        await api.submit(
          shell,
          r'printf "\033]0;vim\007"; exec sleep 600',
          toAgent: false,
        );
        // The core has taken each of them in, so the events came.
        await eventually(() async {
          final listed = await client.request('terminal.list', {});
          final now = {
            for (final t in (listed['terminals']! as List).cast<Map>())
              t['address']: t,
          };
          return (now[agent]?['status'] as Map?)?['state'] == 'idle' &&
              now[agent]!['turn'] == 1 &&
              now[shell]?['title'] == 'vim' &&
              (now[shell]!['foreground'] as Map?)?['name'] == 'sleep';
        }, 'the status, the turn, the title and sleep in front');
        await same('labels, a status, a turn, a title and a program in front');
        // Its time, which the events may not tell: when one came, here.
        final listed = (await client.terminal(agent)).since!;
        final applied = events.terminals().firstWhere((t) => t.address == agent);
        expect(
          applied.since!.difference(listed).inMilliseconds.abs(),
          lessThan(5000),
        );
        await client.request('terminal.kill', {'terminal': agent});
        await eventually(
          () async => !(await client.terminals()).any(
            (t) => t.address == agent && t.live,
          ),
          'the agent to end',
        );
        await same('a terminal that ended');
      } finally {
        await notes.cancel();
        await subscription.close();
      }
    });

    test('the live screen of a terminal: its screen, then its output, until '
        'it ends', () async {
      final shell = await client.run(['sh']);
      final t = await terminal(shell);
      final stream = PaneStream(
        () => hcScreenOpener(client.dial),
        shell,
        () => PaneSize(t.cols!, t.rows!),
        changes: ValueNotifier(0),
      )..running = true;
      String shown() => stream.view.value.text ?? '';
      try {
        await HcPaneApi(client).submit(
          shell,
          r'printf "live-%s\n" one',
          toAgent: false,
        );
        await eventually(
          () async => shown().contains('live-one'),
          'the output on the screen',
        );
        expect(stream.unavailable.value, isFalse);
        await client.request('terminal.kill', {'terminal': shell});
        await eventually(
          () async => stream.view.value.gone,
          'the terminal gone',
        );
      } finally {
        stream.dispose();
      }
    });

    test('answers an attach sent right behind the framed hello, before its '
        'reply', () async {
      final shell = await client.run(['sh']);
      final t = await terminal(shell);
      // HcScreenChannel writes the attach without waiting for the hello.
      final channel = await HcScreenChannel.open(
        client.dial,
        shell,
        PaneSize(t.cols!, t.rows!),
        const Duration(seconds: 5),
      );
      addTearDown(channel.close);
      final records = <ScreenRecord>[];
      channel.records.listen(records.add, onError: (_) {});
      await HcPaneApi(client).submit(
        shell,
        r'printf "piped-%s\n" ok',
        toAgent: false,
      );
      String text() => utf8.decode([
        for (final r in records)
          if (r is ScreenFrame) ...r.bytes,
      ], allowMalformed: true);
      await eventually(
        () async => text().contains('piped-ok'),
        'the output through the attach',
      );
    });

    test('says hello in generation 1', () {
      expect(client.hello.generation, HcClient.generation);
      expect(client.hello.version, isNotEmpty);
    });

    test(
      'the cache follows the layout, the terminals and their status',
      () async {
        final shell = await client.run(['sh']);
        final agent = await client.run([
        'sh',
        '-c',
        HcTestSession.agentScript,
      ]);
        await client.writeLayout([shell, agent]);
        final snapshots = <HerdrSnapshot>[];
        final cache = HcCache(client, onSnapshot: snapshots.add);
        addTearDown(cache.close);
        await cache.start();
        HerdrSnapshot last() => snapshots.last;
        expect(last().workspaces.single.label, 'work');
        expect(last().panes.map((p) => p.id), [shell, agent]);
        expect(last().agents, isEmpty);

        // A layout change comes as a doc event.
        await client.writeLayout([shell, agent], tabName: 'fix login');
        await until(
          () => last().tabs.single.label == 'fix login',
          'the rename',
        );

        // A status report comes as an event.
        await HcPaneApi(client).submit(
          agent,
          HcTestSession.report('working', msg: 'reading x.rs'),
          toAgent: false,
        );
        await until(
          () => last().agents.singleOrNull?.status == AgentStatus.working,
          'a working agent',
        );
        expect(last().agents.single.title, 'reading x.rs');
        expect(last().agents.single.displayAgent, 'demo');
      },
    );

    test('the cache finds the Claude Code session of an agent by the pid '
        'in front of its terminal, and the next one after /clear', () async {
      const id1 = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
      const id2 = '142989e8-15e1-4adb-9046-7d45cb8b3666';
      final config = Directory.systemTemp.createTempSync('claude-config');
      addTearDown(() => config.deleteSync(recursive: true));
      final agent = await client.run(['sh', '-c', HcTestSession.agentScript]);
      await client.writeLayout([agent]);
      await HcPaneApi(client).submit(
        agent,
        HcTestSession.report('idle', app: claudeCodeApp),
        toAgent: false,
      );
      int? pid;
      await eventually(() async {
        final t = await terminal(agent);
        pid = agentPid(t)?.pid;
        return pid != null;
      }, 'the Claude Code report');
      // The agent's own shell, not hc's holder.
      final cmdline = File('/proc/$pid/cmdline');
      if (cmdline.existsSync()) {
        expect(cmdline.readAsStringSync(), contains('stty -echo'));
      }
      void session(String id) => File('${config.path}/sessions/$pid.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({'pid': pid, 'sessionId': id}));
      session(id1);

      Future<Map<int, String>> lookup(List<int> pids) async {
        final r = await Process.run(
          'sh',
          ['-c', claudeSessionsCommand(pids)],
          environment: {'CLAUDE_CONFIG_DIR': config.path},
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return parseClaudeSessions(r.stdout as String, pids);
      }

      final snapshots = <HerdrSnapshot>[];
      final cache = HcCache(
        client,
        onSnapshot: snapshots.add,
        claudeSessions: lookup,
        sessionRefresh: const Duration(milliseconds: 100),
      );
      addTearDown(cache.close);
      await cache.start();
      String? shown() =>
          snapshots.last.panes.single.agentSession?.transcript?.id;
      await until(() => shown() == id1, 'the session');
      session(id2);
      await until(() => shown() == id2, 'the session after /clear');
    });

    test('the cache finds the Codex session of an agent by the files the '
        'process in front of its terminal holds', () async {
      if (!Directory('/proc/self/fd').existsSync()) {
        markTestSkipped('no /proc');
        return;
      }
      const id = '01a22ba5-ff88-7fe3-8ab3-c1e081b3acde';
      final home = Directory.systemTemp.createTempSync('codex-home');
      addTearDown(() => home.deleteSync(recursive: true));
      final lock = File('${home.path}/thread-writer-locks/$id.lock')
        ..createSync(recursive: true);
      final rollout = File(
        '${home.path}/sessions/2026/11/30/rollout-2026-11-30T09-50-28-$id.jsonl',
      )
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '{"type":"session_meta","payload":{"session_id":"$id","id":"$id",'
          '"source":"cli","thread_source":"user"}}\n',
        );
      // Codex run with --no-daemon holds both.
      final agent = await client.run([
        'sh',
        '-c',
        'exec 7<"\$1" 8<"\$2"; ${HcTestSession.agentScript}',
        'sh',
        lock.path,
        rollout.path,
      ]);
      await client.writeLayout([agent]);
      await HcPaneApi(client).submit(
        agent,
        HcTestSession.report('idle', app: 'codex'),
        toAgent: false,
      );

      Future<Map<int, String>> lookup(List<int> pids) async {
        final r = await Process.run('sh', ['-c', codexSessionsCommand(pids)]);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return parseCodexSessions(r.stdout as String, pids);
      }

      final snapshots = <HerdrSnapshot>[];
      final cache = HcCache(
        client,
        onSnapshot: snapshots.add,
        codexSessions: lookup,
        sessionRefresh: const Duration(milliseconds: 100),
      );
      addTearDown(cache.close);
      await cache.start();
      await until(
        () =>
            snapshots.lastOrNull?.panes.singleOrNull?.agentSession?.transcript ==
            (kind: AgentKind.codex, id: id),
        'the Codex session',
      );
    });

    test(
      'a finished turn nobody saw is done, until the app has seen it',
      () async {
        final agent = await client.run([
        'sh',
        '-c',
        HcTestSession.agentScript,
      ]);
        await client.writeLayout([agent]);
        await client.label(agent, {'herdr.seen': '0'});
        final api = HcPaneApi(client);
        await api.submit(
          agent,
          HcTestSession.report('working'),
          toAgent: false,
        );
        await api.submit(agent, HcTestSession.report('idle'), toAgent: false);
        Future<AgentStatus> status() async =>
            hcAgentStatus(await terminal(agent));
        await eventually(
          () async => await status() == AgentStatus.done,
          'a done agent',
        );
        await client.label(agent, {'herdr.seen': '1'});
        expect(await status(), AgentStatus.idle);
      },
    );

    test('markSeen raises the seen label to the turn, so done clears', () async {
      final agent = await client.run([
        'sh',
        '-c',
        HcTestSession.agentScript,
      ]);
      await client.writeLayout([agent]);
      final api = HcPaneApi(client);
      await api.submit(agent, HcTestSession.report('working'), toAgent: false);
      await api.submit(agent, HcTestSession.report('idle'), toAgent: false);
      await eventually(
        () async => (await terminal(agent)).turn == 1,
        'a finished turn',
      );
      // No label yet: markSeen writes it, so the terminal joins.
      await api.markSeen(agent, looking: () => true);
      final t = await terminal(agent);
      expect(t.labels[HcTerminal.seenLabel], '1');
      expect(hcAgentStatus(t), AgentStatus.idle);
    });

    test('a blocked agent refuses text', () async {
      final agent = await client.run([
        'sh',
        '-c',
        HcTestSession.agentScript,
      ]);
      final api = HcPaneApi(client);
      await api.submit(agent, HcTestSession.report('blocked'), toAgent: false);
      await eventually(
        () async => (await terminal(agent)).status?.state == 'blocked',
        'a blocked agent',
      );
      await expectLater(
        api.submit(agent, 'hello', toAgent: true),
        throwsA(
          isA<HerdrApiException>().having(
            (e) => e.code,
            'code',
            'agent_blocked',
          ),
        ),
      );
    });

    test('text for an agent that quit to its shell is not sent', () async {
      final shell = await client.run(['sh']);
      final api = HcPaneApi(client);
      await api.submit(
        shell,
        "sh -c '${HcTestSession.agentScript}'",
        toAgent: false,
      );
      await api.submit(shell, HcTestSession.report('idle'), toAgent: false);
      await eventually(
        () async => (await terminal(shell)).status?.state == 'idle',
        'an idle agent',
      );
      // End of input: the agent exits, and the shell is in front again.
      await api.keys(shell, ['ctrl+d']);
      await eventually(
        () async => (await terminal(shell)).status == null,
        'the status cleared',
      );
      await expectLater(
        api.submit(shell, r'echo LEAK_$((40+2))', toAgent: true),
        throwsA(
          isA<HerdrApiException>().having(
            (e) => e.code,
            'code',
            'agent_not_ready',
          ),
        ),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      final screen = await api.read(shell, source: ReadSource.visible);
      expect(screen.text, isNot(contains('LEAK_42')));
    });

    test('text and keys reach a shell, and its screen reads back', () async {
      final shell = await client.run(['sh']);
      final api = HcPaneApi(client);
      Future<String> screen() async =>
          (await api.read(shell, source: ReadSource.visible)).text;
      await api.submit(shell, r'echo HELLO_$((40+2))', toAgent: false);
      await eventually(
        () async => (await screen()).contains('HELLO_42'),
        'HELLO_42',
      );
      // Key names are lower case: 'K' presses k.
      for (final key in ['e', 'c', 'h', 'o', 'space', 'k', 'y', 'enter']) {
        await api.keys(shell, [key]);
      }
      var last = '';
      await eventually(
        () async => (last = await screen()).contains('\nky'),
        'ky',
      ).catchError((Object e) => fail('$e on the screen:\n$last'));
      // The key bar of the pane screen sends these names.
      await api.keys(shell, [
        'esc',
        'ctrl+c',
        'tab',
        'shift+tab',
        'up',
        'down',
        'left',
        'right',
        'enter',
        '1',
      ]);
      final history = await api.read(
        shell,
        source: ReadSource.recentUnwrapped,
        lines: 400,
      );
      expect(history.text, contains('HELLO_42'));
    });

    test('a deeper read holds the text view\'s read, with older lines above '
        'it, up to the end of the scrollback', () async {
      final shell = await client.run(['sh']);
      final api = HcPaneApi(client);
      await api.submit(
        shell,
        r'seq 1 3000; echo DONE_$((1+1))',
        toAgent: false,
      );
      await eventually(
        () async => (await api.read(
          shell,
          source: ReadSource.visible,
        )).text.contains('DONE_2'),
        'DONE_2',
      );
      Future<List<String>> read(int lines) async => (await api.read(
        shell,
        source: ReadSource.recentUnwrapped,
        lines: lines,
      )).text.split('\n');
      final shown = await read(PanePoller.historyLines);
      // The history asked for, and the screen.
      expect(shown.length, greaterThan(PanePoller.historyLines));
      final deeper = await read(historySteps.first);
      expect(deeper.length, greaterThanOrEqualTo(historySteps.first));
      expect(olderLines(shown, deeper), deeper.length - shown.length);
      expect(deeper.first.trim(), isNot('1'));
      // The rest, and fewer lines than asked for: the text view stops.
      final all = await read(historySteps[1]);
      expect(all.length, lessThan(historySteps[1]));
      expect(all, contains('1'));
      expect(olderLines(deeper, all), all.length - deeper.length);
    });

    test(
      'a start in a new space follows the agent in the Herdr app\'s '
      'wrapper: a program that is not installed fails with its error, one '
      'that runs starts',
      () async {
        for (final shell in [
          '/bin/sh',
          for (final s in ['/bin/bash', '/usr/bin/zsh', '/usr/bin/fish'])
            if (File(s).existsSync()) s,
        ]) {
          final fish = shell.endsWith('fish');
          for (final missing in [true, false]) {
            final commands = <String>[];
            String? launched;
            // The window's launch of the agent, as window.rs unix_agent_argv
            // makes it, with a stand-in for the agent.
            final control = HcSessionControl(
              client,
              herdrApp: (command, args) async {
                commands.add(command);
                if (command != 'space.new') return const {};
                final terminal = launched = await client.run([
                  shell,
                  '-ic',
                  fish
                      ? r'command $argv[2..]; exec $argv[1] -i'
                      : r'"$@"; exec "$0" -i',
                  shell,
                  ...missing ? ['claude-not-installed'] : ['sleep', '30'],
                ]);
                return {'space': 's1', 'tab': 'b1', 'terminal': terminal};
              },
              // Under fish only a status or the deadline tells a start.
              startDeadline: const Duration(seconds: 5),
            );
            final took = Stopwatch()..start();
            final start = control.createSpace(
              name: 'api',
              agent: AgentProgram.claude,
            );
            if (missing) {
              await expectLater(
                start,
                throwsA(
                  isA<HerdrAppException>().having(
                    (e) => e.message,
                    'message',
                    allOf(
                      startsWith('Claude Code ended at once:'),
                      contains('claude-not-installed'),
                    ),
                  ),
                ),
                reason: shell,
              );
              expect(commands, ['space.new'], reason: shell);
              await eventually(
                () async => !(await client.terminals()).any(
                  (t) => t.address == launched && t.live,
                ),
                'the shell of $shell killed',
              );
            } else {
              await start;
              expect(commands, ['space.new'], reason: shell);
              // Not the deadline: sleep in front is the start. Under fish
              // the wrapper stays in front, so only the deadline ends it.
              if (!fish) {
                expect(
                  took.elapsed,
                  lessThan(const Duration(seconds: 4)),
                  reason: shell,
                );
              }
            }
          }
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('a terminal that is not there is pane_not_found', () async {
      await expectLater(
        HcPaneApi(client).read('t999', source: ReadSource.visible),
        throwsA(
          isA<HerdrApiException>().having(
            (e) => e.code,
            'code',
            'pane_not_found',
          ),
        ),
      );
    });

    test('a send that the core holds holds up no other request', () async {
      // herdr-core waits up to 5 s for the output of a new terminal to
      // settle before it types into it; on one connection that held up
      // every request behind it. This output never settles, so the core
      // gives up after the wait.
      final shell = await client.run([
        'sh',
        '-c',
        'while :; do echo y; sleep 0.1; done',
      ]);
      final started = Stopwatch()..start();
      final send = expectLater(
        client.send(shell, 'x'),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'unavailable'),
        ),
      );
      await client.terminals();
      expect(await client.read(shell, lines: 0), isA<HcRead>());
      expect(started.elapsed, lessThan(const Duration(seconds: 1)));
      await send;
      expect(
        started.elapsed,
        greaterThan(const Duration(seconds: 3)),
        reason: 'the core no longer holds a send to a new terminal',
      );
    });
  });

  group('herdr-core over ssh', skip: skip ?? false, () {
    late TestSshd sshd;
    late SSHClient ssh;
    TestSshd? startedSshd;
    SSHClient? openSsh;

    setUpAll(() async {
      sshd = startedSshd = await TestSshd.start();
      ssh = openSsh = await sshd.connect();
    });
    tearDownAll(() async {
      openSsh?.close();
      await startedSshd?.stop();
    });

    test('finds the session socket through the remote shell', () async {
      final client = await connectHc(ssh, session: core.name);
      addTearDown(client.close);
      expect(client.hello.generation, 1);
      expect(await client.terminals(), isA<List<HcTerminal>>());
    });

    test("a shell's HC_SOCKET is the socket, whatever the session", () async {
      final other = await TestSshd.start(env: {'HC_SOCKET': core.socketPath});
      addTearDown(other.stop);
      final ssh = await other.connect();
      addTearDown(ssh.close);
      final client = await connectHc(ssh, session: 'shellherd-test-no-such-core');
      addTearDown(client.close);
      expect(client.hello.generation, 1);
    });

    test('the live screen streams over the SSH channel, past the credit a '
        'stream starts with', () async {
      final client = await connectHc(ssh, session: core.name);
      addTearDown(client.close);
      final shell = await client.run(['sh']);
      addTearDown(
        () => client.request('terminal.kill', {'terminal': shell}).then(
          (_) {},
          onError: (_) {},
        ),
      );
      final t = (await client.terminals()).singleWhere(
        (t) => t.address == shell,
      );
      final stream = PaneStream(
        () => hcScreenOpener(client.dial),
        shell,
        () => PaneSize(t.cols!, t.rows!),
        changes: ValueNotifier(0),
      )..running = true;
      addTearDown(stream.dispose);
      String shown() => stream.view.value.text ?? '';
      // About 290 KB: more than the 256 KiB a stream starts with, so it
      // stalls unless the app gives credit back.
      await HcPaneApi(client).submit(
        shell,
        r'seq 1 50000; printf "after-%s\n" seq',
        toAgent: false,
      );
      await eventually(
        () async => shown().contains('after-seq'),
        'the end of the output on the screen',
        within: const Duration(seconds: 20),
      );
      expect(shown(), contains('50000'));
      expect(stream.unavailable.value, isFalse);
      await client.request('terminal.kill', {'terminal': shell});
      await eventually(
        () async => stream.view.value.gone,
        'the terminal gone',
      );
    });

    test('no core names the socket it looked for', () async {
      await expectLater(
        connectHc(ssh, session: 'shellherd-test-no-such-core'),
        throwsA(
          isA<HerdrNoSocketException>()
              .having((e) => e.cause, 'cause', isA<SSHChannelOpenError>())
              .having(
                (e) => e.socketPath,
                'socketPath',
                endsWith('/herdr-core/shellherd-test-no-such-core.sock'),
              ),
        ),
      );
    });
  });

  // A core of its own, whose terminals have a HOME and PATH of the test's:
  // the login profile there puts a stand-in claude on the PATH, and no
  // real agent can start.
  group('starting an agent through herdr-core', skip: skip ?? false, () {
    late Directory home;
    late HcTestSession agentCore;
    late HcClient client;
    HcTestSession? started;

    setUpAll(() async {
      home = await Directory.systemTemp.createTemp('hc agent home');
      final bin = Directory('${home.path}/agent bin')..createSync();
      final claude = File('${bin.path}/claude')
        ..writeAsStringSync('#!/bin/sh\nexec sleep 30\n');
      Process.runSync('chmod', ['+x', claude.path]);
      File('${home.path}/.bash_profile').writeAsStringSync(
        // Set, not prepended: a system profile can add directories, where a
        // real agent could be.
        r'export PATH="$HOME/agent bin:/usr/bin:/bin"' '\n',
      );
      const path = '/usr/bin:/bin';
      for (final agent in ['claude', 'codex']) {
        final found = Process.runSync('sh', [
          '-c',
          'command -v $agent',
        ], environment: {'PATH': path});
        if (found.exitCode == 0) {
          fail('$agent is on $path: a test would start the real one');
        }
      }
      final hc = (Process.runSync('sh', ['-c', 'command -v hc']).stdout
              as String)
          .trim();
      agentCore = started = await HcTestSession.start(
        program: hc,
        environment: {'HOME': home.path, 'PATH': path, 'SHELL': '/bin/bash'},
      );
    });

    tearDownAll(() async {
      await started?.stop();
      await home.delete(recursive: true);
    });

    setUp(() async => client = await agentCore.connect());
    tearDown(() async {
      for (final t in await client.terminals()) {
        await client.request('terminal.kill', {'terminal': t.address});
      }
      await client.close();
    });

    test('an agent starts without the window, in a terminal of its space '
        'and folder, which the lists show in a tab of its own', () async {
      await client.writeLayout([]);
      final control = HcSessionControl(client);
      await control.startAgent('s1', AgentProgram.claude);
      final t = (await client.terminals()).single;
      expect(t.labels, {'herdr.space': 's1', 'herdr.seen': '0'});
      await eventually(
        () async => (await client.terminal(t.address)).foregroundArgv?.first ==
            'sleep',
        'the stand-in agent in front',
      );
      expect((await client.terminal(t.address)).cwd, '/tmp');
      final adopted = withAdopted(
        await client.layout(),
        await client.terminals(),
      );
      final tabs = adopted.spaces.single.tabs;
      expect(tabs.map((tab) => tab.terminals), [
        isEmpty,
        [t.address],
      ]);
    });

    test('an agent that is not installed fails with what its shell said, '
        'and its terminal ends', () async {
      await client.writeLayout([]);
      final control = HcSessionControl(client, startPoll: Duration.zero);
      await expectLater(
        control.startAgent('s1', AgentProgram.codex),
        throwsA(
          isA<HerdrAppException>().having(
            (e) => e.message,
            'message',
            allOf(startsWith('Codex ended at once:'), contains('codex')),
          ),
        ),
      );
      await eventually(
        () async => !(await client.terminals()).any((t) => t.live),
        'the shell killed',
      );
    });
  });
}
