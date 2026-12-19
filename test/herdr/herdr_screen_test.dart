/// The herdr lists and the link banners, with a fake server. On the real
/// clock, because the connection uses real timers.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/agent_programs.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/installed_agents.dart';
import 'package:shellherd/herdr/server_api.dart';
import 'package:shellherd/herdr/snapshot_store.dart';
import 'package:shellherd/herdr/ui/herdr_lists.dart';
import 'package:shellherd/herdr/ui/herdr_screen.dart';
import 'package:shellherd/herdr/ui/pane_screen.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/ui/palette.dart';

import '../support/fake_herdr.dart';
import '../support/fake_snapshots.dart';
import '../support/fake_transcripts.dart';
import '../support/live_widgets.dart';

Map<String, Object?> _busySession() => fakeSnapshot(
  workspaces: [
    fakeWorkspace('w1', 1, 'api', 'blocked', panes: 2),
    fakeWorkspace('w2', 2, 'notes', 'idle'),
  ],
  tabs: [fakeTab('w1', 'server', 'blocked'), fakeTab('w2', 'one', 'idle')],
  panes: [
    fakePane('w1:p1', 'w1', 'blocked', {'agent': 'claude', 'cwd': '/srv/api'}),
    fakePane('w1:p2', 'w1', 'working', {'label': 'my pane', 'agent': 'codex'}),
    fakePane('w2:p1', 'w2', 'idle', {}),
  ],
  agents: [
    fakeAgent('w1:p4', 'w1', 'idle', {'agent': 'opencode'}),
    fakeAgent('w1:p3', 'w1', 'working', {'name': 'reviewer', 'agent': 'claude'}),
    fakeAgent('w1:p2', 'w1', 'done', {
      'display_agent': 'Codex CLI',
      'agent': 'codex',
    }),
    fakeAgent('w1:p1', 'w1', 'blocked', {
      'agent': 'claude',
      'title': 'Allow edit?',
    }),
  ],
);

/// The busy session with the agents of [panes] pinned.
Map<String, Object?> _pinnedIn(Set<String> panes) {
  final session = _busySession();
  for (final a in session['agents']! as List<Map<String, Object?>>) {
    if (panes.contains(a['pane_id'])) a['pinned'] = true;
  }
  return session;
}

/// A herdr whose one pane runs a Claude Code session.
Map<String, Object?> _claudeSession() => fakeSnapshot(
  workspaces: [fakeWorkspace('w1', 1, 'api', 'working')],
  tabs: [fakeTab('w1', 'server', 'working')],
  panes: [
    fakePane('w1:p1', 'w1', 'working', {
      'agent': 'claude',
      'agent_session': {
        'source': 'herdr:claude',
        'agent': 'claude',
        'kind': 'id',
        'value': 's1',
      },
    }),
  ],
  agents: [
    fakeAgent('w1:p1', 'w1', 'working', {'name': 'chatty'}),
  ],
);

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  Host hostWith({String label = 'box', String? herdrSession}) => Host(
    id: 'h',
    label: label,
    address: 'pc',
    user: 'me',
    keyId: 'k',
    herdrSession: herdrSession,
  );
  final host = hostWith();
  const key = HostKey('ssh-ed25519', 'SHA256:x');
  late List<FutureOr<FakeLink> Function()> script;
  late List<FakeLink> links;
  late int terminals;
  late int disconnectPresses;
  late int connections;

  setUp(() {
    script = [];
    links = [];
    terminals = 0;
    disconnectPresses = 0;
    connections = 0;
  });

  FakeLink Function() failing(Object error) =>
      () => throw error;

  /// With [below], the screen opens over a first route that shows it, as
  /// over the host list in the app.
  Future<void> pumpScreen(
    WidgetTester tester, {
    Host? on,
    String? openPane,
    void Function(String paneId, bool shown)? onPaneShown,
    String? below,
    SnapshotStore? snapshots,
  }) async {
    final screen = HerdrScreen(
      host: on ?? host,
      snapshots: snapshots,
      openPane: openPane,
      onPaneShown: onPaneShown,
      createConnection: () {
        connections++;
        return HerdrConnection(
          () async {
            final next = await (script.isNotEmpty
                ? script.removeAt(0)
                : () => FakeLink(_busySession()))();
            links.add(next);
            return next.open;
          },
          backoff: (_) => const Duration(minutes: 1),
          debounce: const Duration(milliseconds: 1),
        );
      },
      onTerminal: () => terminals++,
      onDisconnect: () => disconnectPresses++,
    );
    if (below == null) {
      await tester.pumpWidget(MaterialApp(home: screen));
      return;
    }
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: Text(below)),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => screen),
      ),
    );
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Finder chip(String label) => find.widgetWithText(Chip, label);
  Finder nav(String label) => find.widgetWithText(NavigationDestination, label);

  double opacityOf(WidgetTester tester, String text) => tester
      .widget<Opacity>(
        find
            .ancestor(of: find.text(text), matching: find.byType(Opacity))
            .first,
      )
      .opacity;

  Future<void> live(WidgetTester tester) => untilFound(tester, chip('live'));

  /// Picks [label] in the open new-space dialog's agent menu, which
  /// starts at Claude Code.
  Future<void> chooseAgent(WidgetTester tester, String label) async {
    await untilFound(tester, find.text('Claude Code'));
    await tester.tap(find.text('Claude Code'));
    await until(tester, () => find.text(label).evaluate().isNotEmpty, 'the menu');
    await tester.tap(find.text(label).last);
    // Until the menu has gone, its barrier takes the taps.
    await until(
      tester,
      () => find.text('Create').hitTestable().evaluate().isNotEmpty,
      'the menu closed',
    );
  }

  /// Picks [item] in the menu of the list row [row].
  Future<void> pick(WidgetTester tester, String row, String item) async {
    await tester.tap(find.byTooltip('Actions for $row'));
    await untilFound(tester, find.text(item));
    await tester.tap(find.text(item));
    await tester.pump();
  }

  /// The option [label] of the open picker.
  Finder pickerOption(String label) => find.descendant(
    of: find.byType(SimpleDialog),
    matching: find.text(label),
  );

  /// Picks [agent] in the open new-agent picker, once it offers it.
  Future<void> chooseInPicker(WidgetTester tester, String agent) async {
    final option = pickerOption(agent);
    await untilFound(tester, option);
    await tester.tap(option);
    await tester.pump();
  }

  /// Presses [action] in the confirm dialog.
  Future<void> confirm(WidgetTester tester, String action) async {
    final button = find.widgetWithText(FilledButton, action);
    await untilFound(tester, button);
    await tester.tap(button);
    await tester.pump();
  }

  testWidgets('shows the agents that need attention first', (tester) async {
    await pumpScreen(tester);
    await live(tester);

    double y(Finder f) => tester.getTopLeft(f).dy;
    final blocked = find.text('claude');
    final done = find.text('Codex CLI');
    final working = find.text('reviewer');
    final idle = find.text('opencode');
    expect(y(find.text('needs you')), lessThan(y(blocked)));
    expect(y(blocked), lessThan(y(done)));
    expect(y(done), lessThan(y(find.text('reviewer'))));
    expect(y(working), lessThan(y(idle)));
    expect(find.text('Allow edit?'), findsOneWidget, reason: 'the title');
    expect(find.text('done'), findsOneWidget, reason: 'no title: the state');
    expect(find.text('api › server'), findsNWidgets(4));
    await close(tester);
  });

  testWidgets('each row has the dot of its state', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    final dots = tester.widgetList<StatusDot>(find.byType(StatusDot));
    expect(dots.map((d) => d.status), [
      AgentStatus.blocked,
      AgentStatus.done,
      AgentStatus.working,
      AgentStatus.idle,
    ]);
    await close(tester);
  });

  testWidgets('spaces shows workspaces, tabs and panes', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(nav('spaces'));
    await tester.pump();

    double y(Finder f) => tester.getTopLeft(f).dy;
    expect(y(find.text('api')), lessThan(y(find.text('server'))));
    expect(y(find.text('server')), lessThan(y(find.text('claude'))));
    expect(y(find.text('claude')), lessThan(y(find.text('my pane'))));
    expect(y(find.text('my pane')), lessThan(y(find.text('notes'))));
    expect(find.text('2 panes'), findsOneWidget);
    expect(find.text('1 pane'), findsOneWidget);
    expect(find.text('/srv/api'), findsOneWidget);
    expect(find.text('w2:p1'), findsOneWidget, reason: 'no name: the id');
    await close(tester);
  });

  testWidgets('a pushed event updates the list', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    final herdr = links.single.herdr;
    herdr.snapshotJson = fakeSnapshot(
      workspaces: [fakeWorkspace('w1', 1, 'api', 'working')],
      tabs: [fakeTab('w1', 'server', 'working')],
      panes: [fakePane('w1:p9', 'w1', 'working', {})],
      agents: [
        fakeAgent('w1:p9', 'w1', 'working', {'agent': 'fresh'}),
      ],
    );
    herdr.push();
    await untilFound(tester, find.text('fresh'));
    expect(find.text('reviewer'), findsNothing);
    await close(tester);
  });

  testWidgets('an empty session says so', (tester) async {
    script.add(() => FakeLink(fakeSnapshot()));
    await pumpScreen(tester);
    await live(tester);
    expect(find.text('No agents are running.'), findsOneWidget);
    await tester.tap(nav('spaces'));
    await tester.pump();
    expect(find.text('No spaces yet.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a drop keeps the list dimmed, and Now reconnects', (
    tester,
  ) async {
    await pumpScreen(tester);
    await live(tester);
    expect(opacityOf(tester, 'reviewer'), 1);

    expect(find.textContaining('As of'), findsNothing);

    links.single.done.complete();
    await untilFound(tester, find.textContaining('Retrying in'));
    expect(find.text('reviewer'), findsOneWidget);
    expect(opacityOf(tester, 'reviewer'), lessThan(1));
    expect(find.textContaining('As of '), findsOneWidget);
    expect(chip('retrying'), findsOneWidget);

    await tester.tap(find.text('Now'));
    await live(tester);
    expect(links, hasLength(2));
    expect(opacityOf(tester, 'reviewer'), 1);
    expect(find.textContaining('Retrying'), findsNothing);
    await close(tester);
  });

  testWidgets('a dimmed list counts the ages to the time it is as of', (
    tester,
  ) async {
    final since = DateTime.now().subtract(const Duration(minutes: 4));
    script.add(
      () => FakeLink(
        fakeSnapshot(
          workspaces: [fakeWorkspace('w1', 1, 'api', 'working')],
          tabs: [fakeTab('w1', 'server', 'working')],
          agents: [
            fakeAgent('w1:p1', 'w1', 'working', {
              'name': 'reviewer',
              'status_ms': since.millisecondsSinceEpoch,
            }),
          ],
        ),
      ),
    );
    addTearDown(() => listClock = DateTime.now);
    await pumpScreen(tester);
    await live(tester);
    expect(find.text(' · 4 min'), findsOneWidget);

    // Hours on: a current list would say so.
    listClock = () => DateTime.now().add(const Duration(hours: 3));
    links.single.done.complete();
    await untilFound(tester, find.textContaining('As of '));
    expect(find.text(' · 4 min'), findsOneWidget);
    await close(tester);
  });

  testWidgets('while the next attempt runs, it says it retries', (
    tester,
  ) async {
    final attempt = Completer<FakeLink>();
    script
      ..add(failing(SshNetworkException(host, 'no route')))
      ..add(() => attempt.future);
    await pumpScreen(tester);
    await untilFound(tester, find.text('No link. Retrying in 60 s.'));
    await tester.tap(find.text('Now'));
    await untilFound(tester, find.text('No link. Retrying…'));
    expect(find.textContaining('no route'), findsOneWidget);
    expect(find.text('Now'), findsNothing);
    attempt.complete(FakeLink(_busySession()));
    await live(tester);
    await close(tester);
  });

  testWidgets('the countdown goes down', (tester) async {
    script.add(failing(SshNetworkException(host, 'no route')));
    await pumpScreen(tester);
    await untilFound(tester, find.text('No link. Retrying in 60 s.'));
    await untilFound(tester, find.text('No link. Retrying in 59 s.'));
    expect(find.textContaining('no route'), findsOneWidget);
    await close(tester);
  });

  testWidgets('no server says so, and Retry finds a later one', (tester) async {
    script.add(
      failing(
        HerdrNoSocketException(
          '/home/u/.config/herdr/herdr.sock',
          'ping',
          SSHChannelOpenError(2, 'dial unix socket: ssh-monitor: dial'),
        ),
      ),
    );
    await pumpScreen(tester);
    await untilFound(tester, find.text('herdr is not running on box.'));
    expect(
      find.text('herdr socket not found at /home/u/.config/herdr/herdr.sock'),
      findsOneWidget,
    );
    expect(find.textContaining('ssh-monitor'), findsNothing);
    expect(chip('no herdr'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('Retry'));
    await live(tester);
    expect(find.text('herdr is not running on box.'), findsNothing);
    await close(tester);
  });

  testWidgets('no Herdr app says so by its name', (tester) async {
    script.add(
      failing(
        HerdrNoSocketException(
          '/run/user/1000/herdr-core/default.sock',
          'hello',
          SSHChannelOpenError(2, 'x'),
        ),
      ),
    );
    await pumpScreen(
      tester,
      on: Host(
        id: 'h',
        label: 'box',
        address: 'pc',
        user: 'me',
        keyId: 'k',
        herdrKind: HerdrKind.herdrApp,
      ),
    );
    await untilFound(tester, find.text('Herdr app is not running on box.'));
    expect(
      find.text(
        'herdr socket not found at /run/user/1000/herdr-core/default.sock',
      ),
      findsOneWidget,
    );
    await close(tester);
  });

  testWidgets('a changed key shows both keys and offers no retry', (
    tester,
  ) async {
    const other = HostKey('ssh-ed25519', 'SHA256:other');
    script.add(failing(SshHostKeyChanged(host, key, other)));
    await pumpScreen(tester);
    await untilFound(tester, find.text('The host key of pc changed.'));
    expect(find.textContaining('SHA256:other'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(chip('failed'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a refused login offers a retry', (tester) async {
    script.add(failing(SshAuthFailed(host, 'no')));
    await pumpScreen(tester);
    await untilFound(
      tester,
      find.text('The server refused the key for me@pc.'),
    );
    await tester.tap(find.text('Retry'));
    await live(tester);
    await close(tester);
  });

  testWidgets('an unreadable server says so', (tester) async {
    script.add(failing(const HerdrProtocolException('bad field')));
    await pumpScreen(tester);
    await untilFound(
      tester,
      find.text('herdr on box sent something this app cannot read.'),
    );
    expect(find.textContaining('bad field'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a session name the server cannot have says so, with no retry', (
    tester,
  ) async {
    script.add(
      failing(
        ArgumentError.value('a/b', 'session', 'not a herdr session name'),
      ),
    );
    await pumpScreen(tester);
    await untilFound(
      tester,
      find.text('The session set for box is not a valid herdr session name.'),
    );
    expect(find.textContaining('not a herdr session name'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(chip('failed'), findsOneWidget);
    await close(tester);
  });

  testWidgets('terminal opens the terminal and keeps the tab', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(nav('terminal'));
    await tester.pump();
    expect(terminals, 1);
    expect(find.text('reviewer'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the title shows the herdr session', (tester) async {
    await pumpScreen(tester, on: hostWith(herdrSession: 'work'));
    await live(tester);
    expect(find.text('box · work'), findsOneWidget);
    await close(tester);
  });

  testWidgets('building the screen again keeps its connection', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await pumpScreen(tester);
    await tester.pump();
    expect(connections, 1);
    expect(chip('live'), findsOneWidget);
    expect(links.single.closed, isFalse);
    await close(tester);
  });

  testWidgets('a tap on an agent opens its pane', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(find.text('reviewer'));
    await untilFound(tester, find.byType(PaneScreen));
    expect(
      tester.widget<PaneScreen>(find.byType(PaneScreen)).paneId,
      'w1:p3',
    );
    // A herdr pane opens on the exact screen; without a stream it reads.
    expect(tester.widget<PaneScreen>(find.byType(PaneScreen)).exactFirst, isTrue);
    await until(tester, () => links.single.herdr.reads.isNotEmpty, 'a read');
    expect(links.single.herdr.reads.first['pane_id'], 'w1:p3');
    expect(links.single.herdr.reads.first['source'], 'visible');
    await close(tester);
  });

  testWidgets('the pane of a Claude Code session opens on its chat', (
    tester,
  ) async {
    final transcripts = FakeTranscripts();
    script.add(() => FakeLink(_claudeSession(), null, transcripts.open));
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(find.text('chatty'));
    await until(tester, () => transcripts.opened.isNotEmpty, 'a read');
    transcripts.last.file([claudeUser('from the chat')]);
    await untilFound(tester, find.textContaining('from the chat'));
    expect(find.byTooltip('Exact screen'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a Claude Code pane opened before the first snapshot opens on '
      'its chat once the snapshot names its session', (tester) async {
    final transcripts = FakeTranscripts();
    final snapshots = Completer<void>();
    script.add(
      () =>
          FakeLink(_claudeSession(), null, transcripts.open)
            ..herdr.holdSnapshots = snapshots,
    );
    await pumpScreen(tester, openPane: 'w1:p1');
    await untilFound(tester, find.byType(PaneScreen));
    // Without the snapshot, a herdr pane opens on its exact screen.
    expect(find.byTooltip('Text view'), findsOneWidget);
    snapshots.complete();
    await until(tester, () => transcripts.opened.isNotEmpty, 'a read');
    transcripts.last.file([claudeUser('from the chat')]);
    await untilFound(tester, find.textContaining('from the chat'));
    expect(find.byTooltip('Exact screen'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a tap on a pane opens it, and back returns', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(nav('spaces'));
    await tester.pump();
    await tester.tap(find.text('my pane'));
    await untilFound(tester, find.byType(PaneScreen));
    expect(
      tester.widget<PaneScreen>(find.byType(PaneScreen)).paneId,
      'w1:p2',
    );

    await tester.pageBack();
    await untilGone(tester, find.byType(PaneScreen));
    expect(links, hasLength(1), reason: 'the pane shares the link');
    expect(links.single.closed, isFalse);
    expect(find.text('my pane'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a pane to open opens at once, and tells when it comes and '
      'goes', (tester) async {
    final shown = <(String, bool)>[];
    await pumpScreen(
      tester,
      openPane: 'w1:p2',
      onPaneShown: (paneId, on) => shown.add((paneId, on)),
    );
    await untilFound(tester, find.byType(PaneScreen));
    expect(
      tester.widget<PaneScreen>(find.byType(PaneScreen)).paneId,
      'w1:p2',
    );
    expect(shown, [('w1:p2', true)]);

    await tester.pageBack();
    await untilGone(tester, find.byType(PaneScreen));
    expect(shown, [('w1:p2', true), ('w1:p2', false)]);
    expect(find.text('reviewer'), findsOneWidget, reason: 'the lists below');
    await close(tester);
  });

  testWidgets('a tap on a workspace or a tab opens nothing', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(nav('spaces'));
    await tester.pump();
    await tester.tap(find.text('api'));
    await tester.tap(find.text('server'));
    await tester.pump();
    expect(find.byType(PaneScreen), findsNothing);
    await close(tester);
  });

  testWidgets('long names fit a phone', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final long = 'very-long-name-' * 6;
    script.add(
      () => FakeLink(
        fakeSnapshot(
          workspaces: [fakeWorkspace('w1', 1, long, 'blocked')],
          tabs: [fakeTab('w1', long, 'blocked')],
          panes: [
            fakePane('w1:p1', 'w1', 'blocked', {'label': long, 'cwd': '/$long'}),
          ],
          agents: [
            fakeAgent('w1:p1', 'w1', 'blocked', {'agent': long, 'title': long}),
          ],
        ),
      ),
    );
    await pumpScreen(
      tester,
      on: hostWith(label: long, herdrSession: long),
    );
    await live(tester);
    await tester.tap(nav('spaces'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('back on a phone closes the pane first', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(find.text('reviewer'));
    await untilFound(tester, find.byType(PaneScreen));
    await tester.binding.handlePopRoute();
    await untilGone(tester, find.byType(PaneScreen));
    expect(find.text('reviewer'), findsOneWidget, reason: 'the lists');
    await close(tester);
  });

  testWidgets('on a phone, a pane keeps its typed text after back', (
    tester,
  ) async {
    await pumpScreen(tester);
    await live(tester);
    await tester.tap(find.text('reviewer'));
    await untilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'half a prompt');
    await tester.pageBack();
    await untilGone(tester, find.byType(PaneScreen));
    await tester.tap(find.text('reviewer'));
    await untilFound(tester, find.byType(TextField));
    expect(find.text('half a prompt'), findsOneWidget);
    await close(tester);
  });

  group('wide', () {
    void setWidth(WidgetTester tester, double width) {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
    }

    Future<void> pumpWide(
      WidgetTester tester, {
      String? openPane,
      void Function(String paneId, bool shown)? onPaneShown,
    }) async {
      setWidth(tester, 1280);
      addTearDown(tester.view.reset);
      await pumpScreen(tester, openPane: openPane, onPaneShown: onPaneShown);
      await live(tester);
    }

    Finder inSidebar(Finder f) =>
        find.descendant(of: find.byType(HerdrSidebar), matching: f);
    String? openPaneId(WidgetTester tester) => tester
        .widgetList<PaneScreen>(find.byType(PaneScreen))
        .singleOrNull
        ?.paneId;
    Color? rowColor(WidgetTester tester, String text) => tester
        .widget<Material>(
          find
              .ancestor(
                of: inSidebar(find.text(text)).first,
                matching: find.byType(Material),
              )
              .first,
        )
        .color;

    testWidgets('shows spaces and agents in one sidebar, and no tabs', (
      tester,
    ) async {
      await pumpWide(tester);
      expect(find.byType(NavigationBar), findsNothing);
      expect(inSidebar(find.text('spaces')), findsOneWidget);
      expect(inSidebar(find.text('needs you')), findsOneWidget);
      expect(inSidebar(find.text('/srv/api')), findsOneWidget);
      expect(inSidebar(find.text('reviewer')), findsOneWidget);
      double y(Finder f) => tester.getTopLeft(f).dy;
      expect(
        y(inSidebar(find.text('notes'))),
        lessThan(y(inSidebar(find.text('needs you')))),
        reason: 'spaces first, as in herdr',
      );
      expect(find.text('Pick a pane'), findsOneWidget);
      await close(tester);
    });

    testWidgets('a tap opens the pane beside the sidebar, on the same route', (
      tester,
    ) async {
      await pumpWide(tester);
      await tester.tap(inSidebar(find.text('my pane')));
      await untilFound(tester, find.byType(PaneScreen));
      expect(openPaneId(tester), 'w1:p2');
      expect(find.byType(HerdrSidebar), findsOneWidget);
      expect(find.text('Pick a pane'), findsNothing);
      expect(
        ModalRoute.of(tester.element(find.byType(PaneScreen)))!.isFirst,
        isTrue,
      );
      expect(find.byType(BackButton), findsNothing);
      expect(chip('live'), findsOneWidget, reason: 'one chip, at the top');
      expect(rowColor(tester, 'my pane'), Graphite.selected);
      expect(rowColor(tester, 'reviewer'), isNot(Graphite.selected));
      await close(tester);
    });

    testWidgets('another pane comes in place of the first', (tester) async {
      final shown = <(String, bool)>[];
      await pumpWide(tester, onPaneShown: (id, on) => shown.add((id, on)));
      await tester.tap(inSidebar(find.text('reviewer')));
      await untilFound(tester, find.byType(PaneScreen));
      await tester.tap(inSidebar(find.text('my pane')));
      await tester.pump();
      expect(openPaneId(tester), 'w1:p2');
      expect(shown, [('w1:p3', true), ('w1:p2', true), ('w1:p3', false)]);
      expect(rowColor(tester, 'reviewer'), isNot(Graphite.selected));
      await close(tester);
    });

    String typed(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    Future<void> openInSidebar(WidgetTester tester, String row) async {
      await tester.tap(inSidebar(find.text(row)));
      await tester.pump();
    }

    testWidgets('each pane keeps its typed text while another is open', (
      tester,
    ) async {
      await pumpWide(tester);
      await openInSidebar(tester, 'my pane');
      await tester.enterText(find.byType(TextField), 'draft for A');
      await openInSidebar(tester, 'reviewer');
      expect(typed(tester), isEmpty, reason: 'B has its own field');
      await tester.enterText(find.byType(TextField), 'draft for B');

      await openInSidebar(tester, 'my pane');
      expect(typed(tester), 'draft for A');
      await openInSidebar(tester, 'reviewer');
      expect(typed(tester), 'draft for B');
      await close(tester);
    });

    testWidgets('a sent prompt leaves no draft; a refused one stays', (
      tester,
    ) async {
      await pumpWide(tester);
      final herdr = links.single.herdr;
      await openInSidebar(tester, 'my pane');
      await tester.enterText(find.byType(TextField), 'sent one');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await until(tester, () => typed(tester).isEmpty, 'the send');
      expect(herdr.count('agent.prompt'), 1);

      herdr.errors['agent.prompt'] = ['agent_blocked'];
      await tester.enterText(find.byType(TextField), 'refused one');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await untilFound(tester, find.textContaining('was not sent'));

      await openInSidebar(tester, 'reviewer');
      await openInSidebar(tester, 'my pane');
      expect(typed(tester), 'refused one');
      await close(tester);
    });

    testWidgets('closing the space of the open pane closes the pane', (
      tester,
    ) async {
      await pumpWide(tester, openPane: 'w1:p2');
      await pick(tester, 'api', 'Close space');
      await confirm(tester, 'Close space');
      await untilFound(tester, find.text('Pick a pane'));
      expect(links.single.herdr.changes.single.$1, 'workspace.close');
      expect(inSidebar(find.byTooltip('New space')), findsOneWidget);
      await close(tester);
    });

    testWidgets('a pane opened while its space closes stays open', (
      tester,
    ) async {
      await pumpWide(tester, openPane: 'w1:p2');
      final hold = links.single.herdr.holdChanges = Completer<void>();
      await pick(tester, 'api', 'Close space');
      await confirm(tester, 'Close space');
      await until(
        tester,
        () => links.single.herdr.changes.isNotEmpty,
        'the close to start',
      );
      await untilGone(tester, find.widgetWithText(FilledButton, 'Close space'));
      await openInSidebar(tester, 'w2:p1');
      expect(openPaneId(tester), 'w2:p1');
      hold.complete();
      await untilGone(tester, find.byType(LinearProgressIndicator));
      expect(openPaneId(tester), 'w2:p1');
      await close(tester);
    });

    testWidgets('closing another space keeps the open pane', (tester) async {
      await pumpWide(tester, openPane: 'w1:p2');
      await pick(tester, 'notes', 'Close space');
      await confirm(tester, 'Close space');
      await until(
        tester,
        () => links.single.herdr.changes.isNotEmpty,
        'the close',
      );
      await untilGone(tester, find.byType(LinearProgressIndicator));
      expect(openPaneId(tester), 'w1:p2');
      await close(tester);
    });

    testWidgets('a pane to open opens beside the sidebar', (tester) async {
      await pumpWide(tester, openPane: 'w1:p2');
      expect(openPaneId(tester), 'w1:p2');
      expect(find.byType(HerdrSidebar), findsOneWidget);
      await close(tester);
    });

    testWidgets('the pane and its typed text stay when the screen narrows '
        'and widens', (tester) async {
      final shown = <(String, bool)>[];
      await pumpWide(tester, onPaneShown: (id, on) => shown.add((id, on)));
      await tester.tap(inSidebar(find.text('my pane')));
      await untilFound(tester, find.byType(PaneScreen));
      await tester.enterText(find.byType(TextField), 'half a prompt');

      setWidth(tester, 600);
      await tester.pump();
      expect(openPaneId(tester), 'w1:p2');
      expect(find.byType(HerdrSidebar), findsNothing);
      expect(find.byType(BackButton), findsOneWidget);
      expect(find.text('half a prompt'), findsOneWidget);

      setWidth(tester, 1280);
      await tester.pump();
      expect(openPaneId(tester), 'w1:p2');
      expect(find.byType(HerdrSidebar), findsOneWidget);
      expect(find.text('half a prompt'), findsOneWidget);
      expect(shown, [('w1:p2', true)], reason: 'the pane never left');

      setWidth(tester, 600);
      await tester.pump();
      await tester.pageBack();
      await tester.pump();
      expect(find.byType(PaneScreen), findsNothing);
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(shown, [('w1:p2', true), ('w1:p2', false)]);
      await close(tester);
    });

    testWidgets('the terminal button opens the terminal', (tester) async {
      await pumpWide(tester);
      await tester.tap(find.byTooltip('terminal'));
      await tester.pump();
      expect(terminals, 1);
      await close(tester);
    });

    testWidgets('long names fit the sidebar', (tester) async {
      final long = 'very-long-name-' * 6;
      script.add(
        () => FakeLink(
          fakeSnapshot(
            workspaces: [fakeWorkspace('w1', 1, long, 'blocked')],
            tabs: [fakeTab('w1', long, 'blocked')],
            panes: [
              fakePane('w1:p1', 'w1', 'blocked', {
                'label': long,
                'cwd': '/$long',
              }),
            ],
            agents: [
              fakeAgent('w1:p1', 'w1', 'blocked', {
                'agent': long,
                'title': long,
              }),
            ],
          ),
        ),
      );
      await pumpWide(tester, openPane: 'w1:p1');
      expect(tester.takeException(), isNull);
      await close(tester);
    });

    testWidgets('an empty session says so in the sidebar', (tester) async {
      script.add(() => FakeLink(fakeSnapshot()));
      await pumpWide(tester);
      expect(find.text('No spaces yet.'), findsOneWidget);
      expect(find.text('No agents are running.'), findsOneWidget);
      await close(tester);
    });
  });

  group('Disconnect', () {
    Finder disconnect() => find.byTooltip('Disconnect');

    Future<void> disconnects(WidgetTester tester) async {
      final link = links.single;
      await tester.tap(disconnect());
      expect(disconnectPresses, 1, reason: 'the host learns of it once');
      await untilGone(tester, find.byType(HerdrScreen));
      expect(find.text('host list'), findsOneWidget);
      await until(tester, () => link.closed, 'the link to close');
      await close(tester);
    }

    testWidgets('closes the link and goes back to the host list', (
      tester,
    ) async {
      await pumpScreen(tester, below: 'host list');
      await live(tester);
      expect(disconnect(), findsOneWidget);
      await disconnects(tester);
    });

    testWidgets('works from an open pane, which holds back only Back', (
      tester,
    ) async {
      await pumpScreen(tester, below: 'host list', openPane: 'w1:p2');
      await untilFound(tester, find.byType(PaneScreen));
      await live(tester);
      expect(disconnect(), findsOneWidget);
      await disconnects(tester);
    });

    testWidgets('shows once in the wide layout, with a pane open', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpScreen(tester, below: 'host list', openPane: 'w1:p2');
      await untilFound(tester, find.byType(PaneScreen));
      await live(tester);
      expect(disconnect(), findsOneWidget);
      await disconnects(tester);
    });
  });

  testWidgets('leaving the screen closes the link', (tester) async {
    await pumpScreen(tester);
    await live(tester);
    final link = links.single;
    await close(tester);
    await until(tester, () => link.closed, 'the link to close');
    expect(link.herdr.subscriptions.single.closed, isTrue);
  });
  group('spaces and agents', () {
    Future<FakeHerdr> livePhone(WidgetTester tester, {String? openPane}) async {
      await pumpScreen(tester, openPane: openPane);
      await live(tester);
      return links.single.herdr;
    }

    List<String> changed(FakeHerdr herdr) => [
      for (final (method, params) in herdr.changes) '$method ${params.values.first}',
    ];

    /// The busy session where [pane] runs no agent, or the one of [names].
    Map<String, Object?> busyWith(String pane, [Map<String, Object?>? names]) {
      final session = _busySession();
      session['agents'] = [
        for (final a in session['agents']! as List<Map<String, Object?>>)
          if (a['pane_id'] != pane) a,
        if (names != null) fakeAgent(pane, 'w1', 'idle', names),
      ];
      for (final p in session['panes']! as List<Map<String, Object?>>) {
        if (p['pane_id'] == pane) {
          p.remove('agent');
          p.addAll({...?names});
        }
      }
      return session;
    }

    testWidgets('a new space, named, with Claude Code in it', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await tester.tap(find.byTooltip('New space'));
      await untilFound(tester, find.text('Claude Code'));
      await tester.enterText(find.widgetWithText(TextField, 'Name'), ' api2 ');
      await tester.enterText(find.widgetWithText(TextField, 'Folder'), '/srv/x');
      await tester.tap(find.text('Create'));
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(herdr.changes.first.$2, {'label': 'api2', 'cwd': '/srv/x', 'focus': false});
      expect(herdr.changes.last.$1, 'agent.start');
      expect(herdr.changes.last.$2['kind'], 'claude');
      await untilGone(tester, find.byType(LinearProgressIndicator));
      await close(tester);
    });

    testWidgets('a new space with Codex in it', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await tester.tap(find.byTooltip('New space'));
      await chooseAgent(tester, 'Codex');
      await tester.tap(find.text('Create'));
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(herdr.changes.last.$1, 'agent.start');
      expect(herdr.changes.last.$2['kind'], 'codex');
      await untilGone(tester, find.byType(LinearProgressIndicator));
      await close(tester);
    });

    testWidgets('a new space with OpenCode in it', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await tester.tap(find.byTooltip('New space'));
      await chooseAgent(tester, 'OpenCode');
      await tester.tap(find.text('Create'));
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(herdr.changes.last.$1, 'agent.start');
      expect(herdr.changes.last.$2['kind'], 'opencode');
      expect(herdr.changes.last.$2, isNot(contains('args')));
      await untilGone(tester, find.byType(LinearProgressIndicator));
      await close(tester);
    });

    testWidgets('a new space without Claude Code, and a cancelled one', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await tester.tap(find.byTooltip('New space'));
      await untilFound(tester, find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await untilGone(tester, find.text('Cancel'));
      expect(herdr.changes, isEmpty);

      await tester.tap(find.byTooltip('New space'));
      await chooseAgent(tester, 'None');
      await tester.tap(find.text('Create'));
      await until(tester, () => herdr.changes.isNotEmpty, 'a change');
      await untilGone(tester, find.byType(LinearProgressIndicator));
      expect(changed(herdr), ['workspace.create false']);
      await close(tester);
    });

    testWidgets('an empty session offers a new space', (tester) async {
      script.add(() => FakeLink(fakeSnapshot()));
      await pumpScreen(tester);
      await live(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      expect(find.text('No spaces yet.'), findsOneWidget);
      expect(find.byTooltip('New space'), findsOneWidget);
      await close(tester);
    });

    testWidgets('a space gets a new agent in a tab of its own', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await pick(tester, 'notes', 'New agent…');
      await chooseInPicker(tester, 'Claude Code');
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(changed(herdr), ['tab.create w2', 'agent.start w9:p1']);
      expect(herdr.changes.last.$2['kind'], 'claude');
      await close(tester);
    });

    testWidgets('a space gets a new Codex agent', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await pick(tester, 'notes', 'New agent…');
      await chooseInPicker(tester, 'Codex');
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(changed(herdr), ['tab.create w2', 'agent.start w9:p1']);
      expect(herdr.changes.last.$2['kind'], 'codex');
      await close(tester);
    });

    testWidgets('a space gets a new OpenCode agent', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await pick(tester, 'notes', 'New agent…');
      await chooseInPicker(tester, 'OpenCode');
      await until(tester, () => herdr.changes.length == 2, 'two changes');
      expect(changed(herdr), ['tab.create w2', 'agent.start w9:p1']);
      expect(herdr.changes.last.$2['kind'], 'opencode');
      await close(tester);
    });

    group('only the agents the PC can start', () {
      /// The next link checks with [answers], one per check in turn; the
      /// last one answers every later check.
      void checks(List<InstalledAgentsCheck> answers) =>
          script.add(
            () => FakeLink(_busySession())
              ..installedAgents = () =>
                  (answers.length > 1 ? answers.removeAt(0) : answers.single)(),
          );

      /// An answer of herdr's link that found [installed].
      KnownAgents found(Set<AgentProgram> installed) =>
          (agents: herdrAgents, installed: installed);
      Future<KnownAgents> codex() async => found({AgentProgram.codex});
      Future<KnownAgents> failed() async =>
          (agents: herdrAgents, installed: null);
      Future<KnownAgents> unread() async => (agents: null, installed: null);

      Finder option(String label) => pickerOption(label);

      Future<void> openPicker(WidgetTester tester) async {
        await untilFound(tester, find.byTooltip('new agent').hitTestable());
        await tester.tap(find.byTooltip('new agent'));
        await tester.pump();
      }

      Future<void> dismiss(WidgetTester tester) async {
        await tester.tapAt(const Offset(5, 5));
        await untilGone(tester, find.byType(SimpleDialog));
      }

      Future<void> openNewSpace(WidgetTester tester) async {
        await tester.tap(nav('spaces'));
        await tester.pump();
        await tester.tap(find.byTooltip('New space'));
        await untilFound(tester, find.text('Create'));
      }

      FilledButton create(WidgetTester tester) =>
          tester.widget(find.widgetWithText(FilledButton, 'Create'));

      testWidgets('the new agent button offers the installed ones', (
        tester,
      ) async {
        checks([codex]);
        final herdr = await livePhone(tester);
        await openPicker(tester);
        await untilFound(tester, option('Codex'));
        expect(option('Claude Code'), findsNothing);
        expect(option('OpenCode'), findsNothing);
        await tester.tap(option('Codex'));
        await tester.pump();
        await untilFound(tester, find.text('Start Codex in'));
        await tester.tap(option('notes'));
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(herdr.changes.last.$2['kind'], 'codex');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('while the check runs, the picker says so', (tester) async {
        final answer = Completer<KnownAgents>();
        checks([() => answer.future]);
        await livePhone(tester);
        await openPicker(tester);
        await untilFound(tester, find.text('Checking installed agents…'));
        expect(option('Claude Code'), findsNothing);
        answer.complete(found({AgentProgram.opencode}));
        await untilFound(tester, option('OpenCode'));
        expect(find.text('Checking installed agents…'), findsNothing);
        expect(option('Claude Code'), findsNothing);
        await dismiss(tester);
        await close(tester);
      });

      testWidgets('a failed check offers every agent, and says so', (
        tester,
      ) async {
        checks([failed]);
        await livePhone(tester);
        await openPicker(tester);
        await untilFound(tester, find.text('Could not check installed agents'));
        for (final a in herdrAgents) {
          expect(option(a.label), findsOneWidget);
        }
        await dismiss(tester);
        await close(tester);
      });

      testWidgets('with none installed, the picker says so', (tester) async {
        checks([() async => found({})]);
        await livePhone(tester);
        await openPicker(tester);
        await untilFound(
          tester,
          find.text('No agent installed on ${host.label}'),
        );
        for (final a in herdrAgents) {
          expect(option(a.label), findsNothing);
        }
        await dismiss(tester);
        await close(tester);
      });

      testWidgets('the menu of a space offers the installed ones', (
        tester,
      ) async {
        checks([codex]);
        final herdr = await livePhone(tester);
        await tester.tap(nav('spaces'));
        await tester.pump();
        await pick(tester, 'notes', 'New agent…');
        await untilFound(tester, option('Codex'));
        expect(option('Claude Code'), findsNothing);
        expect(option('OpenCode'), findsNothing);
        await chooseInPicker(tester, 'Codex');
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(herdr.changes.last.$2['kind'], 'codex');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('the menu of a space asks again each time it is used', (
        tester,
      ) async {
        checks([codex, () async => found({AgentProgram.opencode})]);
        await livePhone(tester);
        await tester.tap(nav('spaces'));
        await tester.pump();
        await pick(tester, 'notes', 'New agent…');
        await untilFound(tester, option('Codex'));
        await dismiss(tester);
        await pick(tester, 'notes', 'New agent…');
        await untilFound(tester, option('OpenCode'));
        expect(option('Codex'), findsNothing);
        await dismiss(tester);
        await close(tester);
      });

      testWidgets('a space gone while the user chose gets no agent', (
        tester,
      ) async {
        final answer = Completer<KnownAgents>();
        checks([() => answer.future]);
        final herdr = await livePhone(tester);
        await tester.tap(nav('spaces'));
        await tester.pump();
        await pick(tester, 'notes', 'New agent…');
        await untilFound(tester, find.text('Checking installed agents…'));
        // One snapshot without the space and without reviewer, whose row
        // tells when the screen has it.
        final session = busyWith('w1:p3');
        session['workspaces'] = [
          for (final w in session['workspaces']! as List<Map<String, Object?>>)
            if (w['workspace_id'] != 'w2') w,
        ];
        herdr.snapshotJson = session;
        herdr.push();
        await untilGone(tester, find.byTooltip('Actions for reviewer'));
        answer.complete(found({AgentProgram.codex}));
        await chooseInPicker(tester, 'Codex');
        await untilFound(tester, find.text('notes is gone. Codex did not start.'));
        expect(herdr.changes, isEmpty);
        await close(tester);
      });

      testWidgets('a new space starts with the first installed agent', (
        tester,
      ) async {
        checks([
          () async => found({AgentProgram.codex, AgentProgram.opencode}),
        ]);
        final herdr = await livePhone(tester);
        await openNewSpace(tester);
        await untilFound(tester, find.text('Codex'));
        expect(find.text('Claude Code'), findsNothing);
        await tester.tap(find.text('Create'));
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(herdr.changes.last.$2['kind'], 'codex');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('a new space waits for the check', (tester) async {
        final answer = Completer<KnownAgents>();
        checks([() => answer.future]);
        final herdr = await livePhone(tester);
        await openNewSpace(tester);
        await untilFound(tester, find.text('Checking installed agents…'));
        expect(create(tester).onPressed, isNull);
        answer.complete(found({AgentProgram.opencode}));
        await untilFound(tester, find.text('OpenCode'));
        expect(create(tester).onPressed, isNotNull);
        await tester.tap(find.text('Create'));
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(herdr.changes.last.$2['kind'], 'opencode');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('with none installed, a new space starts no agent', (
        tester,
      ) async {
        checks([() async => found({})]);
        final herdr = await livePhone(tester);
        await openNewSpace(tester);
        await untilFound(
          tester,
          find.text('No agent installed on ${host.label}'),
        );
        await tester.tap(find.text('Create'));
        await until(tester, () => herdr.changes.isNotEmpty, 'a change');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        expect(changed(herdr), ['workspace.create false']);
        await close(tester);
      });

      testWidgets('after a failed check, a new space offers every agent', (
        tester,
      ) async {
        checks([failed]);
        final herdr = await livePhone(tester);
        await openNewSpace(tester);
        await untilFound(tester, find.text('Could not check installed agents'));
        await chooseAgent(tester, 'OpenCode');
        await tester.tap(find.text('Create'));
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(herdr.changes.last.$2['kind'], 'opencode');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('with no list of agents, a new space says so, and starts '
          'none unless one is chosen', (tester) async {
        checks([unread]);
        final herdr = await livePhone(tester);
        await openNewSpace(tester);
        await untilFound(tester, find.text('Could not read the agent list'));
        expect(find.text('Could not check installed agents'), findsNothing);
        expect(find.text('Claude Code'), findsNothing);
        await tester.tap(find.text('Create'));
        await until(tester, () => herdr.changes.isNotEmpty, 'a change');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        expect(changed(herdr), ['workspace.create false']);
        await close(tester);
      });

      testWidgets('with no list of agents, the picker offers the built-in '
          'ones, and says so', (tester) async {
        checks([unread]);
        await livePhone(tester);
        await openPicker(tester);
        await untilFound(tester, find.text('Could not read the agent list'));
        for (final a in builtInAgents) {
          expect(option(a.label), findsOneWidget);
        }
        await dismiss(tester);
        await close(tester);
      });
    });

    group('the new agent button', () {
      final newAgent = find.byTooltip('new agent');

      /// The option [label] of the open picker.
      Finder option(String label) => find.descendant(
        of: find.byType(SimpleDialog),
        matching: find.text(label),
      );

      Future<void> choose(WidgetTester tester, String label) async {
        await untilFound(tester, option(label));
        await tester.tap(option(label));
        await tester.pump();
      }

      /// Taps the button once it has come in.
      Future<void> tapNewAgent(WidgetTester tester) async {
        await untilFound(tester, newAgent.hitTestable());
        await tester.tap(newAgent);
        await tester.pump();
      }

      /// Closes the open picker without a choice.
      Future<void> dismiss(WidgetTester tester) async {
        await untilFound(tester, find.byType(SimpleDialog));
        await tester.tapAt(const Offset(5, 5));
        await untilGone(tester, find.byType(SimpleDialog));
      }

      testWidgets('starts the chosen agent in the chosen space', (tester) async {
        final herdr = await livePhone(tester);
        await tapNewAgent(tester);
        await untilFound(tester, find.text('New agent'));
        expect(option('Claude Code'), findsOneWidget);
        expect(option('OpenCode'), findsOneWidget);
        await choose(tester, 'Codex');
        await untilFound(tester, find.text('Start Codex in'));
        expect(option('api'), findsOneWidget);
        await choose(tester, 'notes');
        await until(tester, () => herdr.changes.length == 2, 'two changes');
        expect(changed(herdr), ['tab.create w2', 'agent.start w9:p1']);
        expect(herdr.changes.last.$2['kind'], 'codex');
        await untilGone(tester, find.byType(LinearProgressIndicator));
        await close(tester);
      });

      testWidgets('a cancel at either step starts nothing', (tester) async {
        final herdr = await livePhone(tester);
        await tapNewAgent(tester);
        await dismiss(tester);
        await tapNewAgent(tester);
        await choose(tester, 'Claude Code');
        await dismiss(tester);
        expect(herdr.changes, isEmpty);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        await close(tester);
      });

      testWidgets('without spaces it says so, with no picker', (tester) async {
        script.add(() => FakeLink(fakeSnapshot()));
        await pumpScreen(tester);
        await live(tester);
        await tapNewAgent(tester);
        await untilFound(
          tester,
          find.text('No space to start an agent in. Make one under spaces.'),
        );
        expect(find.byType(SimpleDialog), findsNothing);
        await close(tester);
      });

      testWidgets('a space that went while the user chose gets nothing', (
        tester,
      ) async {
        final herdr = await livePhone(tester);
        await tapNewAgent(tester);
        await choose(tester, 'Claude Code');
        await untilFound(tester, option('notes'));
        // One snapshot without the space and without reviewer, whose row
        // tells when the screen has it.
        final session = busyWith('w1:p3');
        session['workspaces'] = [
          for (final w in session['workspaces']! as List<Map<String, Object?>>)
            if (w['workspace_id'] != 'w2') w,
        ];
        herdr.snapshotJson = session;
        herdr.push();
        await untilGone(tester, find.byTooltip('Actions for reviewer'));
        await choose(tester, 'notes');
        await untilFound(
          tester,
          find.text('notes is gone. Claude Code did not start.'),
        );
        expect(herdr.changes, isEmpty);
        await close(tester);
      });

      testWidgets('only on the agents tab, and only with the link', (
        tester,
      ) async {
        await livePhone(tester);
        expect(newAgent, findsOneWidget);
        await tester.tap(nav('spaces'));
        // The button leaves with an animation.
        await untilGone(tester, newAgent);
        await tester.tap(nav('agents'));
        await untilFound(tester, newAgent);
        links.single.done.complete();
        await untilFound(tester, find.textContaining('Retrying in'));
        await untilGone(tester, newAgent);
        await close(tester);
      });
    });

    testWidgets('closing a space asks first', (tester) async {
      final herdr = await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      await pick(tester, 'api', 'Close space');
      await untilFound(tester, find.text('Close api?'));
      await tester.tap(find.text('Cancel'));
      await untilGone(tester, find.text('Close api?'));
      expect(herdr.changes, isEmpty);

      await pick(tester, 'api', 'Close space');
      await confirm(tester, 'Close space');
      await until(tester, () => herdr.changes.isNotEmpty, 'a change');
      expect(changed(herdr), ['workspace.close w1']);
      await close(tester);
    });

    testWidgets('pinned agents go first in their own group, with a pin', (tester) async {
      final session = _pinnedIn({'w1:p2', 'w1:p4'});
      script.add(() => FakeLink(session, null, null, null, null, _Pinning()));
      await pumpScreen(tester);
      await live(tester);
      double y(Finder f) => tester.getTopLeft(f).dy;
      // The pinned done agent goes before the blocked one; the pinned idle
      // one stays under idle, after the working one.
      expect(y(find.text('needs you')), lessThan(y(find.text('Codex CLI'))));
      expect(y(find.text('Codex CLI')), lessThan(y(find.text('claude'))));
      expect(y(find.text('reviewer')), lessThan(y(find.text('opencode'))));
      expect(find.byIcon(Icons.push_pin), findsNWidgets(2));
      await close(tester);
    });

    testWidgets('a Herdr app agent pins and unpins from its menu', (tester) async {
      final session = _pinnedIn({'w1:p2'});
      final control = _Pinning();
      script.add(() => FakeLink(session, null, null, null, null, control));
      await livePhone(tester);
      await pick(tester, 'reviewer', 'Pin');
      await until(tester, () => control.pins.length == 1, 'a pin');
      await untilGone(tester, find.byType(LinearProgressIndicator));
      await pick(tester, 'Codex CLI', 'Unpin');
      await until(tester, () => control.pins.length == 2, 'an unpin');
      expect(control.pins, [('w1:p3', true), ('w1:p2', false)]);
      await close(tester);
    });

    testWidgets('a Pin picked after the agent left its pane pins nothing', (
      tester,
    ) async {
      final control = _Pinning();
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, control),
      );
      final herdr = await livePhone(tester);
      await tester.tap(find.byTooltip('Actions for reviewer'));
      await untilFound(tester, find.text('Pin'));
      herdr.snapshotJson = busyWith('w1:p3', {'name': 'other', 'agent': 'claude'});
      herdr.push();
      await untilFound(tester, find.byTooltip('Actions for other'));
      await tester.tap(find.text('Pin'));
      await untilFound(
        tester,
        find.text('reviewer is no longer running there. Nothing was pinned.'),
      );
      expect(control.pins, isEmpty);
      await close(tester);
    });

    testWidgets('a pin that fails says why', (tester) async {
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, _Pinning(fail: true)),
      );
      await livePhone(tester);
      await pick(tester, 'reviewer', 'Pin');
      await untilFound(
        tester,
        find.textContaining('reviewer was not pinned: SSHStateError'),
      );
      await close(tester);
    });

    testWidgets('a herdr agent has no pin', (tester) async {
      await livePhone(tester);
      await tester.tap(find.byTooltip('Actions for reviewer'));
      await untilFound(tester, find.text('Close agent'));
      expect(find.text('Pin'), findsNothing);
      expect(find.byIcon(Icons.push_pin), findsNothing);
      await tester.tapAt(Offset.zero);
      await untilGone(tester, find.text('Close agent'));
      await close(tester);
    });

    testWidgets('an agent closes from the agents list', (tester) async {
      final herdr = await livePhone(tester);
      await pick(tester, 'reviewer', 'Close agent');
      await untilFound(tester, find.text('Close reviewer?'));
      await confirm(tester, 'Close agent');
      await until(tester, () => herdr.changes.isNotEmpty, 'a change');
      expect(changed(herdr), ['pane.close w1:p3']);
      await close(tester);
    });

    testWidgets('an agent that quits while the dialog is open is not closed', (
      tester,
    ) async {
      final herdr = await livePhone(tester);
      await pick(tester, 'reviewer', 'Close agent');
      await untilFound(tester, find.text('Close reviewer?'));
      herdr.snapshotJson = busyWith('w1:p3');
      herdr.push();
      await untilGone(tester, find.byTooltip('Actions for reviewer'));
      await confirm(tester, 'Close agent');
      await untilFound(
        tester,
        find.text('reviewer is no longer running there. Nothing was closed.'),
      );
      expect(herdr.changes, isEmpty);
      await close(tester);
    });

    testWidgets('another agent in the pane by then is not closed', (
      tester,
    ) async {
      final herdr = await livePhone(tester);
      await pick(tester, 'reviewer', 'Close agent');
      await untilFound(tester, find.text('Close reviewer?'));
      herdr.snapshotJson = busyWith('w1:p3', {
        'name': 'other',
        'agent': 'claude',
      });
      herdr.push();
      await untilFound(tester, find.byTooltip('Actions for other'));
      await confirm(tester, 'Close agent');
      await untilFound(
        tester,
        find.text('reviewer is no longer running there. Nothing was closed.'),
      );
      expect(herdr.changes, isEmpty);
      await close(tester);
    });

    testWidgets('a refused change says why', (tester) async {
      final herdr = await livePhone(tester);
      herdr.errors['pane.close'] = ['pane_not_found'];
      await pick(tester, 'reviewer', 'Close agent');
      await confirm(tester, 'Close agent');
      await untilFound(tester, find.text('reviewer was not closed: fake'));
      // The next one can start.
      expect(find.byTooltip('Actions for reviewer'), findsOneWidget);
      await close(tester);
    });

    testWidgets('the open agent closes from its pane, which goes', (tester) async {
      final herdr = await livePhone(tester, openPane: 'w1:p1');
      await untilFound(tester, find.byTooltip('Close agent'));
      await tester.tap(find.byTooltip('Close agent'));
      await untilFound(tester, find.text('Close claude?'));
      await confirm(tester, 'Close agent');
      await untilGone(tester, find.byType(PaneScreen));
      expect(changed(herdr), ['pane.close w1:p1']);
      await close(tester);
    });

    testWidgets('the pane\'s close button waits while a change is on its way', (
      tester,
    ) async {
      final herdr = await livePhone(tester, openPane: 'w1:p1');
      final hold = herdr.holdChanges = Completer<void>();
      await untilFound(tester, find.byTooltip('Close agent'));
      await tester.tap(find.byTooltip('Close agent'));
      await confirm(tester, 'Close agent');
      await until(tester, () => herdr.changes.isNotEmpty, 'the change');
      await untilGone(tester, find.text('Close claude?'));
      final button = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('Close agent'),
          matching: find.byType(IconButton),
        ),
      );
      expect(button.onPressed, isNull);
      hold.complete();
      await untilGone(tester, find.byType(PaneScreen));
      await close(tester);
    });

    testWidgets('a change with no answer says it may have happened anyway', (
      tester,
    ) async {
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, _Silent()),
      );
      await livePhone(tester);
      await pick(tester, 'reviewer', 'Close agent');
      await confirm(tester, 'Close agent');
      await untilFound(
        tester,
        find.text(
          'reviewer was not closed: no answer from herdr. It may have '
          'happened anyway.',
        ),
      );
      await close(tester);
    });

    testWidgets('a prompt that lands after its pane was left leaves no draft', (
      tester,
    ) async {
      final herdr = await livePhone(tester, openPane: 'w1:p2');
      await untilFound(tester, find.byType(PaneScreen));
      final hold = herdr.holdInput = Completer<void>();
      await tester.enterText(find.byType(TextField), 'sent late');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await until(tester, () => herdr.inputs.isNotEmpty, 'the send');
      await tester.pageBack();
      await untilGone(tester, find.byType(PaneScreen));
      herdr.holdInput = null;
      hold.complete();
      await tester.tap(find.text('Codex CLI'));
      await untilFound(tester, find.byType(PaneScreen));
      String typed() =>
          tester.widget<TextField>(find.byType(TextField)).controller!.text;
      await until(tester, () => typed().isEmpty, 'the sent text to go');
      expect(herdr.inputs.single.$2['text'], 'sent late');
      await close(tester);
    });

    testWidgets('a pane opened again while its prompt is on its way cannot '
        'send it twice', (tester) async {
      final herdr = await livePhone(tester, openPane: 'w1:p2');
      await untilFound(tester, find.byType(PaneScreen));
      final hold = herdr.holdInput = Completer<void>();
      await tester.enterText(find.byType(TextField), 'sent once');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await until(tester, () => herdr.inputs.isNotEmpty, 'the send');
      await tester.pageBack();
      await untilGone(tester, find.byType(PaneScreen));
      await tester.tap(find.text('Codex CLI'));
      await untilFound(tester, find.byType(PaneScreen));
      String typed() =>
          tester.widget<TextField>(find.byType(TextField)).controller!.text;
      IconButton send() => tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('Send'),
          matching: find.byType(IconButton),
        ),
      );
      expect(typed(), 'sent once');
      expect(send().onPressed, isNull, reason: 'the first is on its way');

      herdr.holdInput = null;
      hold.complete();
      await until(tester, () => typed().isEmpty, 'the sent text to go');
      expect(herdr.inputs, hasLength(1));
      await tester.enterText(find.byType(TextField), 'next one');
      await tester.pump();
      expect(send().onPressed, isNotNull);
      await close(tester);
    });

    for (final reopenFirst in [true, false]) {
      testWidgets('a send with no answer after its pane was left says so in '
          'the pane opened ${reopenFirst ? 'before' : 'after'} it ends', (
        tester,
      ) async {
        final herdr = await livePhone(tester, openPane: 'w1:p2');
        await untilFound(tester, find.byType(PaneScreen));
        final hold = herdr.holdInput = Completer<void>();
        addTearDown(() {
          if (!hold.isCompleted) hold.complete();
        });
        await tester.enterText(find.byType(TextField), 'maybe sent');
        await tester.pump();
        await tester.tap(find.byTooltip('Send'));
        await until(tester, () => herdr.inputs.isNotEmpty, 'the send');
        final channel = herdr.dialer.channels.singleWhere(
          (c) => c.sent.firstOrNull?['method'] == 'agent.prompt',
        );
        await tester.pageBack();
        await untilGone(tester, find.byType(PaneScreen));
        // The client gives up after its timeout and closes the channel.
        if (!reopenFirst) await until(tester, () => channel.closed, 'the end');
        await tester.tap(find.text('Codex CLI'));
        await untilFound(tester, find.byType(PaneScreen));
        await untilFound(
          tester,
          find.text('No answer from herdr. The input may have arrived anyway.'),
        );
        await close(tester);
      });
    }

    testWidgets('a prompt that lands after the screen went clears nothing', (
      tester,
    ) async {
      final herdr = await livePhone(tester, openPane: 'w1:p2');
      await untilFound(tester, find.byType(PaneScreen));
      final hold = herdr.holdInput = Completer<void>();
      await tester.enterText(find.byType(TextField), 'sent late');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await until(tester, () => herdr.inputs.isNotEmpty, 'the send');
      final channel = herdr.dialer.channels.singleWhere(
        (c) => c.sent.firstOrNull?['method'] == 'agent.prompt',
      );
      // The drafts go with the screen.
      await tester.pumpWidget(const SizedBox());
      hold.complete();
      await until(tester, () => channel.closed, 'the reply');
      await tester.pump();
      expect(tester.takeException(), isNull);
      await close(tester);
    });

    testWidgets('the open pane stays when its agent quits during the dialog', (
      tester,
    ) async {
      final herdr = await livePhone(tester, openPane: 'w1:p1');
      await untilFound(tester, find.byTooltip('Close agent'));
      await tester.tap(find.byTooltip('Close agent'));
      await untilFound(tester, find.text('Close claude?'));
      herdr.snapshotJson = busyWith('w1:p1');
      herdr.push();
      // The button goes with the agent; the dialog stays.
      await untilGone(tester, find.byTooltip('Close agent'));
      await confirm(tester, 'Close agent');
      await untilFound(
        tester,
        find.text('claude is no longer running there. Nothing was closed.'),
      );
      expect(herdr.changes, isEmpty);
      expect(find.byType(PaneScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('a phone pane says why the link stopped and offers a retry', (
      tester,
    ) async {
      script.add(
        failing(HerdrConnectException('ping', SSHChannelOpenError(2, 'x'))),
      );
      await pumpScreen(tester, openPane: 'w1:p1');
      await untilFound(tester, find.text('herdr is not running on box.'));
      expect(find.byType(PaneScreen), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await live(tester);
      expect(find.byType(PaneScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('a pane without an agent has no close button', (tester) async {
      await livePhone(tester, openPane: 'w2:p1');
      await untilFound(tester, find.byType(PaneScreen));
      expect(find.byTooltip('Close agent'), findsNothing);
      await close(tester);
    });

    testWidgets('an SSH error says why too', (tester) async {
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, _Refusing()),
      );
      await livePhone(tester);
      await pick(tester, 'reviewer', 'Close agent');
      await confirm(tester, 'Close agent');
      await untilFound(
        tester,
        find.textContaining('reviewer was not closed: SSHStateError'),
      );
      await close(tester);
    });

    testWidgets('a server that cannot change spaces can still close agents', (
      tester,
    ) async {
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, _Refusing()),
      );
      await livePhone(tester);
      expect(find.byTooltip('Actions for reviewer'), findsOneWidget);
      await tester.tap(nav('spaces'));
      await tester.pump();
      expect(find.byTooltip('New space'), findsNothing);
      await close(tester);
    });

    testWidgets('a server that cannot change spaces can still start agents', (
      tester,
    ) async {
      final control = _Starting();
      script.add(
        () => FakeLink(_busySession(), null, null, null, null, control),
      );
      await livePhone(tester);
      await tester.tap(nav('spaces'));
      await tester.pump();
      expect(find.byTooltip('New space'), findsNothing);
      await tester.tap(find.byTooltip('Actions for notes'));
      await untilFound(tester, find.text('New agent…'));
      expect(find.text('Close space'), findsNothing);
      await tester.tap(find.text('New agent…'));
      await tester.pump();
      await chooseInPicker(tester, 'Codex');
      await until(tester, () => control.starts.isNotEmpty, 'a start');
      expect(control.starts, [('w2', AgentProgram.codex)]);
      await close(tester);
    });

    testWidgets('without the link nothing changes', (tester) async {
      await livePhone(tester);
      expect(find.byTooltip('Actions for reviewer'), findsOneWidget);
      links.single.done.complete();
      await untilFound(tester, find.textContaining('Retrying in'));
      expect(find.byTooltip('Actions for reviewer'), findsNothing);
      await tester.tap(nav('spaces'));
      await tester.pump();
      expect(find.byTooltip('New space'), findsNothing);
      await close(tester);
    });
  });

  group('saved lists', () {
    late Directory dir;
    late SnapshotStore store;
    final savedAt = DateTime.now().subtract(const Duration(minutes: 3));

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('shellherd-saved-');
      store = SnapshotStore(dir);
      await store.save(host, HerdrSnapshot.fromJson(_busySession()), savedAt);
    });
    tearDown(() => dir.delete(recursive: true));

    Future<void> sawSaved(WidgetTester tester) async {
      await untilFound(tester, find.text('reviewer'));
      expect(opacityOf(tester, 'reviewer'), lessThan(1));
      expect(find.textContaining('As of '), findsOneWidget);
      expect(find.byTooltip('Actions for reviewer'), findsNothing);
      expect(find.byTooltip('New space'), findsNothing);
    }

    testWidgets('show at once, dimmed, as of when saved and with no actions, '
        'until the link is live', (tester) async {
      final attempt = Completer<FakeLink>();
      script.add(() => attempt.future);
      await pumpScreen(tester, snapshots: store);
      await sawSaved(tester);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      // A pane on the screen holds back its alerts: the saved lists open
      // none.
      await tester.tap(find.text('reviewer'));
      await tester.pump();
      expect(find.byType(PaneScreen), findsNothing);

      attempt.complete(FakeLink(_claudeSession()));
      await live(tester);
      await untilFound(tester, find.text('chatty'));
      expect(find.text('reviewer'), findsNothing);
      expect(find.textContaining('As of'), findsNothing);
      expect(opacityOf(tester, 'chatty'), 1);
      await close(tester);
    });

    testWidgets('with no server they stay, with no spinner', (tester) async {
      script.add(
        failing(
          HerdrNoSocketException('/x/herdr.sock', 'ping', SSHChannelOpenError(2, 'x')),
        ),
      );
      await pumpScreen(tester, snapshots: store);
      await untilFound(tester, find.text('herdr is not running on box.'));
      await sawSaved(tester);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await close(tester);
    });

    testWidgets('after a refused login they stay, with no spinner', (
      tester,
    ) async {
      script.add(failing(SshAuthFailed(host, 'no')));
      await pumpScreen(tester, snapshots: store);
      await untilFound(tester, chip('failed'));
      await sawSaved(tester);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await close(tester);
    });

    testWidgets('while it retries they stay', (tester) async {
      script.add(failing(SshNetworkException(host, 'no route')));
      await pumpScreen(tester, snapshots: store);
      await untilFound(tester, find.textContaining('Retrying in'));
      await sawSaved(tester);
      await close(tester);
    });

    testWidgets('the wide sidebar shows them too, with no actions, and opens '
        'no pane', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final attempt = Completer<FakeLink>();
      script.add(() => attempt.future);
      await pumpScreen(tester, snapshots: store);
      await sawSaved(tester);
      await tester.tap(find.text('reviewer'));
      await tester.pump();
      expect(find.text('Pick a pane'), findsOneWidget);
      attempt.complete(FakeLink(_busySession()));
      await live(tester);
      await untilFound(tester, find.byTooltip('Actions for reviewer'));
      await close(tester);
    });

    testWidgets('the live lists are saved when the screen closes, and shown '
        'by the next one', (tester) async {
      await store.forget(host.id);
      store.remember(host.id);
      script.add(() => FakeLink(_claudeSession()));
      await pumpScreen(tester, snapshots: store);
      await live(tester);
      await close(tester);
      await until(
        tester,
        () => File('${dir.path}/${host.id}.json').existsSync(),
        'the save',
      );
      final attempt = Completer<FakeLink>();
      script.add(() => attempt.future);
      await pumpScreen(tester, snapshots: store);
      await untilFound(tester, find.text('chatty'));
      expect(find.textContaining('As of '), findsOneWidget);
      await close(tester);
    });
  });
}

/// A Herdr app host on another hc session: no space changes, and agent
/// closes that fail as a dropped SSH link does.
class _Refusing implements SessionControl {
  @override
  bool get canChangeSpaces => false;

  @override
  Future<void> closeAgent(String paneId) async =>
      throw SSHStateError('channel gone');

  @override
  Future<void> closeSpace(String spaceId) => throw UnimplementedError();

  @override
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentProgram? agent,
  }) => throw UnimplementedError();

  @override
  Future<void> startAgent(String spaceId, AgentProgram agent) =>
      throw UnimplementedError();

  @override
  bool get canPin => false;

  @override
  Future<void> pinAgent(String paneId, {required bool pinned}) =>
      throw UnimplementedError();
}

/// Pins, as a Herdr app host does, and keeps each pin; with [fail], they
/// fail as a dropped SSH link does.
class _Pinning extends _Refusing {
  _Pinning({this.fail = false});

  final bool fail;
  final pins = <(String, bool)>[];

  @override
  bool get canPin => true;

  @override
  Future<void> pinAgent(String paneId, {required bool pinned}) async {
    if (fail) throw SSHStateError('channel gone');
    pins.add((paneId, pinned));
  }
}

/// Starts agents, as a Herdr app host on another hc session does, and
/// keeps each start.
class _Starting extends _Refusing {
  final starts = <(String, AgentProgram)>[];

  @override
  Future<void> startAgent(String spaceId, AgentProgram agent) async =>
      starts.add((spaceId, agent));
}

/// Gets no answer when it closes an agent.
class _Silent extends _Refusing {
  @override
  Future<void> closeAgent(String paneId) async =>
      throw const HerdrTimeoutException('pane.close', Duration(seconds: 15));

}
