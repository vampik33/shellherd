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
/// them). The agent reports as "demo", so no Claude Code transcript lookup
/// runs. Screenshots and logs go to `$SHELLHERD_VERIFY_OUT`.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shellherd/app.dart';
import 'package:shellherd/main.dart' as app;
import 'package:shellherd/notify/notify_control.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/secret_store.dart';
import 'package:xterm/xterm.dart';

import '../test/support/hc_test_session.dart';
import '../test/support/live_widgets.dart';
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

/// [part] in a text or rich text on the screen.
Finder showing(String part) => find.byWidgetPredicate(
  (w) =>
      (w is RichText && w.text.toPlainText().contains(part)) ||
      (w is Text && (w.data ?? '').contains(part)),
);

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
  final appLog = File('$out/app.log');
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

  /// The first line of notify.log that [match]es.
  Future<String> notified(bool Function(String) match, String what) async {
    for (var i = 0; i < 300; i++) {
      if (notifyLog.existsSync()) {
        for (final l in notifyLog.readAsLinesSync()) {
          if (match(l)) return l;
        }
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
      // The remote shell finds herdr's sockets under XDG_CONFIG_HOME, so the
      // default herdr session resolves inside the run's own dir. herdr-core's
      // fall back to /run/user/<uid>, the sandbox's own. (One entry only:
      // sshd keeps the first SetEnv line, and TestSshd writes one per entry.)
      final sshd = await TestSshd.start(env: {'XDG_CONFIG_HOME': config.path});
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
      final seeded = AppServices(
        dataDir: await getApplicationSupportDirectory(),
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
      await untilFound(tester, showing('agent-ready'));
      await untilFound(tester, find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'hello-run');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await untilFound(tester, showing('got hello-run'));
      await screenshot(tester, 'pane');

      await tester.pumpWidget(const SizedBox()); // closes the connections
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );
}
