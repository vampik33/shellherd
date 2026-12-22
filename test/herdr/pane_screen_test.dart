/// The pane screen with a fake server, on the real clock.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/pane_history.dart';
import 'package:shellherd/herdr/pane_poller.dart';
import 'package:shellherd/herdr/transcript/slash_commands.dart';
import 'package:shellherd/herdr/ui/pane_screen.dart';
import 'package:shellherd/herdr/ui/slash_menu.dart';

import '../support/fake_hc.dart';
import '../support/fake_herdr.dart';
import '../support/fake_opencode.dart';
import '../support/fake_screens.dart';
import '../support/fake_snapshots.dart';
import '../support/fake_transcripts.dart';
import '../support/live_widgets.dart';
import '../support/poll.dart' as poll;

Map<String, Object?> _session({
  String status = 'working',
  Map<String, Object?> names = const {'agent': 'claude'},
}) => fakeSnapshot(
  workspaces: [fakeWorkspace('w1', 1, 'api', status)],
  tabs: [fakeTab('w1', 'server', status)],
  panes: [fakePane('w1:p1', 'w1', status, names)],
);

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late FakeLink link;
  late HerdrConnection connection;

  FakeHerdr herdr() => link.herdr;
  Finder chip(String label) => find.widgetWithText(Chip, label);
  Finder paneText(String part) => find.textContaining(part, findRichText: true);

  Future<void> open(
    WidgetTester tester, {
    Map<String, Object?>? session,
    void Function(bool shown)? onShown,
    String server = 'herdr',
    FakeScreens? screens,
    bool exactFirst = false,
    SlashCommandLookup? slashCommands,
    String paneId = 'w1:p1',
    PaneDraft? draft,
  }) async {
    link = FakeLink(session ?? _session(), screens?.open, null, slashCommands);
    herdr().paneText = '\x1b[31mred line\x1b[0m\r\nlast line';
    connection = HerdrConnection(
      () async => link.open,
      backoff: (_) => const Duration(minutes: 1),
      debounce: const Duration(milliseconds: 1),
    )..connect();
    await tester.pumpWidget(
      MaterialApp(
        home: PaneScreen(
          connection: connection,
          paneId: paneId,
          onShown: onShown,
          server: server,
          exactFirst: exactFirst,
          draft: draft,
        ),
      ),
    );
    await untilFound(tester, chip('live'));
    if (!exactFirst) await untilFound(tester, paneText('last line'));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    connection.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
  }

  String typed(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  testWidgets('the place names the tab of its own space where another '
      'space has a tab of the same id', (tester) async {
    await open(
      tester,
      session: fakeSnapshot(
        workspaces: [
          fakeWorkspace('w0', 1, 'web', 'idle'),
          fakeWorkspace('w1', 2, 'api', 'working'),
        ],
        tabs: [
          {...fakeTab('w0', 'docs', 'idle'), 'tab_id': 'w1:t1'},
          fakeTab('w1', 'server', 'working'),
        ],
        panes: [fakePane('w1:p1', 'w1', 'working', {'agent': 'claude'})],
      ),
    );
    expect(find.text('api › server › w1:p1'), findsOneWidget);
    await close(tester);
  });

  testWidgets('shows the text, its place and the state of the link', (
    tester,
  ) async {
    await open(tester);
    expect(paneText('red line'), findsOneWidget);
    expect(find.text('claude'), findsOneWidget);
    expect(find.text('api › server › w1:p1'), findsOneWidget);
    expect(chip('live'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the newest line is at the bottom', (tester) async {
    await open(tester);
    expect(
      tester.getTopLeft(paneText('red line')).dy,
      lessThan(tester.getTopLeft(paneText('last line')).dy),
    );
    await close(tester);
  });

  testWidgets('tells whether the pane is on the screen', (tester) async {
    final shown = <bool>[];
    await open(tester, onShown: shown.add);
    expect(shown, [true]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(shown, [true, false]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(shown, [true, false, true]);
    await close(tester);
    expect(shown, [true, false, true, false]);
  });

  testWidgets('a screen on top hides the pane and stops the reads', (
    tester,
  ) async {
    final shown = <bool>[];
    await open(tester, onShown: shown.add);
    final navigator = Navigator.of(tester.element(find.byType(PaneScreen)));
    unawaited(
      navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
    );
    await until(tester, () => shown.length == 2, 'the pane to hide');
    expect(shown, [true, false]);
    final reads = herdr().reads.length;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await tester.pump();
    expect(herdr().reads.length, reads, reason: 'no reads while covered');

    navigator.pop();
    await until(tester, () => shown.length == 3, 'the pane to show');
    expect(shown, [true, false, true]);
    await until(tester, () => herdr().reads.length > reads, 'a read again');
    await close(tester);
  });

  testWidgets('a pane that closes is not on the screen from the start of '
      'its close', (tester) async {
    final shown = <bool>[];
    // The route's animation when the pane left the screen, noted at once: on
    // the real clock a busy machine can finish the close before the test
    // looks.
    AnimationStatus? hiddenAt;
    await open(tester);
    final navigator = Navigator.of(tester.element(find.byType(PaneScreen)));
    late final MaterialPageRoute<void> route;
    route = MaterialPageRoute<void>(
      builder: (_) => PaneScreen(
        connection: connection,
        paneId: 'w1:p1',
        onShown: (s) {
          shown.add(s);
          if (!s) hiddenAt = route.animation!.status;
        },
        server: 'herdr',
      ),
    );
    unawaited(navigator.push(route));
    await tester.pumpAndSettle();
    expect(shown, [true]);
    navigator.pop();
    await tester.pump();
    expect(shown, [true, false]);
    expect(hiddenAt, AnimationStatus.reverse, reason: 'while still closing');
    await tester.pumpAndSettle();
    expect(find.byType(PaneScreen), findsOneWidget);
    expect(shown, [true, false], reason: 'no second false');
    await close(tester);
  });

  testWidgets('a predictive back that commits does not show the pane again', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final shown = <bool>[];
    link = FakeLink(_session(), null, null, null);
    herdr().paneText = 'last line';
    connection = HerdrConnection(
      () async => link.open,
      backoff: (_) => const Duration(minutes: 1),
      debounce: const Duration(milliseconds: 1),
    )..connect();
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        theme: ThemeData(
          pageTransitionsTheme: const PageTransitionsTheme(
            builders: {
              TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
            },
          ),
        ),
        home: const Scaffold(),
      ),
    );
    unawaited(
      navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => PaneScreen(
            connection: connection,
            paneId: 'w1:p1',
            onShown: shown.add,
            server: 'herdr',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(shown, [true]);
    Future<void> gesture(MethodCall call) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          const StandardMethodCodec().encodeMethodCall(call),
          (_) {},
        );
    await gesture(
      const MethodCall('startBackGesture', <String, dynamic>{
        'touchOffset': <double>[5.0, 300.0],
        'progress': 0.0,
        'swipeEdge': 0,
      }),
    );
    await tester.pump();
    await gesture(const MethodCall('commitBackGesture'));
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
    expect(find.byType(PaneScreen), findsNothing);
    expect(shown.skip(shown.indexOf(false)), everyElement(isFalse));
    await close(tester);
  });

  testWidgets('new text appears', (tester) async {
    await open(tester);
    herdr().paneText = 'something new';
    await untilFound(tester, paneText('something new'));
    expect(paneText('red line'), findsNothing);
    await close(tester);
  });

  testWidgets('a tap on a key sends it', (tester) async {
    await open(tester);
    await tester.tap(find.text('ctrl+c'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the key');
    expect(herdr().inputs.single.$1, 'pane.send_keys');
    expect(herdr().inputs.single.$2['keys'], ['ctrl+c']);
    await close(tester);
  });

  testWidgets('the key bar has a sideways key under its herdr name', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('shift+tab'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the key');
    expect(herdr().inputs.single.$2['keys'], ['shift+tab']);
    await close(tester);
  });

  testWidgets('send prompts the agent and empties the field', (tester) async {
    await open(tester);
    expect(find.text('prompt claude…'), findsOneWidget);
    await type(tester, 'fix the bug');
    await tester.tap(find.byTooltip('Send'));
    await until(tester, () => typed(tester).isEmpty, 'the field to empty');
    expect(herdr().inputs.single.$1, 'agent.prompt');
    expect(herdr().inputs.single.$2['text'], 'fix the bug');
    await close(tester);
  });

  for (final (what, after, changed)
      in <(String, Map<String, Object?>, bool Function(Pane?))>[
        (
          'an agent starts in it',
          _session(names: const {'agent': 'claude'}),
          (p) => p?.agent == 'claude',
        ),
        (
          'it closes',
          _session(names: const {})..['panes'] = const [],
          (p) => p == null,
        ),
      ]) {
    testWidgets('text queued behind a key is not sent when $what', (
      tester,
    ) async {
      await open(
        tester,
        session: _session(status: 'idle', names: const {}),
      );
      final hold = herdr().holdInput = Completer<void>();
      await tester.tap(find.text('esc'));
      await until(tester, () => herdr().inputs.length == 1, 'the key');
      await type(tester, 'ls');
      await tester.tap(find.byTooltip('Send'));
      await tester.pump();
      herdr().snapshotJson = after;
      herdr().push();
      await until(
        tester,
        () => changed(connection.snapshot.value?.pane('w1:p1')),
        'the new snapshot',
      );
      herdr().holdInput = null;
      hold.complete();
      await untilFound(
        tester,
        find.text(
          'This pane changed before your text went out. Nothing was sent.',
        ),
      );
      expect(herdr().inputs.map((i) => i.$1), ['pane.send_keys']);
      expect(typed(tester), 'ls');
      await close(tester);
    });
  }

  testWidgets('a pane without an agent gets the text and Enter', (
    tester,
  ) async {
    await open(tester, session: _session(status: 'idle', names: const {}));
    expect(find.text('type to the shell…'), findsOneWidget);
    await type(tester, 'ls');
    await tester.tap(find.byTooltip('Send'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the input');
    expect(herdr().inputs.single.$1, 'pane.send_input');
    expect(herdr().inputs.single.$2['keys'], ['enter']);
    await close(tester);
  });

  group('slash commands', () {
    Finder menu() => find.byType(SlashMenu);
    Finder row(String command) => find.descendant(
      of: menu(),
      matching: find.textContaining(command, findRichText: true),
    );
    final claudeIn = _session(
      names: const {'agent': 'claude', 'cwd': '/work/api'},
    );

    testWidgets('a slash offers the host\'s commands and the built-ins; '
        'typing narrows them; a tap fills the field', (tester) async {
      final asked = <String?>[];
      await open(
        tester,
        session: claudeIn,
        slashCommands: (_, cwd) async {
          asked.add(cwd);
          return const [
            SlashCommand('mine', description: 'My own', argumentHint: '[x]'),
          ];
        },
      );
      expect(menu(), findsNothing);
      await type(tester, '/');
      await untilFound(tester, row('/mine'));
      expect(asked, ['/work/api']);
      expect(row('/compact'), findsOneWidget);
      expect(row('[x]'), findsOneWidget);
      expect(row('My own'), findsOneWidget);

      await type(tester, '/mi');
      expect(row('/mine'), findsOneWidget);
      expect(row('/compact'), findsNothing);

      await tester.tap(row('/mine'));
      await tester.pump();
      expect(typed(tester), '/mine ');
      expect(menu(), findsNothing);
      expect(asked, hasLength(1), reason: 'still current');
      await close(tester);
    });

    testWidgets('a name with no match shows no menu; nor does text after the '
        'name', (tester) async {
      await open(tester, slashCommands: (_, _) async => const []);
      await type(tester, '/zzz');
      await tester.pump();
      expect(menu(), findsNothing);
      await type(tester, '/compact keep it short');
      expect(menu(), findsNothing);
      await close(tester);
    });

    testWidgets('while the host\'s commands load, and when they cannot, the '
        'built-ins show with a note', (tester) async {
      final answer = Completer<List<SlashCommand>>();
      await open(tester, slashCommands: (_, _) => answer.future);
      await type(tester, '/');
      expect(find.text('Reading the commands on the host…'), findsOneWidget);
      expect(row('/clear'), findsOneWidget);
      answer.completeError(StateError('exec failed'));
      await untilFound(
        tester,
        find.text('Cannot read the commands on the host.'),
      );
      expect(row('/clear'), findsOneWidget);
      await close(tester);
    });

    testWidgets('the slash button starts a command in an empty field', (
      tester,
    ) async {
      await open(tester, slashCommands: (_, _) async => const []);
      IconButton button() =>
          tester.widget<IconButton>(find.widgetWithText(IconButton, '/'));
      final field = tester.widget<TextField>(find.byType(TextField));
      // With the field focused already, the cursor must still be after the
      // slash.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.tap(find.byTooltip('Commands'));
      await tester.pump();
      expect(typed(tester), '/');
      expect(
        field.controller!.selection,
        const TextSelection.collapsed(offset: 1),
      );
      await untilFound(tester, row('/compact'));
      await type(tester, 'hello');
      expect(button().onPressed, isNull);
      await close(tester);
    });

    testWidgets('a draft that starts with a slash reads the host\'s '
        'commands', (tester) async {
      final draft = PaneDraft(text: '/mi');
      addTearDown(draft.dispose);
      await open(
        tester,
        draft: draft,
        slashCommands: (_, _) async => const [SlashCommand('mine')],
      );
      await untilFound(tester, row('/mine'));
      await close(tester);
    });

    testWidgets('a terminal of another machine gets only the built-ins', (
      tester,
    ) async {
      var asked = 0;
      await open(
        tester,
        session: fakeSnapshot(
          workspaces: [fakeWorkspace('w1', 1, 'api', 'working')],
          tabs: [fakeTab('w1', 'server', 'working')],
          panes: [
            fakePane('m/p1', 'w1', 'working', const {'agent': 'claude'}),
          ],
        ),
        paneId: 'm/p1',
        slashCommands: (_, _) async {
          asked++;
          return const [SlashCommand('mine')];
        },
      );
      await type(tester, '/');
      await untilFound(tester, row('/compact'));
      expect(row('/mine'), findsNothing);
      expect(asked, 0);
      await close(tester);
    });

    testWidgets('on a short screen with the keyboard up, the menu leaves room '
        'for the composer', (tester) async {
      await open(tester, slashCommands: (_, _) async => const []);
      tester.view.physicalSize = const Size(900, 420);
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      addTearDown(tester.view.reset);
      await type(tester, '/');
      await untilFound(tester, row('/compact'));
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(menu()).height,
        lessThanOrEqualTo(260 / 3 + 2),
        reason: 'a third of 260, and the margin',
      );
      expect(find.byTooltip('Send').hitTestable(), findsOneWidget);
      await close(tester);
    });

    testWidgets('a menu opened before the keyboard comes up shrinks when it '
        'does', (tester) async {
      await open(tester, slashCommands: (_, _) async => const []);
      tester.view.physicalSize = const Size(900, 420);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pump();
      await tester.tap(find.byTooltip('Commands'));
      await untilFound(tester, row('/compact'));
      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(menu()).height,
        lessThanOrEqualTo(260 / 3 + 2),
        reason: 'a third of 260, and the margin',
      );
      expect(find.byTooltip('Send').hitTestable(), findsOneWidget);
      await close(tester);
    });

    final codexIn = _session(
      names: const {'agent': 'codex', 'cwd': '/work/api'},
    );

    testWidgets('in Codex, a slash offers its built-ins and the host\'s '
        'skills; a skill fills the field after a dollar sign', (tester) async {
      final asked = <(AgentKind, String?)>[];
      await open(
        tester,
        session: codexIn,
        slashCommands: (agent, cwd) async {
          asked.add((agent, cwd));
          return const [
            SlashCommand('imagegen', description: 'Images', sign: r'$'),
          ];
        },
      );
      expect(find.byTooltip('Commands'), findsOneWidget);
      await type(tester, '/');
      await untilFound(tester, row('/compact'));
      expect(asked, [(AgentKind.codex, '/work/api')]);
      expect(row('/context'), findsNothing, reason: "Claude Code's");
      expect(row('/goal'), findsNothing);
      await type(tester, '/rev');
      expect(row('/review'), findsOneWidget);
      expect(row('<instructions>'), findsOneWidget);

      // The skills come after the built-ins: the query finds them.
      await type(tester, '/ima');
      await untilFound(tester, row(r'$imagegen'));
      expect(row('Images'), findsOneWidget);
      await tester.tap(row(r'$imagegen'));
      await tester.pump();
      expect(typed(tester), r'$imagegen ');
      expect(menu(), findsNothing);

      await type(tester, '/comp');
      await tester.tap(row('/compact'));
      await tester.pump();
      expect(typed(tester), '/compact ');
      await close(tester);
    });

    testWidgets('in Codex, a dollar sign offers only the skills', (
      tester,
    ) async {
      await open(
        tester,
        session: codexIn,
        slashCommands: (_, _) async => const [
          SlashCommand('imagegen', sign: r'$'),
          SlashCommand('review', description: 'a skill', sign: r'$'),
        ],
      );
      await type(tester, r'$');
      await untilFound(tester, row(r'$imagegen'));
      expect(row(r'$review'), findsOneWidget);
      expect(row('/compact'), findsNothing);
      expect(row('/review'), findsNothing);
      await type(tester, r'$rev');
      expect(row(r'$imagegen'), findsNothing);
      expect(row(r'$review'), findsOneWidget);
      await close(tester);
    });

    testWidgets('in Claude Code, a dollar sign is only text', (tester) async {
      var asked = 0;
      await open(
        tester,
        session: claudeIn,
        slashCommands: (_, _) async {
          asked++;
          return const [];
        },
      );
      await type(tester, r'$HOME');
      await tester.pump();
      expect(menu(), findsNothing);
      expect(asked, 0);
      await close(tester);
    });

    final openCodeIn = _session(
      names: const {'agent': 'opencode', 'cwd': '/work/api'},
    );

    testWidgets('in OpenCode, a slash offers its commands on the host, then '
        'the TUI\'s own that run from the chat', (tester) async {
      final asked = <(AgentKind, String?)>[];
      await open(
        tester,
        session: openCodeIn,
        slashCommands: (agent, cwd) async {
          asked.add((agent, cwd));
          return const [
            SlashCommand('review', description: 'review changes'),
            SlashCommand('mcp:prompt', description: 'An MCP prompt'),
          ];
        },
      );
      expect(find.byTooltip('Commands'), findsOneWidget);
      await type(tester, '/');
      await untilFound(tester, row('/review'));
      expect(asked, [(AgentKind.opencode, '/work/api')]);
      for (final shown in ['/mcp:prompt', '/new', '/compact']) {
        expect(row(shown), findsOneWidget, reason: shown);
      }
      for (final hidden in ['/undo', '/redo', '/btw', '/exit', '/clear']) {
        await type(tester, hidden);
        expect(row(hidden), findsNothing, reason: hidden);
      }
      await type(tester, '/ren');
      expect(row('/rename'), findsOneWidget);
      expect(row('<title>'), findsOneWidget);
      await type(tester, '/');
      await tester.tap(row('/review'));
      await tester.pump();
      expect(typed(tester), '/review ');
      await close(tester);
    });

    testWidgets('in OpenCode, one of its commands sent alone gets a space, '
        'so that OpenCode runs it; anything else goes as typed', (
      tester,
    ) async {
      await open(
        tester,
        session: openCodeIn,
        slashCommands: (_, _) async => const [SlashCommand('review')],
      );
      await type(tester, '/');
      await untilFound(tester, row('/review'));
      Future<String> send(String text) async {
        final before = herdr().inputs.length;
        await type(tester, text);
        await tester.tap(find.widgetWithIcon(IconButton, Icons.arrow_upward));
        await until(tester, () => herdr().inputs.length > before, 'the prompt');
        final (method, params) = herdr().inputs.last;
        expect(method, 'agent.prompt');
        return params['text']! as String;
      }

      expect(await send('/review'), '/review ');
      expect(await send('/review main'), '/review main');
      expect(await send('/new'), '/new', reason: "the TUI's own runs as it is");
      expect(await send('/nothing'), '/nothing');
      expect(await send('review'), 'review');
      await close(tester);
    });

    testWidgets('a pane without Claude Code offers no commands', (
      tester,
    ) async {
      var asked = 0;
      await open(
        tester,
        session: _session(status: 'idle', names: const {}),
        slashCommands: (_, _) async {
          asked++;
          return const [];
        },
      );
      expect(find.byTooltip('Commands'), findsNothing);
      await type(tester, '/');
      await tester.pump();
      expect(menu(), findsNothing);
      expect(asked, 0);
      await close(tester);
    });
  });

  testWidgets('send needs text', (tester) async {
    await open(tester);
    IconButton button() => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.arrow_upward),
    );
    expect(button().onPressed, isNull);
    await type(tester, '   ');
    expect(button().onPressed, isNull);
    await type(tester, 'x');
    expect(button().onPressed, isNotNull);
    await close(tester);
  });

  testWidgets('a second send waits for the first', (tester) async {
    await open(tester);
    herdr().holdInput = Completer();
    await type(tester, 'one');
    await tester.tap(find.byTooltip('Send'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the input');
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward),
          )
          .onPressed,
      isNull,
    );
    herdr().holdInput!.complete();
    herdr().holdInput = null;
    await until(tester, () => typed(tester).isEmpty, 'the field to empty');
    await close(tester);
  });

  testWidgets('text typed during a send stays', (tester) async {
    await open(tester);
    herdr().holdInput = Completer();
    await type(tester, 'one');
    await tester.tap(find.byTooltip('Send'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the input');
    await type(tester, 'one more');
    herdr().holdInput!.complete();
    herdr().holdInput = null;
    await until(
      tester,
      () =>
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.arrow_upward),
              )
              .onPressed !=
          null,
      'the send to end',
    );
    expect(typed(tester), 'one more');
    await close(tester);
  });

  testWidgets('a blocked agent keeps the text and says why', (tester) async {
    await open(tester);
    herdr().errors['agent.prompt'] = ['agent_blocked'];
    await type(tester, 'precious');
    await tester.tap(find.byTooltip('Send'));
    await untilFound(
      tester,
      find.text('The agent is waiting for an answer. Your text was not sent.'),
    );
    expect(typed(tester), 'precious');
    expect(herdr().count('agent.prompt'), 1, reason: 'it does not send again');

    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(find.textContaining('waiting for an answer'), findsNothing);
    await close(tester);
  });

  testWidgets('an agent that is not in front keeps the text and says why', (
    tester,
  ) async {
    await open(tester);
    herdr().errors['agent.prompt'] = ['agent_not_ready'];
    await type(tester, 'precious');
    await tester.tap(find.byTooltip('Send'));
    await untilFound(
      tester,
      find.text(
        'The agent is not running in this pane now. Your text was not sent.',
      ),
    );
    expect(typed(tester), 'precious');
    expect(herdr().count('pane.send_input'), 0, reason: 'not to the shell');
    await close(tester);
  });

  testWidgets('a timeout does not claim that nothing arrived', (tester) async {
    await open(tester);
    herdr().torn.add('agent.prompt');
    await type(tester, 'maybe');
    await tester.tap(find.byTooltip('Send'));
    await untilFound(
      tester,
      find.text('No answer from herdr. The input may have arrived anyway.'),
    );
    expect(typed(tester), 'maybe');
    await close(tester);
  });

  testWidgets('send works again after a channel failure', (tester) async {
    await open(tester);
    herdr().broken.add('agent.prompt');
    await type(tester, 'again');
    await tester.tap(find.byTooltip('Send'));
    await untilFound(
      tester,
      find.text('No answer from herdr. The input may have arrived anyway.'),
    );
    herdr().broken.clear();
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await until(tester, () => typed(tester).isEmpty, 'the field to empty');
    expect(herdr().inputs.single.$2['text'], 'again');
    await close(tester);
  });

  testWidgets('leaving the pane drops the input that still waits', (
    tester,
  ) async {
    await open(tester);
    herdr().holdInput = Completer();
    await tester.tap(find.text('esc'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the first key');
    await tester.tap(find.text('enter'));
    await tester.pump();

    await tester.pumpWidget(const SizedBox());
    herdr().holdInput!.complete();
    herdr().holdInput = null;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(herdr().inputs, hasLength(1));
    expect(herdr().inputs.single.$2['keys'], ['esc']);
    connection.dispose();
  });

  testWidgets('a blocked agent gets the quick answers', (tester) async {
    await open(tester, session: _session(status: 'blocked'));
    expect(find.text('needs you'), findsOneWidget);
    await tester.tap(find.text('2'));
    await until(tester, () => herdr().inputs.isNotEmpty, 'the answer');
    expect(herdr().inputs.single.$1, 'pane.send_keys');
    expect(herdr().inputs.single.$2['keys'], ['2']);
    await close(tester);
  });

  testWidgets('the quick answers leave with the block', (tester) async {
    await open(tester, session: _session(status: 'blocked'));
    herdr().snapshotJson = _session();
    herdr().push();
    await untilGone(tester, find.text('needs you'));
    await close(tester);
  });

  testWidgets('an agent that is not blocked gets no quick answers', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('needs you'), findsNothing);
    await close(tester);
  });

  testWidgets('the exact screen reads the visible source', (tester) async {
    await open(tester);
    herdr().paneTexts['visible'] = 'exact\r\n\r\nscreen';
    await tester.tap(find.byTooltip('Exact screen'));
    await untilFound(tester, paneText('exact'));
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(herdr().reads.last['source'], 'visible');
    await tester.tap(find.byTooltip('Screen read again'));
    await untilFound(
      tester,
      find.text('Read again every few seconds: herdr sends no live screen.'),
    );

    await tester.tap(find.byTooltip('Text view'));
    await untilFound(tester, paneText('last line'));
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.byTooltip('Screen read again'), findsNothing);
    await close(tester);
  });

  group('with a screen stream', () {
    late FakeScreens screens;

    Map<String, Object?> sized() => fakeSnapshot(
      workspaces: [fakeWorkspace('w1', 1, 'api', 'working')],
      tabs: [fakeTab('w1', 'server', 'working')],
      panes: [fakePane('w1:p1', 'w1', 'working', {'agent': 'claude'})],
      layouts: [
        fakeLayout('w1:t1', {'w1:p1': (12, 3)}),
      ],
    );

    Future<FakeScreenChannel> exact(WidgetTester tester) async {
      screens = FakeScreens();
      await open(tester, session: sized(), screens: screens);
      expect(screens.opened, isEmpty, reason: 'the text view reads');
      await tester.tap(find.byTooltip('Exact screen'));
      await until(tester, () => screens.opened.isNotEmpty, 'an observer');
      return screens.last;
    }

    testWidgets('the exact screen shows it at the pane size', (tester) async {
      final channel = await exact(tester);
      expect(channel.size, const PaneSize(12, 3));
      final reads = herdr().reads.length;
      channel.frame('\x1b[2J\x1b[1;1H\x1b[32mgreen top\x1b[0m\x1b[3;1Hbottom row');
      await untilFound(tester, paneText('bottom row'));
      expect(paneText('green top'), findsOneWidget);
      await tester.tap(find.byTooltip('Live screen'));
      await untilFound(
        tester,
        find.text(
          'Live: herdr sends each change of the screen as it happens.',
        ),
      );
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 50));
      expect(herdr().reads.length, reads, reason: 'no reads beside it');

      await tester.tap(find.byTooltip('Text view'));
      await untilFound(tester, paneText('last line'));
      expect(channel.closed, isTrue);
      await close(tester);
    });

    testWidgets('a pane can open on it, without a read', (tester) async {
      screens = FakeScreens();
      await open(tester, session: sized(), screens: screens, exactFirst: true);
      await until(tester, () => screens.opened.isNotEmpty, 'an observer');
      screens.last.frame('first screen');
      await untilFound(tester, paneText('first screen'));
      expect(find.byTooltip('Text view'), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(herdr().reads, isEmpty);
      await close(tester);
    });

    testWidgets('without the pane size the exact screen reads it', (
      tester,
    ) async {
      screens = FakeScreens();
      await open(tester, screens: screens);
      herdr().paneTexts['visible'] = 'no layouts';
      await tester.tap(find.byTooltip('Exact screen'));
      await untilFound(tester, paneText('no layouts'));
      expect(herdr().reads.last['source'], 'visible');
      expect(screens.opened, isEmpty);
      await close(tester);
    });

    testWidgets('it stops while the pane is hidden', (tester) async {
      final channel = await exact(tester);
      channel.frame('one');
      await untilFound(tester, paneText('one'));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(channel.closed, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(tester, () => screens.opened.length == 2, 'a new observer');
      await close(tester);
    });

    testWidgets('without it the exact screen reads the visible source', (
      tester,
    ) async {
      final channel = await exact(tester);
      herdr().paneTexts['visible'] = 'read instead';
      channel.fail(
        const HerdrConnectException(
          'terminal session observe',
          'exit 127: herdr is not on the PATH\nmore detail',
        ),
      );
      await untilFound(tester, paneText('read instead'));
      expect(herdr().reads.last['source'], 'visible');
      expect(find.byTooltip('Live screen'), findsNothing);
      await tester.tap(find.byTooltip('Screen read again'));
      await untilFound(
        tester,
        find.text(
          'Read again every few seconds: the live screen did not start '
          '(HerdrConnectException: terminal session observe: exit 127: herdr '
          'is not on the PATH). It is tried again after the next reconnect.',
        ),
      );
      await close(tester);
    });

    testWidgets('a pane that closes says so', (tester) async {
      final channel = await exact(tester);
      channel.frame('bye');
      await untilFound(tester, paneText('bye'));
      channel.closedRecord('terminal attach ended: terminal t1 not found');
      await untilFound(tester, find.text('This pane is closed.'));
      expect(find.byType(TextField), findsNothing);
      await close(tester);
    });

    testWidgets('a dropped link keeps the last screen, dimmed', (tester) async {
      final channel = await exact(tester);
      channel.frame('kept');
      await untilFound(tester, paneText('kept'));
      link.done.complete();
      await untilFound(tester, chip('retrying'));
      expect(channel.closed, isTrue);
      final opacity = tester.widget<Opacity>(
        find.ancestor(of: paneText('kept'), matching: find.byType(Opacity)).first,
      );
      expect(opacity.opacity, lessThan(1));
      await close(tester);
    });

    /// Drops the link after a streamed frame and reconnects to a new link,
    /// set up by [prepare], whose snapshot has no pane size.
    Future<void> reconnectWithoutSize(
      WidgetTester tester,
      void Function(FakeHerdr next) prepare,
    ) async {
      final channel = await exact(tester);
      channel.frame('stale');
      await untilFound(tester, paneText('stale'));
      link.done.complete();
      await untilFound(tester, chip('retrying'));
      link = FakeLink(_session(), screens.open);
      prepare(herdr());
      connection.connect();
      await untilFound(tester, chip('live'));
    }

    testWidgets('a pane gone over a reconnect says so', (tester) async {
      await reconnectWithoutSize(
        tester,
        (next) => next.errors['pane.read'] = ['pane_not_found'],
      );
      await untilFound(tester, find.text('This pane is closed.'));
      await close(tester);
    });

    testWidgets('a reconnect without the pane size reads the screen', (
      tester,
    ) async {
      await reconnectWithoutSize(
        tester,
        (next) => next.paneTexts['visible'] = 'fresh',
      );
      await untilFound(tester, paneText('fresh'));
      expect(find.byTooltip('Screen read again'), findsOneWidget);
      expect(find.byTooltip('Live screen'), findsNothing);
      await close(tester);
    });
  });

  testWidgets('a closed pane says so and offers no input', (tester) async {
    await open(tester);
    herdr().errors['pane.read'] = ['pane_not_found'];
    await untilFound(tester, find.text('This pane is closed.'));
    expect(paneText('last line'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.text('esc'), findsNothing);
    await close(tester);
  });

  testWidgets('the first connect shows loading, not a lost link', (
    tester,
  ) async {
    link = FakeLink(_session());
    herdr().paneText = 'last line';
    final gate = Completer<void>();
    connection = HerdrConnection(
      () async {
        await gate.future;
        return link.open;
      },
      backoff: (_) => const Duration(minutes: 1),
      debounce: const Duration(milliseconds: 1),
    )..connect();
    await tester.pumpWidget(
      MaterialApp(
        home: PaneScreen(connection: connection, paneId: 'w1:p1'),
      ),
    );
    await untilFound(tester, chip('connecting'));
    expect(find.text('Connecting to herdr…'), findsOneWidget);
    expect(find.textContaining('No link'), findsNothing);

    gate.complete();
    await untilFound(tester, paneText('last line'));
    expect(find.textContaining('No link'), findsNothing);
    expect(find.text('Connecting to herdr…'), findsNothing);
    await close(tester);
  });

  for (final (label, error, message) in <(String, Object, String)>[
    (
      'no herdr',
      HerdrConnectException('ping', SSHChannelOpenError(2, 'x')),
      'herdr is not running on box.',
    ),
    (
      'failed',
      const HerdrProtocolException('bad'),
      'herdr on box sent something this app cannot read.',
    ),
  ]) {
    testWidgets('a first connect that ends $label says why, offers a retry '
        'and shows no loading', (tester) async {
      var opens = 0;
      connection = HerdrConnection(
        () async {
          opens++;
          throw error;
        },
        backoff: (_) => const Duration(minutes: 1),
        debounce: const Duration(milliseconds: 1),
      )..connect();
      await tester.pumpWidget(
        MaterialApp(
          home: PaneScreen(connection: connection, paneId: 'w1:p1', pc: 'box'),
        ),
      );
      await untilFound(tester, chip(label));
      expect(find.text(message), findsOneWidget);
      expect(find.textContaining('$error'), findsOneWidget);
      expect(find.textContaining('No link'), findsNothing);
      await tester.tap(find.text('Retry'));
      await until(tester, () => opens == 2, 'another attempt');
      await untilFound(tester, chip(label));
      expect(find.text('Loading the pane…'), findsNothing);
      expect(find.text('Connecting to herdr…'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await close(tester);
    });
  }

  testWidgets('a dropped link dims the text; a tap sends nothing', (
    tester,
  ) async {
    await open(tester);
    link.done.complete();
    await untilFound(tester, chip('retrying'));
    expect(
      find.text('No link to herdr. This text may be old.'),
      findsOneWidget,
    );
    final opacity = tester.widget<Opacity>(
      find.ancestor(of: paneText('last line'), matching: find.byType(Opacity)).first,
    );
    expect(opacity.opacity, lessThan(1));

    await tester.tap(find.text('esc'));
    await untilFound(tester, find.text('No link to herdr. Nothing was sent.'));
    expect(herdr().inputs, isEmpty);
    await close(tester);
  });

  testWidgets('a tap during the first connect is forgotten once it is up', (
    tester,
  ) async {
    link = FakeLink(_session());
    herdr().paneText = 'last line';
    final gate = Completer<void>();
    connection = HerdrConnection(
      () async {
        await gate.future;
        return link.open;
      },
      backoff: (_) => const Duration(minutes: 1),
      debounce: const Duration(milliseconds: 1),
    )..connect();
    await tester.pumpWidget(
      MaterialApp(
        home: PaneScreen(connection: connection, paneId: 'w1:p1'),
      ),
    );
    await untilFound(tester, chip('connecting'));
    await tester.tap(find.text('esc'));
    await untilFound(tester, find.text('No link to herdr. Nothing was sent.'));

    gate.complete();
    await untilFound(tester, chip('live'));
    await untilGone(tester, find.text('No link to herdr. Nothing was sent.'));
    expect(herdr().inputs, isEmpty);
    await close(tester);
  });

  testWidgets('a reconnect clears "nothing was sent" but no other failure', (
    tester,
  ) async {
    await open(tester);
    link.done.complete();
    await untilFound(tester, chip('retrying'));
    await tester.tap(find.text('esc'));
    await untilFound(tester, find.text('No link to herdr. Nothing was sent.'));
    link = FakeLink(_session());
    herdr().paneText = 'last line';
    connection.connect();
    await untilFound(tester, chip('live'));
    await untilGone(tester, find.text('No link to herdr. Nothing was sent.'));

    herdr().errors['pane.send_keys'] = ['agent_blocked'];
    await tester.tap(find.text('esc'));
    const blocked =
        'The agent is waiting for an answer. Your text was not sent.';
    await untilFound(tester, find.text(blocked));
    link.done.complete();
    await untilFound(tester, chip('retrying'));
    link = FakeLink(_session());
    connection.connect();
    await untilFound(tester, chip('live'));
    expect(find.text(blocked), findsOneWidget);
    await close(tester);
  });

  testWidgets('messages name the server of the host', (tester) async {
    await open(tester, server: 'Herdr app');
    link.done.complete();
    await untilFound(
      tester,
      find.text('No link to Herdr app. This text may be old.'),
    );
    await tester.tap(find.text('esc'));
    await untilFound(
      tester,
      find.text('No link to Herdr app. Nothing was sent.'),
    );
    await close(tester);
  });

  testWidgets('a failed read shows why', (tester) async {
    await open(tester);
    herdr().errors['pane.read'] = ['internal'];
    await untilFound(tester, find.text('Cannot read this pane.'));
    await untilGone(tester, find.text('Cannot read this pane.'));
    await close(tester);
  });

  testWidgets('the text stays still while the user reads further up', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester);
    herdr().paneText = [for (var i = 0; i < 100; i++) 'row $i'].join('\r\n');
    await untilFound(tester, paneText('row 99'));

    await tester.drag(find.byType(ListView).first, const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(paneText('row 99'), findsNothing);
    final before = tester.getTopLeft(paneText('row 80')).dy;

    herdr().paneText = [for (var i = 0; i < 101; i++) 'row $i'].join('\r\n');
    final after = herdr().count('pane.read');
    await until(tester, () => herdr().count('pane.read') > after + 1, 'reads');
    await tester.pump();
    expect(tester.getTopLeft(paneText('row 80')).dy, before);

    await tester.drag(find.byType(ListView).first, const Offset(0, -2000));
    await tester.pumpAndSettle();
    await untilFound(tester, paneText('row 100'));
    await close(tester);
  });

  group('older lines', () {
    final paneList = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;

    /// Scrolls until [found] shows, a step at a time so as not to pass
    /// it: up for a positive [step], down for a negative one.
    Future<void> scrollTo(
      WidgetTester tester,
      Finder found, {
      double step = 300,
    }) async {
      await tester.scrollUntilVisible(
        found,
        step,
        scrollable: paneList,
        maxScrolls: 400,
      );
      await untilStill(tester);
    }

    Future<void> scrollUpTo(WidgetTester tester, Finder found) =>
        scrollTo(tester, found);

    List<int> depths() => [
      for (final r in herdr().reads)
        if (r['lines'] case final int n when n != 400) n,
    ];

    Future<void> openLong(
      WidgetTester tester, {
      int lines = 3000,
      int? maxReadLines,
    }) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await open(tester);
      herdr()
        ..paneLines = [for (var i = 0; i < lines; i++) 'row $i\r']
        ..maxReadLines = maxReadLines;
      await untilFound(tester, paneText('row ${lines - 1}'));
    }

    testWidgets('load above at the top, and the text stays still', (
      tester,
    ) async {
      await openLong(tester);
      // Far enough from the top that nothing loads yet.
      await scrollUpTo(tester, paneText('row 2680'));
      expect(depths(), isEmpty);
      // New output, which the deep read brings, stays below, not shown
      // while the user reads up here.
      herdr().paneLines = [for (var i = 0; i < 3005; i++) 'row $i\r'];
      // The test client gives up on a read after 2 s.
      herdr().holdReads = Completer();
      await scrollUpTo(tester, paneText('row 2600'));
      await untilFound(tester, find.text('Loading older lines…'));
      await untilStill(tester, paneText('row 2600'));
      final before = tester.getTopLeft(paneText('row 2600')).dy;

      herdr().holdReads!.complete();
      herdr().holdReads = null;
      await untilGone(tester, find.text('Loading older lines…'));
      await tester.pump();
      expect(tester.getTopLeft(paneText('row 2600')).dy, before);
      expect(depths(), [2000]);

      // The next step brings the rest: it is shorter than it asked for.
      await scrollUpTo(tester, paneText('row 0'));
      // A spinner would show if another step were to load.
      await untilGone(tester, find.text('Loading older lines…'));
      expect(depths(), [2000, 5000]);
      expect(paneText('row 999'), findsNothing, reason: 'far below');
      await close(tester);
    });

    testWidgets('a read that brings no more ends the loads, as herdr\'s '
        'cap of its reads does', (tester) async {
      await openLong(tester, maxReadLines: 1000);
      await scrollUpTo(tester, paneText('row 2000'));
      await untilGone(tester, find.text('Loading older lines…'));
      expect(depths(), [2000]);
      expect(paneText('row 1999'), findsNothing);
      await close(tester);
    });

    for (final (closed, what) in [
      (false, 'a colour that older lines leave on runs on into what shows'),
      (true, 'older lines that end their colour leave what shows as it was'),
    ]) {
      testWidgets(what, (tester) async {
        await openLong(tester);
        herdr().paneLines = [
          for (var i = 0; i < 3000; i++)
            i == 2500
                ? '\x1b[31mrow $i${closed ? '\x1b[0m' : ''}\r'
                : 'row $i\r',
        ];
        Color? colourOf(String text) => tester
            .widgetList<Text>(find.byType(Text))
            .map((t) => t.textSpan)
            .whereType<TextSpan>()
            .firstWhere((s) => s.toPlainText().contains(text))
            .children!
            .whereType<TextSpan>()
            .first
            .style
            ?.color;
        await scrollUpTo(tester, paneText('row 2650'));
        final before = colourOf('row 2650');
        await scrollUpTo(tester, paneText('row 2500'));
        final red = colourOf('row 2500');
        expect(red, isNot(before));
        await scrollTo(tester, paneText('row 2650'), step: -300);
        expect(colourOf('row 2650'), closed ? before : red);
        await close(tester);
      });
    }

    testWidgets('blank lines that herdr leaves out at the end do not end the '
        'loads', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await open(
        tester,
        session: fakeSnapshot(
          workspaces: [fakeWorkspace('w1', 1, 'api', 'idle')],
          tabs: [fakeTab('w1', 'server', 'idle')],
          panes: [fakePane('w1:p1', 'w1', 'idle', const {})],
          layouts: [
            fakeLayout('w1:t1', {'w1:p1': (80, 40)}),
          ],
        ),
      );
      // The cursor sits below the output: the 400-line read has 394.
      herdr().paneLines = [
        for (var i = 0; i < 3000; i++) 'row $i\r',
        for (var i = 0; i < 6; i++) '',
      ];
      await untilFound(tester, paneText('row 2999'));
      await scrollUpTo(tester, paneText('row 2500'));
      expect(depths(), [2000]);
      await close(tester);
    });

    testWidgets('a short text loads nothing more', (tester) async {
      await openLong(tester, lines: 40);
      await scrollUpTo(tester, paneText('row 0'));
      expect(depths(), isEmpty);
      expect(find.text('Loading older lines…'), findsNothing);
      await close(tester);
    });

    testWidgets('a failed load offers to try again', (tester) async {
      await openLong(tester);
      herdr().readError = (params) =>
          params['lines'] == 2000 ? 'internal' : null;
      await scrollUpTo(tester, paneText('row 2600'));
      await untilFound(
        tester,
        find.text('Cannot load older lines. Tap to try again.'),
      );
      herdr().readError = null;
      await tester.tap(find.text('Cannot load older lines. Tap to try again.'));
      await scrollUpTo(tester, paneText('row 1000'));
      // Row 1000 is the top now: the next step may load already.
      expect(depths().take(2), [2000, 2000]);
      await close(tester);
    });

    testWidgets('back at the bottom, the text follows the pane again', (
      tester,
    ) async {
      await openLong(tester);
      await scrollUpTo(tester, paneText('row 2600'));
      await until(tester, () => depths().length == 1, 'a load');
      await scrollUpTo(tester, paneText('row 2500'));
      herdr().paneLines = [for (var i = 0; i < 3001; i++) 'row $i\r'];
      await scrollTo(tester, paneText('row 3000'), step: -300);
      // The live text is the last 400 lines again: the next top loads
      // from the first step.
      await scrollUpTo(tester, paneText('row 2601'));
      await until(tester, () => depths().length == 2, 'a load');
      expect(depths(), [2000, 2000]);
      await close(tester);
    });

    /// Scrolls up to row 2600, the top of the text, with the reads held,
    /// then lets them go; returns where row 2600 stood while they were.
    Future<double> loadAtTop(WidgetTester tester) async {
      await scrollUpTo(tester, paneText('row 2680'));
      herdr().holdReads = Completer();
      await scrollUpTo(tester, paneText('row 2600'));
      await untilFound(tester, find.text('Loading older lines…'));
      await untilStill(tester, paneText('row 2600'));
      final before = tester.getTopLeft(paneText('row 2600')).dy;
      herdr().holdReads!.complete();
      herdr().holdReads = null;
      await untilGone(tester, find.text('Loading older lines…'));
      await tester.pump();
      return before;
    }

    testWidgets('a read without the top of the text goes on to the next '
        'step, and the text stays still', (tester) async {
      await openLong(tester);
      // So much new output that the read of 2000 does not reach row 2600;
      // the read of 5000 has all of it.
      herdr().paneLines = [for (var i = 0; i < 4700; i++) 'row $i\r'];
      final before = await loadAtTop(tester);
      expect(tester.getTopLeft(paneText('row 2600')).dy, before);
      expect(depths(), [2000, 5000]);
      await scrollUpTo(tester, paneText('row 0'));
      await close(tester);
    });

    testWidgets('where no step holds the top of the text, the text stays and '
        'the top says so', (tester) async {
      await openLong(tester);
      herdr().paneLines = [for (var i = 0; i < 12000; i++) 'other $i\r'];
      // The top row changes its height: where the rows stand may too.
      await loadAtTop(tester);
      expect(depths(), [2000, 5000, 10000]);
      expect(find.text('Older lines are not loaded.'), findsOneWidget);
      expect(paneText('row 2600'), findsOneWidget);
      expect(paneText('other'), findsNothing);
      await close(tester);
    });

    testWidgets('a full read that starts at the top of the text goes on to '
        'the next step', (tester) async {
      await openLong(tester);
      // The read of 2000 starts at row 2600: nothing older in it.
      herdr().paneLines = [for (var i = 0; i < 4600; i++) 'row $i\r'];
      final before = await loadAtTop(tester);
      expect(tester.getTopLeft(paneText('row 2600')).dy, before);
      expect(depths(), [2000, 5000]);
      await scrollUpTo(tester, paneText('row 0'));
      await close(tester);
    });
  });

  testWidgets('long names and long lines fit a phone', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final long = 'very-long-name-' * 6;
    final session = fakeSnapshot(
      workspaces: [fakeWorkspace('w1', 1, long, 'blocked')],
      tabs: [fakeTab('w1', long, 'blocked')],
      panes: [fakePane('w1:p1', 'w1', 'blocked', {'agent': 'c', 'label': long})],
    );
    await open(tester, session: session);
    herdr().paneText = 'x' * 500;
    await untilFound(tester, paneText('xxxx'));
    expect(tester.takeException(), isNull);
    // The exact screen has one more icon in the top bar.
    await tester.tap(find.byTooltip('Exact screen'));
    await untilFound(tester, find.byTooltip('Screen read again'));
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  group('on the Herdr app', () {
    late FakeHc hc;
    late HerdrConnection hcConnection;
    late FakeTranscripts transcripts;
    const hcSession = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
    const openCodeSession = 'ses_d77d410e9ffevESYx6uBN9QTaG';

    /// [hc] with t1 done: turn 2, seen 1. With [failFirst], the first dial
    /// fails and the link comes a moment later.
    Future<void> openHc(
      WidgetTester tester, {
      bool failFirst = false,
      bool holdGets = false,
      bool failReads = false,
      bool chat = false,
      FakeOpenCode? openCode,
      SlashCommandLookup? slashCommands,
    }) async {
      transcripts = FakeTranscripts();
      hc = FakeHc()
        ..holdGets = holdGets ? Completer() : null
        ..terminals = [
          {
            ...hcTerminal(
              't1',
              status: openCode == null
                  ? {'state': 'idle', 'app': 'claude-code'}
                  : {'state': 'working', 'app': 'opencode'},
              turn: 2,
              labels: {
                'herdr.space': 's1',
                'herdr.tab': 'b1',
                'herdr.seen': '1',
              },
            ),
            if (openCode != null)
              'records': {
                openCodeSession: {'app': 'opencode', 'state': 'working'},
              },
          },
        ];
      if (failFirst) hc.dialer.failWith = StateError('not yet');
      if (failReads) hc.errors['terminal.read'] = List.filled(100, 'internal', growable: true);
      hcConnection = HerdrConnection(
        () async {
          final client = await hc.connect();
          return OpenLink.hc(
            client,
            done: client.done,
            close: ({broken = false}) => client.close(),
            transcripts: chat ? transcripts.open : null,
            claudeSessions: chat
                ? (pids) async => {for (final p in pids) p: hcSession}
                : null,
            openCode: openCode?.read,
            slashCommands: slashCommands,
          );
        },
        backoff: (_) => const Duration(milliseconds: 50),
        debounce: const Duration(milliseconds: 1),
      )..connect();
      await tester.pumpWidget(
        MaterialApp(
          home: PaneScreen(
            connection: hcConnection,
            paneId: 't1',
            server: 'the Herdr app',
          ),
        ),
      );
      if (failFirst) {
        await until(
          tester,
          () => hcConnection.state.value is! LinkConnecting,
          'the failed dial',
        );
        hc.dialer.failWith = null;
      }
      // The chat can come before the first read of the pane's text.
      if (!failReads && !chat && openCode == null) {
        await untilFound(tester, paneText('hello'));
      }
    }

    Future<void> settle(WidgetTester tester) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
    }

    Future<void> closeHc(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      hcConnection.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    List<Map<String, Object?>> labels() => [
      for (final (m, p) in hc.requests)
        if (m == 'terminal.label') p,
    ];

    testWidgets('the exact screen is live, at the terminal\'s grid, with no '
        'reads beside it', (tester) async {
      await openHc(tester);
      await tester.tap(find.byTooltip('Exact screen'));
      await until(tester, () => hc.screens.isNotEmpty, 'an attach');
      expect(
        (hc.screens.single.params['cols'], hc.screens.single.params['rows']),
        (80, 24),
      );
      // The text view's last read also shows hello: wait for the stream.
      await untilFound(tester, find.byTooltip('Live screen'));
      await tester.tap(find.byTooltip('Live screen'));
      await untilFound(
        tester,
        find.text(
          'Live: the Herdr app sends each change of the screen as it '
          'happens.',
        ),
      );
      final reads = hc.count('terminal.read');
      hc.output('t1', ' there');
      await untilFound(tester, paneText('hello there'));
      // Longer than the poller's longest wait between reads: a poller that
      // ran would read in it.
      await Future<void>.delayed(
        PanePoller.defaultSlow + const Duration(milliseconds: 500),
      );
      await tester.pump();
      expect(hc.count('terminal.read'), reads, reason: 'no reads beside it');

      await tester.tap(find.byTooltip('Text view'));
      await untilFound(tester, paneText('hello'));
      await until(tester, () => hc.screens.single.detached, 'the detach');
      // The positive control: the text view's poller reads.
      final textReads = hc.count('terminal.read');
      await until(
        tester,
        () => hc.count('terminal.read') > textReads,
        'a read for the text view',
      );
      await closeHc(tester);
    });

    testWidgets('an OpenCode agent shows the chat of the session its status '
        'names, and keeps it once idle', (tester) async {
      final server = FakeOpenCode()
        ..add('fix the login bug')
        ..add('Found it.', type: 'assistant');
      await openHc(tester, openCode: server);
      await untilFound(tester, paneText('Found it.'));
      expect(server.calls.first.session, openCodeSession);
      expect(transcripts.opened, isEmpty);
      server.add('Fixed it.', type: 'assistant');
      hc.event(
        'status',
        terminal: 't1',
        data: {
          'status': {'state': 'idle', 'app': 'opencode'},
          'records': <String, Object?>{},
        },
      );
      // Once it stops, the chat reads its last parts.
      await untilFound(tester, paneText('Fixed it.'));
      expect(server.calls.last.session, openCodeSession);
      await closeHc(tester);
    });

    testWidgets('an OpenCode agent offers its commands; one sent alone gets '
        'a space', (tester) async {
      final server = FakeOpenCode()
        ..add('fix the login bug')
        ..add('Found it.', type: 'assistant');
      final asked = <AgentKind>[];
      await openHc(
        tester,
        openCode: server,
        slashCommands: (agent, _) async {
          asked.add(agent);
          return const [SlashCommand('review', description: 'review changes')];
        },
      );
      await untilFound(tester, paneText('Found it.'));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();
      await untilFound(tester, find.textContaining('/review'));
      expect(asked, [AgentKind.opencode]);
      expect(find.textContaining('/rename'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '/review');
      await tester.pump();
      await tester.tap(find.widgetWithIcon(IconButton, Icons.arrow_upward));
      await until(
        tester,
        () => hc.requests.any((r) => r.$1 == 'terminal.send'),
        'the prompt',
      );
      final (_, params) = hc.requests.lastWhere((r) => r.$1 == 'terminal.send');
      expect(params['text'], '/review ');
      await closeHc(tester);
    });

    testWidgets('a turn that ends while the exact screen streams is marked '
        'seen, with no reads', (tester) async {
      await openHc(tester);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      expect(labels().last['labels'], {'herdr.seen': '2'});
      await tester.tap(find.byTooltip('Exact screen'));
      await untilFound(tester, find.byTooltip('Live screen'));
      final reads = hc.count('terminal.read');
      hc.update('t1', turn: 3);
      hc.publish();
      await until(
        tester,
        () => labels().any((l) => (l['labels']! as Map)['herdr.seen'] == '3'),
        'the next turn marked',
      );
      expect(hc.count('terminal.read'), reads, reason: 'the poller rests');
      await closeHc(tester);
    });

    testWidgets('an OpenCode turn that ends while its chat shows is marked '
        'seen only once the read after it is in', (tester) async {
      final server = FakeOpenCode()
        ..add('fix the login bug')
        ..add('Found it.', type: 'assistant');
      await openHc(tester, openCode: server);
      await untilFound(tester, paneText('Found it.'));
      final hold = server.hold = Completer();
      server.add('Fixed it.', type: 'assistant');
      hc.terminals = [
        for (final t in hc.terminals)
          {
            ...t,
            'status': {'state': 'idle', 'app': 'opencode'},
            'turn': 3,
            'records': <String, Object?>{},
          },
      ];
      hc.publish();
      await until(
        tester,
        () => hcConnection.snapshot.value?.pane('t1')?.status == AgentStatus.done,
        'done',
      );
      await settle(tester);
      bool marked() =>
          labels().any((l) => (l['labels']! as Map)['herdr.seen'] == '3');
      expect(marked(), isFalse, reason: 'its last reply is not read yet');
      server.hold = null;
      hold.complete();
      await untilFound(tester, paneText('Fixed it.'));
      await until(tester, marked, 'the turn marked');
      await closeHc(tester);
    });

    testWidgets('a Claude Code agent shows its chat; a turn it finishes '
        'while the chat shows is marked seen', (tester) async {
      await openHc(tester, chat: true);
      await until(
        tester,
        () => transcripts.opened.isNotEmpty,
        'a transcript read',
      );
      expect(transcripts.last.session, claudeSession(hcSession));
      transcripts.last.file([
        claudeUser('fix the login bug'),
        claudeAssistant([claudeText('Fixed it.')]),
      ]);
      await untilFound(tester, paneText('Fixed it.'));
      expect(paneText('hello'), findsNothing);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      expect(labels().last['labels'], {'herdr.seen': '2'});
      final reads = hc.count('terminal.read');
      hc.update('t1', turn: 3);
      hc.publish();
      await until(
        tester,
        () => labels().any((l) => (l['labels']! as Map)['herdr.seen'] == '3'),
        'the next turn marked',
      );
      expect(hc.count('terminal.read'), reads, reason: 'the poller rests');
      await closeHc(tester);
    });

    testWidgets('a Claude Code agent offers the built-in commands without a '
        'lookup', (tester) async {
      await openHc(tester);
      await type(tester, '/');
      await untilFound(
        tester,
        find.descendant(
          of: find.byType(SlashMenu),
          matching: find.textContaining('/compact', findRichText: true),
        ),
      );
      expect(find.text('Reading the commands on the host…'), findsNothing);
      await closeHc(tester);
    });

    const busy = {'complete': false, 'how': 'screen', 'why': 'working'};
    const later = 'Older lines load once the agent is idle. Tap to try again.';

    testWidgets('the older lines of a busy program load once it is idle', (
      tester,
    ) async {
      await openHc(tester);
      int deeper() => [
        for (final (m, p) in hc.requests)
          if (m == 'terminal.read' && p['lines'] == historySteps.first) p,
      ].length;
      hc.historyRead = busy;
      await untilFound(tester, find.text(later));
      expect(deeper(), 0, reason: 'nothing asks while it is busy');
      // A try while it is still busy says the same.
      hc
        ..holdReads = Completer()
        ..holdReadsOver = PanePoller.historyLines;
      await tester.tap(find.text(later));
      await untilFound(tester, find.text('Loading older lines…'));
      hc.holdReads!.complete();
      hc.holdReads = null;
      await untilGone(tester, find.text('Loading older lines…'));
      expect(find.text(later), findsOneWidget);
      expect(deeper(), 1);
      // Idle again: the poll's read brings the history, which is short.
      hc
        ..historyRead = const {'complete': true, 'how': 'stitched'}
        ..text = 'older line\nhello';
      await untilFound(tester, paneText('older line'));
      expect(find.text(later), findsNothing);
      await closeHc(tester);
    });

    testWidgets('a busy screen redrawn as the program goes idle gives way to '
        'the history read above it', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await openHc(tester);
      final paneList = find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first;
      hc
        ..historyRead = busy
        ..text = [for (var i = 0; i < 60; i++) 'busy $i'].join('\n');
      await untilFound(tester, paneText('busy 59'));
      await tester.scrollUntilVisible(
        find.text(later),
        300,
        scrollable: paneList,
      );
      await untilStill(tester);
      // The program goes idle and redraws its screen; the reader stays.
      hc
        ..historyRead = const {'complete': true, 'how': 'stitched'}
        ..text = [
          for (var i = 0; i < 100; i++) 'old $i',
          for (var i = 0; i < 60; i++) 'idle $i',
        ].join('\n');
      final reads = hc.count('terminal.read');
      await until(tester, () => hc.count('terminal.read') > reads, 'a poll');
      expect(paneText('busy 0'), findsOneWidget);
      await tester.tap(find.text(later));
      await tester.scrollUntilVisible(
        paneText('old 0'),
        300,
        scrollable: paneList,
      );
      expect(find.text('Older lines are not loaded.'), findsNothing);
      expect(paneText('busy 0'), findsNothing);
      await closeHc(tester);
    });

    testWidgets('input to a terminal that herdr-core calls unavailable may '
        'have arrived', (tester) async {
      await openHc(tester);
      hc.errors['terminal.send'] = ['unavailable'];
      await type(tester, 'precious');
      await tester.tap(find.byTooltip('Send'));
      await untilFound(
        tester,
        find.textContaining('may have taken your input anyway'),
      );
      expect(typed(tester), 'precious');
      await closeHc(tester);
    });

    testWidgets('a done agent on the screen is marked seen once', (
      tester,
    ) async {
      await openHc(tester);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      expect(labels().single['labels'], {'herdr.seen': '2'});
      // The next turn finishes while it stays on the screen.
      hc.update('t1', turn: 3);
      hc.publish();
      await until(tester, () => labels().length == 2, 'the next turn');
      expect(labels().last['labels'], {'herdr.seen': '3'});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      expect(labels(), hasLength(2), reason: 'once per turn');
      await closeHc(tester);
    });

    testWidgets('a done agent whose text cannot be read stays done', (
      tester,
    ) async {
      await openHc(tester, failReads: true);
      await until(tester, () => hc.count('terminal.read') >= 2, 'reads');
      await settle(tester);
      expect(labels(), isEmpty);
      hc.errors.clear();
      await untilFound(tester, paneText('hello'));
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      expect(labels().single['labels'], {'herdr.seen': '2'});
      await closeHc(tester);
    });

    testWidgets('a "mark unread" from another client stays while shown', (
      tester,
    ) async {
      await openHc(tester);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      hc.update('t1', labels: {'herdr.seen': '1'});
      hc.publish();
      await until(
        tester,
        () => hcConnection.snapshot.value?.pane('t1')?.status == AgentStatus.done,
        'the unread agent',
      );
      await settle(tester);
      expect(labels(), hasLength(1));
      // Nor does it ask the core again on every change.
      final gets = hc.count('terminal.get');
      hc.event('size', terminal: 't1', data: {'cols': 80, 'rows': 24});
      await settle(tester);
      expect(hc.count('terminal.get'), gets);

      // Looking again later marks it again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(tester, () => labels().length == 2, 'the seen label again');
      await closeHc(tester);
    });

    testWidgets('a pane that goes while the core answers is not marked', (
      tester,
    ) async {
      await openHc(tester, holdGets: true);
      await until(tester, () => hc.count('terminal.get') > 0, 'a mark');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      hc.update('t1', turn: 3);
      hc.holdGets!.complete();
      // A hidden app draws no frames: a pump would wait for one.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(labels(), isEmpty);
      // A hidden app draws no frames: the close needs it in front.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await closeHc(tester);
    });

    testWidgets('a pane on the screen before the link is marked once it is up', (
      tester,
    ) async {
      await openHc(tester, failFirst: true);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      expect(labels().single['labels'], {'herdr.seen': '2'});
      await closeHc(tester);
    });

    testWidgets('an agent behind the app in the background stays done', (
      tester,
    ) async {
      await openHc(tester);
      await until(tester, () => labels().isNotEmpty, 'the seen label');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      hc.update('t1', turn: 3);
      hc.publish();
      // A hidden app draws no frames: a pump would wait for one.
      await poll.until(
        () => hcConnection.snapshot.value?.pane('t1')?.status == AgentStatus.done,
        'the next turn',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(labels(), hasLength(1));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(tester, () => labels().length == 2, 'the seen label');
      expect(labels().last['labels'], {'herdr.seen': '3'});
      await closeHc(tester);
    });
  });
}
