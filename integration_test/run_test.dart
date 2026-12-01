/// The run check of the verify skill: the real app, from its own main(), on
/// the Linux desktop under Xvfb, in the verify sandbox. Run it only through
/// `.claude/skills/verify/verify.sh run`; the guard below refuses anything
/// else, because main() reads and writes the real app data and keyring.
///
/// It seeds a Herdr-app host through the real stores, boots main(), adds a
/// second host in the form (a real libsecret write), opens its terminal,
/// checks that a default herdr session finds no server, and follows an agent
/// of a throwaway herdr-core from "needs you" to working, through the
/// desktop notification it raises and takes back (notifications.py logs
/// them). That agent reports as "demo": it then finishes turns with its
/// pane open (marked seen, no notification) and closed ("is done"), is
/// opened by a click on its notification, and is closed from its pane.
/// A Claude Code agent and a Codex agent then show their chats, from
/// transcripts the test writes under the run's own CLAUDE_CONFIG_DIR and
/// CODEX_HOME. Last, hcbox is disconnected and opened again, and sshbox
/// removed. Screenshots and logs go to `$SHELLHERD_VERIFY_OUT`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shellherd/app.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_models.dart';
import 'package:shellherd/herdr/server_api.dart';
import 'package:shellherd/herdr/ui/herdr_screen.dart';
import 'package:shellherd/herdr/ui/pane_screen.dart';
import 'package:shellherd/main.dart' as app;
import 'package:shellherd/notify/notify_control.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/secret_store.dart';
import 'package:xterm/xterm.dart';

import '../test/support/fake_transcripts.dart';
import '../test/support/hc_test_session.dart';
import '../test/support/live_widgets.dart';
import '../test/support/poll.dart' show eventually;
import '../test/support/test_sshd.dart';

/// Why this process must not boot main(), or null when it runs in the verify
/// sandbox with its own data dir, runtime dir and session bus.
String? unsafe(Map<String, String> env, int uid) {
  final out = env['SHELLHERD_VERIFY_OUT'];
  if (out == null || !out.startsWith('/')) {
    return 'SHELLHERD_VERIFY_OUT is not set: run verify.sh run';
  }
  if (!(env['XDG_DATA_HOME'] ?? '').startsWith('$out/')) {
    return 'XDG_DATA_HOME is not under SHELLHERD_VERIFY_OUT';
  }
  if (!Directory('/run/shellherd-verify-box').existsSync()) {
    return 'not in the verify sandbox (no /run/shellherd-verify-box)';
  }
  final runtime = env['XDG_RUNTIME_DIR'] ?? '';
  for (final path in [
    if (runtime.isNotEmpty) ...[
      '$runtime/bus',
      '$runtime/herdr-core/default.sock',
    ],
    '/run/user/$uid/bus',
    '/run/user/$uid/herdr-core/default.sock',
  ]) {
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
      return '$path exists: the user\'s own session is reachable';
    }
  }
  return null;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final uid = int.parse(
    (Process.runSync('id', ['-u']).stdout as String).trim(),
  );
  final why = unsafe(env, uid);
  if (why != null) {
    // Fails before anything starts, with the reason as the test name.
    test('refused: $why', () => fail(why));
    return;
  }
  final out = env['SHELLHERD_VERIFY_OUT']!;
  // Made before main(), so that run-inspect can tell a log with nothing to
  // say from one that was never written.
  final appLog = File('$out/app.log')..writeAsStringSync('');
  final notifyLog = File('$out/notify.log');
  // The app's own messages, for run-inspect.
  final print = debugPrint;
  debugPrint = (message, {wrapWidth}) {
    appLog.writeAsStringSync('$message\n', mode: FileMode.append);
    print(message, wrapWidth: wrapWidth);
  };

  var shots = 0;
  Future<void> screenshot(WidgetTester tester, String name) async {
    await tester.pump();
    final file = '$out/shots/${(++shots).toString().padLeft(2, '0')}-$name.png';
    final r = await Process.run('timeout', [
      '10',
      'import',
      '-window',
      'root',
      file,
    ]);
    if (r.exitCode != 0) fail('import $file failed: ${r.stderr}');
  }

  List<String> notifyLines() =>
      notifyLog.existsSync() ? notifyLog.readAsLinesSync() : const [];

  /// The first line of notify.log from line [from] on that [match]es.
  Future<String> notified(
    bool Function(String) match,
    String what, {
    int from = 0,
  }) async {
    for (var i = 0; i < 300; i++) {
      for (final l in notifyLines().skip(from)) {
        if (match(l)) return l;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final got = notifyLog.existsSync() ? notifyLog.readAsStringSync() : '';
    fail(
      'no $what in notify.log within 30 s; it holds: ${got.isEmpty ? 'nothing' : got}',
    );
  }

  testWidgets(
    'the app from main(): hosts, terminal, Herdr app agent, notification',
    timeout: const Timeout(Duration(minutes: 3)),
    (tester) async {
      final user = env['USER']!;
      final config = await Directory('$out/remote-config')
          .create(recursive: true);
      final claude = await Directory('$out/claude').create(recursive: true);
      final codex = await Directory('$out/codex').create(recursive: true);
      // The remote shell finds herdr's sockets under XDG_CONFIG_HOME, so the
      // default herdr session resolves inside the run's own dir. herdr-core's
      // fall back to /run/user/<uid>, the sandbox's own. Claude Code's and
      // Codex's sessions, transcripts and commands are the run's own too.
      final sshd = await TestSshd.start(
        env: {
          'XDG_CONFIG_HOME': config.path,
          'CLAUDE_CONFIG_DIR': claude.path,
          'CODEX_HOME': codex.path,
        },
      );
      addTearDown(sshd.stop);
      final core = await HcTestSession.start();
      addTearDown(core.stop);
      final hc = await core.connect();
      addTearDown(hc.close);
      // An agent: it reports each line of [control] as its status, the way
      // an agent does (herdr-core takes no input for a blocked program), and
      // shows each line typed into it.
      final control = File('$out/agent-control')..writeAsStringSync('');
      final agent = await hc.run([
        'sh',
        '-c',
        r'stty -echo; printf "agent-ready\n"; '
            r'tail -n +1 -f "$0" | while IFS= read -r l; do printf "\033]7501;%s\007" "$l"; done & '
            r'while IFS= read -r l; do printf "got %s\n" "$l"; done',
        control.path,
      ]);
      void report(String state) => control.writeAsStringSync(
        '${HcTestSession.report(state, app: 'demo')}\n',
        mode: FileMode.append,
      );
      await hc.writeLayout([agent]);

      // 1. Seed through the real stores, as an earlier run of the app would.
      final dataDir = await getApplicationSupportDirectory();
      final seeded = AppServices(
        dataDir: dataDir,
        secrets: SecureSecretStore(),
      );
      final keyId = await seeded.keys.generate();
      await sshd.authorize(await seeded.keys.publicLine(keyId));
      await seeded.hosts.save(
        Host(
          id: 'hcbox',
          label: 'hcbox',
          address: '127.0.0.1',
          port: sshd.port,
          user: user,
          keyId: keyId,
          herdrKind: HerdrKind.herdrApp,
          herdrSession: core.name,
          notify: true,
        ),
      );

      // 2. Boot. main() returns once the watchers are set up.
      final booted = app.main();
      await untilFound(tester, find.byTooltip('Add host'));
      await untilFound(tester, find.text('hcbox'));
      await booted.timeout(
        const Duration(seconds: 20),
        onTimeout: () => fail('main() did not return within 20 s'),
      );
      await screenshot(tester, 'hosts');

      // 3. A host added in the form, with a key made in the app.
      await tester.tap(find.byTooltip('Add host'));
      await untilFound(tester, hostField('Label'));
      await tester.enterText(hostField('Label'), 'sshbox');
      await tester.enterText(hostField('Address'), '127.0.0.1');
      await tester.enterText(hostField('Port'), '${sshd.port}');
      await tester.enterText(hostField('User'), user);
      await tester.ensureVisible(find.text('Generate key'));
      await tester.pump();
      await tester.tap(find.text('Generate key'));
      await untilFound(tester, find.textContaining('ssh-ed25519 AAAA'));
      await sshd.authorize(
        tester.widget<SelectableText>(find.byType(SelectableText)).data!,
      );
      await screenshot(tester, 'form');
      await tester.tap(find.text('Save'));
      await untilGone(tester, hostField('Label'));
      await untilFound(tester, find.byTooltip('Terminal on sshbox'));
      // For run-inspect: sshbox is removed at the end, and with it what the
      // form saved.
      File('${dataDir.path}/hosts.json').copySync('$out/hosts-after-form.json');

      await tester.tap(find.byTooltip('Terminal on sshbox'));
      await untilFound(tester, find.text('Trust'));
      await tester.tap(find.text('Trust'));
      await untilFound(tester, find.widgetWithText(Chip, 'ssh'));
      final terminal = tester
          .widget<TerminalView>(find.byType(TerminalView))
          .terminal;
      terminal
        ..textInput("printf 'run%s\\n' ok")
        ..keyInput(TerminalKey.enter);
      await until(
        tester,
        () => terminal.buffer.getText().contains('runok'),
        'the output of printf in the terminal',
      );
      await screenshot(tester, 'terminal');
      await tester.pageBack();
      await untilGone(tester, find.byType(TerminalView));
      await untilFound(tester, find.byTooltip('Add host'));

      // Its default herdr session resolves under the throwaway config dir.
      await tester.tap(find.text('sshbox'));
      await untilFound(tester, find.widgetWithText(Chip, 'no herdr'));
      await tester.pageBack();
      await untilGone(tester, find.widgetWithText(Chip, 'no herdr'));
      await untilFound(tester, find.byTooltip('Add host'));

      // 4. The Herdr app. main() picked the in-app watchers only if the
      // notification server answered; the watcher of hcbox went live once its
      // key was trusted above. It alerts only on changes after that.
      final notify = tester
          .widget<ShellherdApp>(find.byType(ShellherdApp))
          .services
          .notify;
      if (notify is! InProcessNotify) {
        fail(
          'main() set up ${notify.runtimeType}, not the in-app watchers: no notifications',
        );
      }
      await until(
        tester,
        () => notify.hub.summary.value == 'hcbox: watching',
        'watcher of hcbox going live (it says "${notify.hub.summary.value}")',
        within: const Duration(seconds: 30),
      );
      report('blocked');
      final shown = await notified(
        (l) => l.startsWith('Notify '),
        'Notify for the blocked agent',
      );
      final desktopId = shown.split(' ')[1];
      await tester.tap(find.text('hcbox'));
      await untilFound(tester, find.widgetWithText(Chip, 'live'));
      await untilFound(tester, find.text('needs you'));
      await screenshot(tester, 'agents');
      if (notifyLog.readAsLinesSync().any((l) => l.startsWith('Close '))) {
        fail(
          'the notification was taken back while the agent still needs you: '
          '${notifyLog.readAsStringSync()}',
        );
      }

      // Back at work: the notification goes. (The app sends no text to a
      // blocked agent.)
      report('working');
      // The close of that notification, not of another id.
      await notified(
        (l) => l == 'Close $desktopId',
        'Close of notification $desktopId after the agent went back to work',
      );
      await untilFound(tester, find.text('working'));

      await tester.tap(find.text('work › 1').first);
      await untilFound(
        tester,
        find.textContaining('agent-ready', findRichText: true),
      );
      await untilFound(tester, find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'hello-run');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await untilFound(
        tester,
        find.textContaining('got hello-run', findRichText: true),
      );
      await screenshot(tester, 'pane');

      Future<HcTerminal> coreTerminal(String address) async =>
          (await hc.terminals()).singleWhere((t) => t.address == address);

      /// Pumps until [check] of what herdr-core says holds.
      Future<void> untilCore(Future<bool> Function() check, String what) =>
          eventually(
            () async {
              await tester.pump();
              return check();
            },
            what,
            within: const Duration(seconds: 20),
          );

      /// Back to the host list, once the screen of hcbox is gone: until then
      /// its pane counts as shown, and does not notify.
      Future<void> backToHosts() async {
        await tester.pageBack();
        await untilGone(tester, find.byType(HerdrScreen, skipOffstage: false));
        await untilFound(tester, find.byTooltip('Add host'));
      }

      /// Reports working, then idle; the turn that ended. [atWork] runs
      /// while the agent works.
      Future<int> finishTurn({Future<void> Function()? atWork}) async {
        final before = (await coreTerminal(agent)).turn;
        report('working');
        await untilCore(
          () async => (await coreTerminal(agent)).status?.state == 'working',
          'the agent at work',
        );
        await atWork?.call();
        report('idle');
        await untilCore(
          () async => (await coreTerminal(agent)).turn > before,
          'the end of turn ${before + 1}',
        );
        return (await coreTerminal(agent)).turn;
      }

      // 5. A turn that ends with the pane open is seen: the app marks it on
      // the core, and nothing notifies.
      final paneOpen = notifyLines().length;
      final seenTurn = await finishTurn();
      await untilCore(
        () async => (await coreTerminal(agent)).seen == seenTurn,
        'herdr.seen at turn $seenTurn',
      );
      // The watcher, on its own link, may still be on its way to that turn.
      // A marker agent that blocks after it comes to the watcher in a later
      // snapshot; its Close later still. The notifier orders calls only per
      // notification, so a Notify for the turn can still land after that
      // Close: the log is read once, here, and the next check counts every
      // Notify after this read.
      final marker = await hc.run(['sh', '-c', HcTestSession.agentScript]);
      await HcPaneApi(hc).submit(
        marker,
        HcTestSession.report('blocked', app: 'marker'),
        toAgent: false,
      );
      final markerShown = await notified(
        (l) => l.startsWith('Notify ') && l.contains(' marker needs you'),
        'Notify for the marker agent',
        from: paneOpen,
      );
      await hc.request('terminal.kill', {'terminal': marker});
      await notified(
        (l) => l == 'Close ${markerShown.split(' ')[1]}',
        'Close of the marker agent\'s notification once it ended',
        from: paneOpen,
      );
      final beforeLeaving = notifyLines();
      final whileOpen = beforeLeaving
          .skip(paneOpen)
          .where((l) => l.startsWith('Notify ') && l != markerShown);
      if (whileOpen.isNotEmpty) {
        fail('a turn that ended with its pane open notified: $whileOpen');
      }

      // One that ends with the screen of hcbox open but not the pane is
      // done, and notifies, once.
      final left = beforeLeaving.length;
      await backToHosts();
      await tester.tap(find.text('hcbox'));
      await untilFound(tester, find.text('Pick a pane'));
      await untilFound(tester, find.text('work › 1'));
      await finishTurn(
        // Until the screen shows the work: the watcher reads after the same
        // event and debounce, so it saw the work too. A finish it took for
        // the idle it already counted while the pane was open (agentChanges)
        // would not notify.
        atWork: () => untilFound(tester, find.text('working')),
      );
      final done = await notified(
        (l) => l.startsWith('Notify '),
        'Notify for the turn that ended with the pane closed',
        from: left,
      );
      if (!done.contains(' demo is done | hcbox')) {
        fail('the notification of a finished turn says: $done');
      }
      final doneId = done.split(' ')[1];
      // Opening the pane takes it back.
      await tester.tap(find.text('work › 1').first);
      await notified(
        (l) => l == 'Close $doneId',
        'Close of notification $doneId once its pane was open',
        from: left,
      );
      if (notifyLines().skip(left).where((l) => l.startsWith('Notify ')).length
          case final n when n != 1) {
        fail(
          '$n notifications for one finished turn: ${notifyLog.readAsStringSync()}',
        );
      }

      // 6. A click on the notification of a blocked agent opens its pane.
      await backToHosts();
      final asking = notifyLines().length;
      report('blocked');
      final ask = await notified(
        (l) => l.startsWith('Notify '),
        'Notify for the agent blocked again',
        from: asking,
      );
      final askId = ask.split(' ')[1];
      final click = await Process.run('gdbus', [
        'call',
        '--session',
        '--dest',
        'org.freedesktop.Notifications',
        '--object-path',
        '/org/freedesktop/Notifications',
        '--method',
        'io.github.vampik33.shellherd.Verify.Invoke',
        askId,
      ]);
      if (click.exitCode != 0) fail('the click failed: ${click.stderr}');
      await notified(
        (l) => l == 'Invoke $askId',
        'the click on notification $askId',
        from: asking,
      );
      await untilFound(
        tester,
        find.byWidgetPredicate((w) => w is PaneScreen && w.paneId == agent),
      );

      // 7. Closing the agent from its pane ends its terminal. The Herdr app
      // needs no window for that.
      await untilFound(tester, find.byTooltip('Close agent'));
      await tester.tap(find.byTooltip('Close agent'));
      await untilFound(
        tester,
        find.widgetWithText(FilledButton, 'Close agent'),
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Close agent'));
      await untilGone(tester, find.byType(PaneScreen));
      await untilFound(tester, find.text('No agents are running.'));
      await untilCore(
        () async =>
            !(await hc.terminals()).any((t) => t.address == agent && t.live),
        'the end of the terminal of the closed agent',
      );

      /// Starts [script] in a terminal, in [project], with [args] as its
      /// $1 on; its address and the pid of the shell in front of it.
      final project = await Directory('$out/project').create();
      Future<(String, int)> startAgent(
        String script, [
        List<String> args = const [],
      ]) async {
        final address = await hc.run([
          'sh',
          '-c',
          'cd "\$0" && $script',
          project.path,
          ...args,
        ]);
        int? pid;
        await untilCore(() async {
          pid = (await coreTerminal(address)).foregroundPid;
          final cmdline = File('/proc/$pid/cmdline');
          return pid != null &&
              cmdline.existsSync() &&
              cmdline.readAsStringSync().contains('stty -echo');
        }, 'the shell in front of $address');
        return (address, pid!);
      }

      // 8. A Claude Code agent's chat, from its transcript: the reply, then
      // the thinking and tool calls the switch shows, and a command of the
      // run's CLAUDE_CONFIG_DIR in the slash menu.
      const claudeId = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
      File('${claude.path}/commands/run-check.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('---\ndescription: a command of the run\n---\n');
      File('${claude.path}/projects/-run/$claudeId.jsonl')
        ..createSync(recursive: true)
        ..writeAsBytesSync(
          transcriptFile([
            claudeUser('check the run', uuid: 'u1'),
            claudeAssistant([
              {'type': 'thinking', 'thinking': 'run-thinking'},
              claudeToolUse('toolu_run', 'Bash', {
                'command': 'true',
                'description': 'run-tool-call',
              }),
            ], uuid: 'a1'),
            claudeUser([claudeToolResult('toolu_run', 'ok')], uuid: 'u2'),
            claudeAssistant([claudeText('run-reply')], id: 'msg_2', uuid: 'a2'),
          ]),
        );
      final (claudeAgent, claudePid) = await startAgent(
        HcTestSession.agentScript,
      );
      // Claude Code's file of the session of its process, before the app
      // looks for it.
      File('${claude.path}/sessions/$claudePid.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({'pid': claudePid, 'sessionId': claudeId}),
        );
      await hc.writeLayout([claudeAgent]);
      await HcPaneApi(hc).submit(
        claudeAgent,
        HcTestSession.report('idle', app: claudeCodeApp),
        toAgent: false,
      );
      await untilFound(tester, find.text('work › 1'));
      await tester.tap(find.text('work › 1').first);
      await untilFound(
        tester,
        find.textContaining('run-reply', findRichText: true),
        within: const Duration(seconds: 20),
      );
      if (find
              .textContaining('run-tool-call', findRichText: true)
              .evaluate()
              .isNotEmpty ||
          find.text('Thinking').evaluate().isNotEmpty) {
        fail('the chat shows a tool call or thinking before the switch');
      }
      await tester.tap(find.byTooltip('Show thinking and tool calls'));
      await untilFound(
        tester,
        find.textContaining('run-tool-call', findRichText: true),
      );
      // The thinking row shows its text on a tap.
      await untilFound(tester, find.text('Thinking'));
      await tester.tap(find.text('Thinking'));
      await untilFound(
        tester,
        find.textContaining('run-thinking', findRichText: true),
      );
      final settings = File('${dataDir.path}/settings.json');
      await until(tester, () {
        try {
          return (jsonDecode(settings.readAsStringSync())
                  as Map<String, Object?>)['chat_details'] ==
              true;
        } on Object {
          return false;
        }
      }, 'chat_details true in settings.json');
      await tester.enterText(find.byType(TextField), '/');
      await untilFound(
        tester,
        find.textContaining('/run-check', findRichText: true),
        within: const Duration(seconds: 20),
      );
      await screenshot(tester, 'chat');
      await tester.enterText(find.byType(TextField), '');

      // A Codex agent's chat, from the rollout its process holds open with
      // its thread lock, as `codex --no-daemon` does.
      const codexId = '01a22ba5-ff88-7fe3-8ab3-c1e081b3acde';
      final lock = File('${codex.path}/thread-writer-locks/$codexId.lock')
        ..createSync(recursive: true);
      final rollout =
          File(
              '${codex.path}/sessions/2026/11/30/'
              'rollout-2026-11-30T09-50-28-$codexId.jsonl',
            )
            ..createSync(recursive: true)
            ..writeAsBytesSync(
              transcriptFile([
                codexLine('session_meta', {
                  'session_id': codexId,
                  'id': codexId,
                  'source': 'cli',
                  'thread_source': 'user',
                }),
                codexUser([('check the run', 'user')], marked: false),
                codexReply('run-codex-reply'),
              ]),
            );
      final (codexAgent, _) = await startAgent(
        'exec 7<"\$1" 8<"\$2"; ${HcTestSession.agentScript}',
        [lock.path, rollout.path],
      );
      await hc.writeLayout([claudeAgent, codexAgent]);
      await HcPaneApi(hc).submit(
        codexAgent,
        HcTestSession.report('idle', app: 'codex'),
        toAgent: false,
      );
      await untilFound(tester, find.text('codex'));
      await tester.tap(find.text('codex').last);
      await untilFound(
        tester,
        find.textContaining('run-codex-reply', findRichText: true),
        within: const Duration(seconds: 20),
      );
      await screenshot(tester, 'codex');

      // 9. Disconnect stops the watcher of hcbox; opening the host again
      // starts it.
      final hostsFile = File('${dataDir.path}/hosts.json');
      Map<String, Object?>? saved(String label) {
        try {
          final hosts =
              (jsonDecode(hostsFile.readAsStringSync())
                      as Map<String, Object?>)['hosts']!
                  as List<Object?>;
          return hosts.cast<Map<String, Object?>>().singleWhere(
            (h) => h['label'] == label,
          );
        } on Object {
          return null;
        }
      }

      // The lists of hcbox's last screen, saved when it closed while live;
      // a disconnect deletes them.
      final savedLists = File('${dataDir.path}/snapshots/hcbox.json');
      await until(
        tester,
        savedLists.existsSync,
        'the lists of hcbox saved, by a screen that closed or once quiet',
      );
      await tester.tap(find.byTooltip('Disconnect'));
      await untilFound(tester, find.byTooltip('Add host'));
      await until(
        tester,
        () => notify.hub.count == 0 && saved('hcbox')?['disconnected'] == true,
        'the watcher of hcbox stopped and hcbox saved as disconnected',
      );
      await until(
        tester,
        () => !savedLists.existsSync(),
        'the saved lists of hcbox deleted by the disconnect',
      );
      await tester.tap(find.text('hcbox'));
      await untilFound(tester, find.widgetWithText(Chip, 'live'));
      await until(
        tester,
        () =>
            notify.hub.summary.value == 'hcbox: watching' &&
            saved('hcbox')?['disconnected'] == false,
        'watcher of hcbox going live again',
        within: const Duration(seconds: 30),
      );
      await backToHosts();
      await until(
        tester,
        savedLists.existsSync,
        'the lists of hcbox saved again when its screen closed',
      );

      // 10. Removing sshbox deletes its key from the keyring and keeps the
      // server key, which hcbox uses too.
      final sshboxKey = saved('sshbox')?['keyId'];
      final secrets = SecureSecretStore();
      if (sshboxKey is! String ||
          await secrets.read('ssh-key.$sshboxKey') == null) {
        fail('no key of sshbox ($sshboxKey) in the keyring');
      }
      await tester.tap(find.byTooltip('Edit sshbox'));
      // Off while the form reads the host's key from the keyring: a tap
      // then does nothing.
      await untilFound(
        tester,
        find.byWidgetPredicate(
          (w) =>
              w is IconButton && w.tooltip == 'Remove host' && w.onPressed != null,
        ),
      );
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.widgetWithText(FilledButton, 'Remove'));
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await untilFound(tester, find.byTooltip('Add host'));
      await untilGone(tester, find.text('sshbox'));
      if (await secrets.read('ssh-key.$sshboxKey') != null) {
        fail('the key of sshbox is still in the keyring');
      }
      if (await secrets.read('ssh-key.$keyId') == null) {
        fail('the key of hcbox went with sshbox');
      }
      final trusted = jsonDecode(
        File('${dataDir.path}/known_hosts.json').readAsStringSync(),
      ) as Map<String, Object?>;
      if (trusted[KnownHosts.entryOf('127.0.0.1', sshd.port)] == null) {
        fail('the server key went with sshbox: $trusted');
      }

      await tester.pumpWidget(const SizedBox()); // closes the connections
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );
}
