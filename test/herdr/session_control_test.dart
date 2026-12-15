import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_app.dart';
import 'package:shellherd/herdr/server_api.dart';

import '../support/fake_hc.dart';
import '../support/fake_herdr.dart';
import '../support/fake_snapshots.dart';

/// herdr's rule for agent names (`invalid_agent_name`, herdr 0.9.5).
final _herdrName = RegExp(r'^[a-z][a-z0-9_-]{0,31}$');

/// Records compare their maps' runtime types too; this compares contents.
void expectChanges(
  List<(String, Map<String, Object?>)> actual,
  List<(String, Map<String, Object?>)> expected,
) => expect(
  [for (final (method, params) in actual) [method, params]],
  [for (final (method, params) in expected) [method, params]],
);

void main() {
  group('herdrAgentName', () {
    test("is herdr's kind and the pane id in letters herdr takes", () {
      expect(herdrAgentName('w1:p2', AgentKind.claude), 'claude-w1-p2');
      expect(herdrAgentName('w1:p2', AgentKind.codex), 'codex-w1-p2');
      expect(herdrAgentName('W12:P3', AgentKind.claude), 'claude-w12-p3');
      expect(herdrAgentName('a.b c', AgentKind.claude), 'claude-a-b-c');
    });

    test('is cut to 32 characters', () {
      final name = herdrAgentName('w1:p${'9' * 40}', AgentKind.claude);
      expect(name, hasLength(32));
      expect(name, startsWith('claude-w1-p999'));
    });

    test('herdr takes it for any pane id', () {
      final random = Random(7);
      for (var i = 0; i < 500; i++) {
        final id = String.fromCharCodes([
          for (var j = 0; j < random.nextInt(60); j++) random.nextInt(0x250),
        ]);
        for (final kind in AgentKind.values) {
          expect(herdrAgentName(id, kind), matches(_herdrName), reason: id);
        }
      }
    });

    test('differs for different panes of a session', () {
      final names = {
        for (var w = 1; w < 20; w++)
          for (var p = 1; p < 50; p++) herdrAgentName('w$w:p$p', AgentKind.claude),
      };
      expect(names, hasLength(19 * 49));
    });
  });

  group('HerdrSessionControl', () {
    late FakeHerdr herdr;
    late HerdrSessionControl control;

    setUp(() {
      herdr = FakeHerdr()..newPane = 'w9:p1';
      control = HerdrSessionControl(herdr.client);
    });

    /// The next snapshots list an agent in [pane], and none elsewhere.
    void agentListedIn(String pane) => herdr.snapshotJson = fakeSnapshot(
      agents: [
        fakeAgent(pane, pane.split(':').first, 'idle', {'agent': 'claude'}),
      ],
    );

    /// The new pane, w9:p1, was closed last.
    void expectNewPaneClosed() => expectChanges(
      [herdr.changes.last],
      [
        ('pane.close', {'pane_id': 'w9:p1'}),
      ],
    );

    test('can change spaces', () {
      expect(control.canChangeSpaces, isTrue);
    });

    test('makes a space without moving the focus, and nothing in it', () async {
      await control.createSpace(name: 'api', folder: '/srv/api');
      expectChanges(herdr.changes, [
        ('workspace.create', {'label': 'api', 'cwd': '/srv/api', 'focus': false}),
      ]);
    });

    test('an empty name and no folder leave both to herdr', () async {
      await control.createSpace(name: '');
      expectChanges(herdr.changes, [
        ('workspace.create', {'focus': false}),
      ]);
    });

    test('starts Claude Code in the first pane of a new space', () async {
      await control.createSpace(name: 'api', agent: AgentKind.claude);
      expect(herdr.changes.map((c) => c.$1), ['workspace.create', 'agent.start']);
      expect(herdr.changes.last.$2, {
        'pane_id': 'w9:p1',
        'name': 'claude-w9-p1',
        'kind': 'claude',
        'timeout_ms': 30000,
      });
    });

    test('starts Codex as herdr kind codex, without its daemon', () async {
      await control.createSpace(name: 'api', agent: AgentKind.codex);
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1', AgentKind.codex);
      expectChanges(herdr.changes.where((c) => c.$1 == 'agent.start').toList(), [
        (
          'agent.start',
          {
            'pane_id': 'w9:p1',
            'name': 'codex-w9-p1',
            'kind': 'codex',
            'args': ['--no-daemon'],
            'timeout_ms': 30000,
          },
        ),
        (
          'agent.start',
          {
            'pane_id': 'w1:p7',
            'name': 'codex-w1-p7',
            'kind': 'codex',
            'args': ['--no-daemon'],
            'timeout_ms': 30000,
          },
        ),
      ]);
    });

    test('a new agent gets a tab of its own', () async {
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1', AgentKind.claude);
      expectChanges(herdr.changes, [
        ('tab.create', {'workspace_id': 'w1', 'focus': false}),
        (
          'agent.start',
          {
            'pane_id': 'w1:p7',
            'name': 'claude-w1-p7',
            'kind': 'claude',
            'timeout_ms': 30000,
          },
        ),
      ]);
    });

    test('an agent that waits at its start counts as started', () async {
      herdr.errors['agent.start'] = ['agent_not_ready'];
      agentListedIn('w9:p1');
      await control.startAgent('w1', AgentKind.claude);
      expect(herdr.methods, isNot(contains('pane.close')));
    });

    test('not ready with no agent in the pane is a failure', () async {
      herdr.errors['agent.start'] = ['agent_not_ready'];
      agentListedIn('w1:p1');
      await expectLater(
        control.startAgent('w1', AgentKind.claude),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_not_ready'),
        ),
      );
      expectNewPaneClosed();
    });

    test('a start that fails closes the new pane and says why', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      await expectLater(
        control.startAgent('w1', AgentKind.claude),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_name_taken'),
        ),
      );
      expectNewPaneClosed();
    });

    test('the start error wins over one of the cleanup', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      herdr.errors['pane.close'] = ['pane_not_found'];
      await expectLater(
        control.createSpace(name: '', agent: AgentKind.claude),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_name_taken'),
        ),
      );
      expect(herdr.methods.last, 'pane.close');
    });

    test('a start that gets no answer closes the new pane too', () async {
      herdr.broken.add('agent.start');
      await expectLater(
        control.startAgent('w1', AgentKind.claude),
        throwsA(isA<HerdrException>()),
      );
      expectNewPaneClosed();
    });

    // The agent may run even though herdr's answer was lost or unreadable.
    final lostReplies = <String, void Function(FakeHerdr)>{
      'a reply of an unknown type': (h) => h.strangeReplies.add('agent.start'),
      'a reply cut off': (h) => h.torn.add('agent.start'),
      'a failed channel': (h) => h.broken.add('agent.start'),
    };
    for (final MapEntry(key: fault, value: inject) in lostReplies.entries) {
      test('after $fault, an agent that herdr lists is started', () async {
        inject(herdr);
        agentListedIn('w9:p1');
        await control.startAgent('w1', AgentKind.claude);
        expect(herdr.methods, contains('session.snapshot'));
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('after $fault, no agent in the pane closes it', () async {
        inject(herdr);
        agentListedIn('w1:p1');
        await expectLater(
          control.startAgent('w1', AgentKind.claude),
          throwsA(
            isA<HerdrException>().having(
              (e) => '$e',
              'error',
              contains('agent.start'),
            ),
          ),
        );
        expectNewPaneClosed();
      });
    }

    test('an unreadable start and a failed snapshot close the pane', () async {
      herdr.strangeReplies.add('agent.start');
      herdr.broken.add('session.snapshot');
      await expectLater(
        control.startAgent('w1', AgentKind.claude),
        throwsA(
          isA<HerdrProtocolException>().having(
            (e) => e.message,
            'message',
            contains('agent.start'),
          ),
        ),
      );
      expect(herdr.methods, contains('session.snapshot'));
      expectNewPaneClosed();
    });

    test(
      'not ready and a failed snapshot close the pane and say not ready',
      () async {
        herdr.errors['agent.start'] = ['agent_not_ready'];
        herdr.errors['session.snapshot'] = ['server_busy'];
        await expectLater(
          control.startAgent('w1', AgentKind.claude),
          throwsA(
            isA<HerdrApiException>().having(
              (e) => e.code,
              'code',
              'agent_not_ready',
            ),
          ),
        );
        expectNewPaneClosed();
      },
    );

    test('a refusal closes the pane without asking for a snapshot', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      agentListedIn('w9:p1');
      await expectLater(
        control.startAgent('w1', AgentKind.claude),
        throwsA(isA<HerdrApiException>()),
      );
      expect(herdr.methods, isNot(contains('session.snapshot')));
      expectNewPaneClosed();
    });

    test('a failed tab makes no agent', () async {
      herdr.errors['tab.create'] = ['workspace_not_found'];
      await expectLater(control.startAgent('w1', AgentKind.claude), throwsA(isA<HerdrApiException>()));
      expect(herdr.methods, isNot(contains('agent.start')));
    });

    test('closes a space and an agent pane', () async {
      await control.closeSpace('w2');
      await control.closeAgent('w1:p3');
      expectChanges(herdr.changes, [
        ('workspace.close', {'workspace_id': 'w2'}),
        ('pane.close', {'pane_id': 'w1:p3'}),
      ]);
    });
  });

  group('HcSessionControl', () {
    late FakeHc hc;
    late HcClient client;
    late List<(String, Map<String, Object?>)> commands;

    setUp(() async {
      hc = FakeHc();
      client = await hc.connect();
      commands = [];
    });

    tearDown(() => client.close());

    HcSessionControl withApp() => HcSessionControl(
      client,
      herdrApp: (command, args) async {
        commands.add((command, args));
        return const {};
      },
    );

    test('makes a space in the window, without moving the focus', () async {
      await withApp().createSpace(name: 'api', folder: '/srv/api', agent: AgentKind.claude);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'folder': '/srv/api',
            'argv': ['claude'],
            'focus': false,
          },
        ),
      ]);
    });

    test('leaves out what the user left empty', () async {
      await withApp().createSpace(name: '');
      expectChanges(commands, [
        ('space.new', {'focus': false}),
      ]);
    });

    test('closes a space without the window asking', () async {
      await withApp().closeSpace('sp1');
      expectChanges(commands, [
        ('space.close', {'id': 'sp1', 'confirmed': true}),
      ]);
    });

    test('starts Claude Code in a new tab of the space', () async {
      await withApp().startAgent('sp1', AgentKind.claude);
      expectChanges(commands, [
        (
          'tab.new',
          {
            'space': 'sp1',
            'argv': ['claude'],
            'focus': false,
          },
        ),
      ]);
    });

    test('starts Codex without its background server', () async {
      await withApp().createSpace(name: 'api', agent: AgentKind.codex);
      await withApp().startAgent('sp1', AgentKind.codex);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'argv': ['codex', '--no-daemon'],
            'focus': false,
          },
        ),
        (
          'tab.new',
          {
            'space': 'sp1',
            'argv': ['codex', '--no-daemon'],
            'focus': false,
          },
        ),
      ]);
    });

    test("the window's refusal reaches the caller", () async {
      final control = HcSessionControl(
        client,
        herdrApp: (command, args) async =>
            throw const HerdrAppException('no space sp9'),
      );
      await expectLater(
        control.closeSpace('sp9'),
        throwsA(isA<HerdrAppException>().having((e) => e.message, 'message', 'no space sp9')),
      );
    });

    test('ends an agent through herdr-core, with or without the window', () async {
      await HcSessionControl(client).closeAgent('t4');
      await withApp().closeAgent('t5');
      expect(commands, isEmpty);
      expect(
        hc.requests.where((r) => r.$1 == 'terminal.kill').map((r) => r.$2),
        [
          {'terminal': 't4'},
          {'terminal': 't5'},
        ],
      );
    });

    test('a gone terminal is the error of a gone pane', () async {
      hc.errors['terminal.kill'] = ['not_found'];
      await expectLater(
        HcSessionControl(client).closeAgent('t4'),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
      );
    });

    group('after the start', () {
      const bash = '/bin/bash';
      const wrapper = [bash, '-ic', r'"$@"; exec "$0" -i', bash, 'claude'];
      const shellAgain = [bash, '-i'];

      /// A control whose window starts the agent in terminal t9, in tab tb9
      /// of space sp9.
      HcSessionControl started({
        Duration startDeadline = const Duration(seconds: 5),
      }) => HcSessionControl(
        client,
        herdrApp: (command, args) async {
          commands.add((command, args));
          return {'space': 'sp9', 'tab': 'tb9', 'terminal': 't9'};
        },
        startDeadline: startDeadline,
        startPoll: Duration.zero,
      );

      Map<String, Object?> t9({
        List<String>? foreground = wrapper,
        String state = 'live',
        Map<String, Object?>? status,
      }) => hcTerminal(
        't9',
        foreground: foreground,
        state: state,
        status: status,
      );

      Matcher endedAtOnce(Object message) => throwsA(
        isA<HerdrAppException>().having((e) => e.message, 'message', message),
      );

      int gets() => hc.count('terminal.get');

      /// The terminals killed, in order.
      List<Object?> kills() => [
        for (final (method, params) in hc.requests)
          if (method == 'terminal.kill') params['terminal'],
      ];

      test('a program that is not installed fails, with what its terminal '
          'showed, and its shell is killed', () async {
        hc.gets.addAll([t9(), t9(foreground: shellAgain)]);
        hc.text = 'bash: claude: command not found\n\n\$ ';
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce(
            'Claude Code ended at once:\nbash: claude: command not found',
          ),
        );
        expect(gets(), 2);
        expect(kills(), ['t9']);
        // Nothing closes through the window: a pane or tab added meanwhile
        // stays. The app removes the killed terminal's pane itself.
        expect(commands.map((c) => c.$1), ['tab.new']);
      });

      test('in a new space, its shell is killed, not the space', () async {
        hc.gets.add(t9(foreground: [bash, '-li']));
        hc.text = 'codex: not found';
        await expectLater(
          started().createSpace(name: 'api', agent: AgentKind.codex),
          endedAtOnce('Codex ended at once:\ncodex: not found'),
        );
        expect(kills(), ['t9']);
        expect(commands.map((c) => c.$1), ['space.new']);
      });

      test('a space without an agent is not followed', () async {
        await started().createSpace(name: 'api');
        expect(gets(), 0);
      });

      test('the lines that name the program are told, though the shell '
          'printed more after them', () async {
        hc.gets.add(t9(foreground: ['/usr/bin/fish', '-i']));
        hc.text = [
          'claude: command not found',
          'fish:',
          r'command $argv[2..]; exec $argv[1] -i',
          '        ^~~~~~~~~^',
          'Welcome to fish, the friendly interactive shell',
          'Type help for instructions on how to use fish',
          '~>',
        ].join('\n');
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce('Claude Code ended at once:\nclaude: command not found'),
        );
      });

      test('without one, the last five lines with text are told', () async {
        hc.gets.add(t9(foreground: shellAgain));
        hc.text = [for (var i = 1; i <= 8; i++) 'line $i', ''].join('\n');
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce(
            'Claude Code ended at once:\nline 4\nline 5\nline 6\nline 7\nline 8',
          ),
        );
      });

      test(
        'a terminal that cannot be read is told without its lines',
        () async {
          hc.gets.add(t9(foreground: shellAgain));
          hc.errors['terminal.read'] = ['not_found'];
          await expectLater(
            started().startAgent('sp1', AgentKind.claude),
            endedAtOnce('Claude Code ended at once.'),
          );
        },
      );

      test('a finished terminal, or one that is gone, has ended', () async {
        hc.gets.add(t9(state: 'finished', foreground: null));
        hc.text = 'Exit code 1';
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce('Claude Code ended at once:\nExit code 1'),
        );
        // No t9 in the core: terminal.get is not_found.
        hc.errors['terminal.read'] = ['not_found'];
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce('Claude Code ended at once.'),
        );
        expect(commands.map((c) => c.$1), ['tab.new', 'tab.new']);
        expect(kills(), ['t9', 't9']);
      });

      test('the agent in front is a start', () async {
        hc.gets.addAll([
          t9(foreground: null),
          t9(),
          t9(),
          t9(foreground: ['claude']),
          t9(foreground: shellAgain),
        ]);
        await started().startAgent('sp1', AgentKind.claude);
        expect(gets(), 4);
        expect(commands.map((c) => c.$1), ['tab.new']);
      });

      test('a status the agent reported is a start, with the wrapper still '
          'in front, as under fish', () async {
        hc.gets.addAll([
          t9(),
          t9(status: {'state': 'idle', 'app': 'claude-code'}),
        ]);
        await started().startAgent('sp1', AgentKind.claude);
        expect(gets(), 2);
      });

      test('no verdict by the deadline is a start', () async {
        hc.terminals = [...hc.terminals, t9()];
        await started(startDeadline: Duration.zero)
            .startAgent('sp1', AgentKind.claude);
        expect(gets(), 1);
        expect(commands.map((c) => c.$1), ['tab.new']);
      });

      test('reads that fail three times in a row end the wait as a start, '
          'fewer do not', () async {
        hc.errors['terminal.get'] = ['unavailable', 'timeout', 'unavailable'];
        hc.terminals = [...hc.terminals, t9(foreground: shellAgain)];
        await started().startAgent('sp1', AgentKind.claude);
        expect(gets(), HcSessionControl.maxFailures);
        expect(commands.map((c) => c.$1), ['tab.new']);

        hc.errors['terminal.get'] = ['unavailable', 'unavailable'];
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          throwsA(isA<HerdrAppException>()),
        );
      });

      test('the shapes in front of an agent\'s terminal', () {
        AgentLaunch launch(List<String>? argv) =>
            hcAgentLaunch(HcTerminal.fromJson(t9(foreground: argv)));
        const posix = r'"$@"; exec "$0" -i';
        for (final argv in [
          wrapper,
          [
            '/usr/bin/fish',
            '-ic',
            r'command $argv[2..]; exec $argv[1] -i',
            '/usr/bin/fish',
            'claude',
          ],
          [
            '/bin/zsh',
            '-lic',
            r'"$@"; exec "$0" -li',
            '/bin/zsh',
            'codex',
            '--no-daemon',
          ],
          ['/bin/sh', '-c', "PATH='/usr/bin' $posix", '/usr/bin/nu', 'claude'],
          [
            'sh',
            '-c',
            r'shell=${SHELL:-/bin/sh}; exec "$shell" -lic',
            'sh',
            'claude',
          ],
          null,
        ]) {
          expect(launch(argv), AgentLaunch.starting, reason: '$argv');
        }
        for (final argv in [
          shellAgain,
          ['/usr/bin/fish', '-i'],
          ['/bin/zsh', '-li'],
        ]) {
          expect(launch(argv), AgentLaunch.ended, reason: '$argv');
        }
        for (final argv in [
          ['claude'],
          ['node', '/home/u/.local/bin/codex', '--no-daemon'],
          // A shell that runs a script, not the app's wrapper.
          [bash, '-c', 'make'],
          ['pwsh', '-NoExit', '-Command', 'claude'],
          [bash],
        ]) {
          expect(launch(argv), AgentLaunch.running, reason: '$argv');
        }
        expect(
          hcAgentLaunch(
            HcTerminal.fromJson(t9(state: 'finished', foreground: null)),
          ),
          AgentLaunch.ended,
        );
        expect(
          hcAgentLaunch(
            HcTerminal.fromJson(
              t9(foreground: shellAgain, status: {'state': 'done'}),
            ),
          ),
          AgentLaunch.running,
        );
      });

      test('a command line that is not a list of strings is unknown, and '
          'the terminal stays', () {
        for (final argv in <Object?>[
          ['sh', 5, '-i'],
          'sh -i',
          {'0': 'sh'},
        ]) {
          final t = HcTerminal.fromJson({
            ...t9(),
            'foreground': {'pid': 1, 'name': 'sh', 'argv': argv, 'cwd': '/'},
          });
          expect(t.foregroundArgv, isNull, reason: '$argv');
          expect(t.foregroundPid, 1);
          expect(hcAgentLaunch(t), AgentLaunch.starting, reason: '$argv');
        }
      });

      test('a reply that names no terminal is not followed', () async {
        await withApp().startAgent('sp1', AgentKind.claude);
        expect(gets(), 0);
      });

      test('a kill that fails leaves the start\'s error', () async {
        hc.gets.add(t9(foreground: shellAgain));
        hc.text = 'claude: not found';
        hc.errors['terminal.kill'] = ['unavailable'];
        await expectLater(
          started().startAgent('sp1', AgentKind.claude),
          endedAtOnce('Claude Code ended at once:\nclaude: not found'),
        );
        expect(kills(), ['t9']);
      });
    });

    test('without the window, spaces cannot change', () async {
      final control = HcSessionControl(client);
      expect(control.canChangeSpaces, isFalse);
      expect(withApp().canChangeSpaces, isTrue);
      expect(() => control.startAgent('sp1', AgentKind.claude), throwsStateError);
    });
  });
}
