import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/agent_programs.dart';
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
      expect(herdrAgentName('w1:p2', AgentProgram.claude), 'claude-w1-p2');
      expect(herdrAgentName('w1:p2', AgentProgram.codex), 'codex-w1-p2');
      expect(herdrAgentName('w1:p2', AgentProgram.opencode), 'opencode-w1-p2');
      expect(herdrAgentName('W12:P3', AgentProgram.claude), 'claude-w12-p3');
      expect(herdrAgentName('a.b c', AgentProgram.claude), 'claude-a-b-c');
    });

    test('is cut to 32 characters', () {
      final name = herdrAgentName('w1:p${'9' * 40}', AgentProgram.claude);
      expect(name, hasLength(32));
      expect(name, startsWith('claude-w1-p999'));
    });

    test('herdr takes it for any pane id', () {
      final random = Random(7);
      for (var i = 0; i < 500; i++) {
        final id = String.fromCharCodes([
          for (var j = 0; j < random.nextInt(60); j++) random.nextInt(0x250),
        ]);
        for (final kind in herdrAgents) {
          expect(herdrAgentName(id, kind), matches(_herdrName), reason: id);
        }
      }
    });

    test('differs for different panes of a session', () {
      final names = {
        for (var w = 1; w < 20; w++)
          for (var p = 1; p < 50; p++) herdrAgentName('w$w:p$p', AgentProgram.claude),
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

    test('has no pins', () {
      expect(control.canPin, isFalse);
      expect(() => control.pinAgent('w1:p1', pinned: true), throwsUnsupportedError);
      expect(herdr.changes, isEmpty);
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
      await control.createSpace(name: 'api', agent: AgentProgram.claude);
      expect(herdr.changes.map((c) => c.$1), ['workspace.create', 'agent.start']);
      expect(herdr.changes.last.$2, {
        'pane_id': 'w9:p1',
        'name': 'claude-w9-p1',
        'kind': 'claude',
        'timeout_ms': 30000,
      });
    });

    test('starts Codex as herdr kind codex, without its daemon', () async {
      await control.createSpace(name: 'api', agent: AgentProgram.codex);
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1', AgentProgram.codex);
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

    test("starts each of herdr's agents by herdr's kind, with no program of its "
        'own', () async {
      await control.createSpace(
        name: 'api',
        agent: herdrAgents.firstWhere((a) => a.label == 'Antigravity'),
      );
      herdr.newPane = 'w1:p7';
      await control.startAgent(
        'w1',
        herdrAgents.firstWhere((a) => a.label == 'Cursor'),
      );
      expectChanges(herdr.changes.where((c) => c.$1 == 'agent.start').toList(), [
        (
          'agent.start',
          {
            'pane_id': 'w9:p1',
            'name': 'agy-w9-p1',
            'kind': 'agy',
            'timeout_ms': 30000,
          },
        ),
        (
          'agent.start',
          {
            'pane_id': 'w1:p7',
            'name': 'cursor-w1-p7',
            'kind': 'cursor',
            'timeout_ms': 30000,
          },
        ),
      ]);
    });

    test('starts OpenCode as herdr kind opencode, on its background service', () async {
      await control.createSpace(name: 'api', agent: AgentProgram.opencode);
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1', AgentProgram.opencode);
      expectChanges(herdr.changes.where((c) => c.$1 == 'agent.start').toList(), [
        (
          'agent.start',
          {
            'pane_id': 'w9:p1',
            'name': 'opencode-w9-p1',
            'kind': 'opencode',
            'timeout_ms': 30000,
          },
        ),
        (
          'agent.start',
          {
            'pane_id': 'w1:p7',
            'name': 'opencode-w1-p7',
            'kind': 'opencode',
            'timeout_ms': 30000,
          },
        ),
      ]);
    });

    test('a new agent gets a tab of its own', () async {
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1', AgentProgram.claude);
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
      await control.startAgent('w1', AgentProgram.claude);
      expect(herdr.methods, isNot(contains('pane.close')));
    });

    test('not ready with no agent in the pane is a failure', () async {
      herdr.errors['agent.start'] = ['agent_not_ready'];
      agentListedIn('w1:p1');
      await expectLater(
        control.startAgent('w1', AgentProgram.claude),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_not_ready'),
        ),
      );
      expectNewPaneClosed();
    });

    test('a start that fails closes the new pane and says why', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      await expectLater(
        control.startAgent('w1', AgentProgram.claude),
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
        control.createSpace(name: '', agent: AgentProgram.claude),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_name_taken'),
        ),
      );
      expect(herdr.methods.last, 'pane.close');
    });

    test('a start that gets no answer closes the new pane too', () async {
      herdr.broken.add('agent.start');
      await expectLater(
        control.startAgent('w1', AgentProgram.claude),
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
        await control.startAgent('w1', AgentProgram.claude);
        expect(herdr.methods, contains('session.snapshot'));
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('after $fault, no agent in the pane closes it', () async {
        inject(herdr);
        agentListedIn('w1:p1');
        await expectLater(
          control.startAgent('w1', AgentProgram.claude),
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
        control.startAgent('w1', AgentProgram.claude),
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
          control.startAgent('w1', AgentProgram.claude),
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
        control.startAgent('w1', AgentProgram.claude),
        throwsA(isA<HerdrApiException>()),
      );
      expect(herdr.methods, isNot(contains('session.snapshot')));
      expectNewPaneClosed();
    });

    group('after the start', () {
      const pending = {'agent_status': 'unknown', 'launch_pending': true};
      const working = {'agent_status': 'working', 'launch_pending': true};
      late HerdrSessionControl fast;
      setUp(
        () => fast = HerdrSessionControl(
          herdr.client,
          launchPoll: Duration.zero,
          busyPoll: Duration.zero,
        ),
      );

      test('waits until the agent takes input', () async {
        herdr.launches.addAll([pending, working]);
        await fast.startAgent('w1', AgentProgram.claude);
        expect(herdr.count('agent.get'), 3);
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('asks for the agent by its name', () async {
        herdr.launches.add(pending);
        await fast.createSpace(name: '', agent: AgentProgram.codex);
        expect(herdr.agentGets, ['codex-w9-p1', 'codex-w9-p1']);
      });

      test('an agent that waits on a question counts as started', () async {
        herdr.launches.addAll([
          pending,
          // herdr 0.9.5 keeps it pending while it waits.
          {'agent_status': 'blocked', 'launch_pending': true},
        ]);
        await fast.startAgent('w1', AgentProgram.claude);
        expect(herdr.count('agent.get'), 2);
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      Matcher failedStart(String why) => throwsA(
        isA<HerdrApiException>()
            .having((e) => e.code, 'code', 'agent_start_failed')
            .having((e) => e.message, 'message', contains(why)),
      );

      // Not what herdr 0.9.5 reports (it drops the name), but its CLI
      // checks for it.
      test('an agent idle before it takes input closes the pane and says '
          'so', () async {
        herdr.launches.addAll([
          pending,
          {'agent_status': 'idle', 'launch_pending': false},
        ]);
        agentListedIn('w1:p1');
        await expectLater(
          fast.startAgent('w1', AgentProgram.claude),
          failedStart('ended before it took input'),
        );
        expectNewPaneClosed();
      });

      test('a name herdr dropped, as when the agent ended or its program is '
          'not installed, closes the pane and says so', () async {
        herdr.launches.add(pending);
        herdr.launchGone = true;
        agentListedIn('w1:p1');
        await expectLater(
          fast.createSpace(name: '', agent: AgentProgram.claude),
          failedStart('did not take input in time'),
        );
        expectNewPaneClosed();
      });

      test('a dropped name with an agent still in the pane, one that took '
          'input late, keeps it', () async {
        herdr.launchGone = true;
        agentListedIn('w9:p1');
        await fast.startAgent('w1', AgentProgram.claude);
        expect(herdr.methods, contains('session.snapshot'));
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('a dropped name and a snapshot that fails leave the pane: the '
          'agent may have taken input late', () async {
        herdr.launchGone = true;
        herdr.broken.add('session.snapshot');
        await fast.startAgent('w1', AgentProgram.claude);
        expect(herdr.methods, contains('session.snapshot'));
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      final unasked = <String, void Function(FakeHerdr)>{
        'a failed channel': (h) => h.broken.add('agent.get'),
        'a reply cut off': (h) => h.torn.add('agent.get'),
        'another error': (h) => h.errors['agent.get'] = [
          for (var i = 0; i < 10; i++) 'server_busy',
        ],
      };
      for (final MapEntry(key: fault, value: inject) in unasked.entries) {
        test('after $fault on agent.get three times, the agent is left to '
            'run', () async {
          inject(herdr);
          await fast.startAgent('w1', AgentProgram.claude);
          expect(herdr.count('agent.get'), HerdrSessionControl.maxFailures);
          expect(herdr.methods, isNot(contains('pane.close')));
        });
      }

      test('a failed ask between others is asked again, and the outcome '
          'counts', () async {
        herdr.errors['agent.get'] = ['server_busy', 'server_busy'];
        herdr.launchGone = true;
        await expectLater(
          fast.startAgent('w1', AgentProgram.claude),
          failedStart('did not take input in time'),
        );
        expect(herdr.count('agent.get'), 3);
        expectNewPaneClosed();
      });

      test('stops asking once past the deadline, and leaves the agent to '
          'run', () async {
        herdr.launch = pending;
        final control = HerdrSessionControl(
          herdr.client,
          startDeadline: Duration.zero,
          launchGrace: Duration.zero,
        );
        await control.startAgent('w1', AgentProgram.claude);
        expect(herdr.count('agent.get'), 1);
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('passes its deadline to herdr', () async {
        await HerdrSessionControl(
          herdr.client,
          startDeadline: const Duration(seconds: 7),
        ).startAgent('w1', AgentProgram.claude);
        expect(herdr.changes.last.$2['timeout_ms'], 7000);
      });

      test('a shell not at its prompt yet is tried again', () async {
        herdr.errors['agent.start'] = ['agent_pane_busy', 'agent_pane_busy'];
        await fast.startAgent('w1', AgentProgram.claude);
        expect(herdr.count('agent.start'), 3);
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('a pane busy past its time closes and says busy', () async {
        herdr.errors['agent.start'] = [
          for (var i = 0; i < 1000; i++) 'agent_pane_busy',
        ];
        final control = HerdrSessionControl(
          herdr.client,
          busyFor: const Duration(milliseconds: 100),
          busyPoll: const Duration(milliseconds: 10),
        );
        await expectLater(
          control.startAgent('w1', AgentProgram.claude),
          throwsA(
            isA<HerdrApiException>().having(
              (e) => e.code,
              'code',
              'agent_pane_busy',
            ),
          ),
        );
        expect(herdr.count('agent.start'), inInclusiveRange(2, 20));
        expectNewPaneClosed();
      });

      test('another refusal is not tried again', () async {
        herdr.errors['agent.start'] = ['agent_name_taken'];
        await expectLater(
          fast.startAgent('w1', AgentProgram.claude),
          throwsA(isA<HerdrApiException>()),
        );
        expect(herdr.count('agent.start'), 1);
      });
    });

    test('a failed tab makes no agent', () async {
      herdr.errors['tab.create'] = ['workspace_not_found'];
      await expectLater(control.startAgent('w1', AgentProgram.claude), throwsA(isA<HerdrApiException>()));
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
      await withApp().createSpace(name: 'api', folder: '/srv/api', agent: AgentProgram.claude);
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

    /// The params of each `terminal.run`.
    List<Map<String, Object?>> runs() => [
      for (final (method, params) in hc.requests)
        if (method == 'terminal.run') params,
    ];

    /// Starts run [argv] in front, as an agent that started.
    void agentRuns(List<String> argv) => hc.runForeground = argv;

    test('starts Claude Code through herdr-core, in a terminal of the space '
        'that the window adopts, in its folder', () async {
      agentRuns(['claude']);
      await withApp().startAgent('s1', AgentProgram.claude);
      expect(runs(), [
        {
          'argv': hcAgentArgv(AgentProgram.claude),
          'cwd': '/home/u/work',
          'labels': {'herdr.space': 's1', 'herdr.seen': '0'},
          'wait': false,
        },
      ]);
      expect(commands, isEmpty);
    });

    test('starts an agent without the window', () async {
      agentRuns(['claude']);
      final control = HcSessionControl(client);
      await control.startAgent('s1', AgentProgram.claude);
      expect(runs(), hasLength(1));
    });

    test('starts where the space\'s first live terminal is now, not in the '
        'folder the space was made in', () async {
      agentRuns(['claude']);
      hc.layout = {
        'spaces': [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2']),
            hcTab('b2', ['t3']),
          ], folder: '/home/u/other-space'),
          hcSpace('s2', [hcTab('b4', ['t4'])], folder: '/srv/made-in'),
        ],
      };
      // Listed in another order than the layout's, and t1's shell has left
      // the folder it was started in.
      hc.terminals = [
        hcTerminal('t4', labels: {'herdr.space': 's2'}, cwd: '/srv/s2-now'),
        hcTerminal('t3', labels: {'herdr.space': 's1'}, cwd: '/tmp'),
        hcTerminal('t2', labels: {'herdr.space': 's1'}, cwd: '/srv/proj/sub'),
        {
          ...hcTerminal('t1', labels: {'herdr.space': 's1'}, cwd: '/srv/proj'),
          'cwd': '/srv/started-in',
        },
      ];
      await withApp().startAgent('s1', AgentProgram.claude);
      expect(runs().single['cwd'], '/srv/proj');
    });

    test('skips terminals that ended, have no folder or whose folder was '
        'deleted, and falls back to the folder the space was made in '
        'without a live one', () async {
      agentRuns(['claude']);
      hc.layout = {
        'spaces': [
          hcSpace('s1', [
            hcTab('b1', ['t1']),
            hcTab('b2', ['t2', 't5', 't3']),
          ], folder: '/srv/made-in'),
          hcSpace('s2', [hcTab('b4', ['t4'])], folder: '/srv/s2-made-in'),
        ],
      };
      hc.terminals = [
        hcTerminal('t1', labels: {'herdr.space': 's1'}, cwd: '/old', state: 'finished'),
        hcTerminal('t2', labels: {'herdr.space': 's1'}, cwd: ''),
        hcTerminal('t5', labels: {'herdr.space': 's1'}, cwd: '/srv/gone (deleted)'),
        hcTerminal('t3', labels: {'herdr.space': 's1'}, cwd: '/srv/b2'),
        hcTerminal('t4', labels: {'herdr.space': 's2'}, cwd: '/old', state: 'finished'),
      ];
      await withApp().startAgent('s1', AgentProgram.claude);
      await withApp().startAgent('s2', AgentProgram.claude);
      expect([for (final r in runs()) r['cwd']], ['/srv/b2', '/srv/s2-made-in']);
    });

    test("a space without a folder starts in the core's folder; one that "
        'only a live terminal brings yet, in that terminal\'s', () async {
      agentRuns(['claude']);
      hc.layout = {
        'spaces': [
          hcSpace('s2', [hcTab('b2', [])], folder: ''),
        ],
      };
      hc.terminals = [
        hcTerminal('t3', labels: {'herdr.space': 'new'}, cwd: '/srv/new'),
      ];
      await withApp().startAgent('s2', AgentProgram.claude);
      await withApp().startAgent('new', AgentProgram.claude);
      expect([for (final r in runs()) [r['labels'], r['cwd']]], [
        [{'herdr.space': 's2', 'herdr.seen': '0'}, null],
        [{'herdr.space': 'new', 'herdr.seen': '0'}, '/srv/new'],
      ]);
    });

    test('a space that is gone, or whose only terminal ended, starts '
        'nothing: its label would bring it back', () async {
      hc.terminals = [
        hcTerminal('t3', labels: {'herdr.space': 'old'}, state: 'finished'),
      ];
      for (final space in ['gone', 'old']) {
        await expectLater(
          withApp().startAgent(space, AgentProgram.claude),
          throwsA(
            isA<HerdrAppException>()
                .having((e) => e.nothingRan, 'nothingRan', isTrue)
                .having((e) => e.message, 'message', 'The space is no longer there.'),
          ),
          reason: space,
        );
      }
      expect(runs(), isEmpty);
    });

    test('each start follows its own new terminal', () async {
      agentRuns(['claude']);
      await withApp().startAgent('s1', AgentProgram.claude);
      await withApp().startAgent('s1', AgentProgram.claude);
      final started = [
        for (final t in hc.terminals)
          if (t['address'] != 't1') t['address'],
      ];
      expect(started, ['t9', 't10']);
      final followed = [
        for (final (method, params) in hc.requests)
          if (method == 'terminal.get') params['terminal'],
      ];
      expect(followed, ['t9', 't10']);
    });

    test('a layout that cannot be read starts nothing', () async {
      hc.errors['doc.get'] = ['unavailable'];
      await expectLater(
        withApp().startAgent('s1', AgentProgram.claude),
        throwsA(isA<HerdrException>()),
      );
      expect(runs(), isEmpty);
    });

    test("herdr-core's refusal of the start reaches the caller", () async {
      hc.errors['terminal.run'] = ['spawn_failed'];
      await expectLater(
        withApp().startAgent('s1', AgentProgram.claude),
        throwsA(isA<HerdrException>()),
      );
      expect(hc.count('terminal.get'), 0);
    });

    test('the agent runs in the login shell, as the Herdr app starts one on '
        'another machine', () {
      for (final kind in builtInAgents) {
        final argv = hcAgentArgv(kind);
        expect(argv.take(2), ['sh', '-c']);
        expect(argv[3], 'sh');
        expect(argv.skip(4), kind.run);
        // Its own wrapper is no agent yet.
        expect(
          hcAgentLaunch(
            HcTerminal.fromJson(hcTerminal('t9', foreground: argv)),
            run: kind.run,
          ),
          HcLaunch.starting,
        );
      }
    });

    test('starts Codex without its background server', () async {
      agentRuns(['codex', '--no-daemon']);
      await withApp().createSpace(name: 'api', agent: AgentProgram.codex);
      await withApp().startAgent('s1', AgentProgram.codex);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'argv': ['codex', '--no-daemon'],
            'focus': false,
          },
        ),
      ]);
      expect((runs().single['argv']! as List).skip(4), ['codex', '--no-daemon']);
    });

    test('starts OpenCode on its background service', () async {
      agentRuns(['opencode']);
      await withApp().createSpace(name: 'api', agent: AgentProgram.opencode);
      await withApp().startAgent('s1', AgentProgram.opencode);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'argv': ['opencode'],
            'focus': false,
          },
        ),
      ]);
      expect((runs().single['argv']! as List).skip(4), ['opencode']);
    });

    test("starts an agent of the user's programs.json by its run", () async {
      final mine = herdrAppAgents(
        '{"programs": {"mine": {"name": "Mine", "run": ["my-agent", "--x y"]}}}',
      ).firstWhere((a) => a.key == 'mine');
      agentRuns(['my-agent', '--x y']);
      await withApp().createSpace(name: 'api', agent: mine);
      await withApp().startAgent('s1', mine);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'argv': ['my-agent', '--x y'],
            'focus': false,
          },
        ),
      ]);
      expect((runs().single['argv']! as List).skip(4), ['my-agent', '--x y']);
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

    Iterable<Map<String, Object?>> coreKills() =>
        hc.requests.where((r) => r.$1 == 'terminal.kill').map((r) => r.$2);

    test('ends an agent in the window, which ends its hidden sub-agents too', () async {
      await withApp().closeAgent('t5');
      expectChanges(commands, [
        ('terminal.kill', {'terminal': 't5'}),
      ]);
      expect(coreKills(), isEmpty);
    });

    test('ends an agent through herdr-core without the window', () async {
      await HcSessionControl(client).closeAgent('t4');
      expect(coreKills(), [
        {'terminal': 't4'},
      ]);
    });

    for (final nothing in [
      const HerdrAppException('The Herdr app is not open on the PC.', nothingRan: true),
      const HerdrAppException('herdr-app is not on the PATH', nothingRan: true),
      const HerdrAppException('no running terminal "t5"', nothingRan: true),
    ]) {
      test('herdr-core ends the agent when the window did nothing: $nothing', () async {
        await HcSessionControl(client, herdrApp: (command, args) async {
          commands.add((command, args));
          throw nothing;
        }).closeAgent('t5');
        expect(commands, hasLength(1));
        expect(coreKills(), [
          {'terminal': 't5'},
        ]);
      });
    }

    test('a window that may have ended the agent is not followed by a kill', () async {
      const maybe = HerdrAppException('The link to the PC failed. It may have happened anyway.');
      await expectLater(
        HcSessionControl(client, herdrApp: (command, args) async => throw maybe).closeAgent('t5'),
        throwsA(same(maybe)),
      );
      expect(coreKills(), isEmpty);
    });

    test('a gone terminal is the error of a gone pane, also after the window refused', () async {
      hc.errors['terminal.kill'] = ['not_found'];
      await expectLater(
        HcSessionControl(
          client,
          herdrApp: (command, args) async => throw const HerdrAppException('no running terminal "t4"', nothingRan: true),
        ).closeAgent('t4'),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
      );
    });

    test('a gone terminal is the error of a gone pane', () async {
      hc.errors['terminal.kill'] = ['not_found'];
      await expectLater(
        HcSessionControl(client).closeAgent('t4'),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
      );
    });

    test('an empty label is removed, as herdr-core removes it', () async {
      final control = HcSessionControl(client);
      await control.pinAgent('t1', pinned: true);
      expect((await client.terminal('t1')).pinned, isTrue);
      await control.pinAgent('t1', pinned: false);
      expect((await client.terminal('t1')).labels, isNot(contains('herdr.pinned')));
    });

    test('pins and unpins with the herdr.pinned label, without the window', () async {
      final control = HcSessionControl(client);
      expect(control.canPin, isTrue);
      await control.pinAgent('t1', pinned: true);
      await withApp().pinAgent('t1', pinned: false);
      expect(commands, isEmpty);
      expect(
        hc.requests.where((r) => r.$1 == 'terminal.label').map((r) => r.$2),
        [
          {'terminal': 't1', 'labels': {'herdr.pinned': '1'}},
          {'terminal': 't1', 'labels': {'herdr.pinned': ''}},
        ],
      );
    });

    test('pinning a gone terminal is the error of a gone pane', () async {
      hc.errors['terminal.label'] = ['not_found'];
      await expectLater(
        HcSessionControl(client).pinAgent('t4', pinned: true),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
      );
    });

    group('after the start', () {
      const bash = '/bin/bash';
      const wrapper = [bash, '-ic', r'"$@"; exec "$0" -i', bash, 'claude'];
      const shellAgain = [bash, '-i'];

      /// A control whose window starts an agent of a new space in terminal
      /// t9, in tab tb9 of space sp9; herdr-core starts one in a space in
      /// t9 too.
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
          started().startAgent('s1', AgentProgram.claude),
          endedAtOnce(
            'Claude Code ended at once:\nbash: claude: command not found',
          ),
        );
        expect(gets(), 2);
        expect(kills(), ['t9']);
        // Nothing goes through the window: a pane or tab added meanwhile
        // stays. The app removes the killed terminal's pane itself.
        expect(commands, isEmpty);
      });

      test("an agent of the user's whose argv looks like a shell's runs, and "
          'is not killed', () async {
        const python = AgentProgram('py', 'Python', ['python3', '-i']);
        hc.gets.addAll([
          t9(foreground: [bash, '-ic', r'"$@"; exec "$0" -i', bash, 'python3', '-i']),
          t9(foreground: ['/usr/bin/python3', '-i']),
        ]);
        await started().startAgent('s1', python);
        expect(kills(), isEmpty);
      });

      test('an agent of the user\'s that a launcher starts runs once the '
          'launcher replaced itself, and is not killed', () async {
        const python = AgentProgram('py', 'Python', ['env', 'python3', '-i']);
        hc.gets.add(t9(foreground: ['python3', '-i']));
        await started().startAgent('s1', python);
        expect(kills(), isEmpty);
      });

      test("the shell back in front of such an agent still ends it", () async {
        const python = AgentProgram('py', 'Python', ['python3', '-i']);
        hc.gets.add(t9(foreground: shellAgain));
        hc.text = 'python3: not found';
        await expectLater(
          started().startAgent('s1', python),
          endedAtOnce('Python ended at once:\npython3: not found'),
        );
        expect(kills(), ['t9']);
      });

      test('in a new space, its shell is killed, not the space', () async {
        hc.gets.add(t9(foreground: [bash, '-li']));
        hc.text = 'codex: not found';
        await expectLater(
          started().createSpace(name: 'api', agent: AgentProgram.codex),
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
          started().startAgent('s1', AgentProgram.claude),
          endedAtOnce('Claude Code ended at once:\nclaude: command not found'),
        );
      });

      test('without one, the last five lines with text are told', () async {
        hc.gets.add(t9(foreground: shellAgain));
        hc.text = [for (var i = 1; i <= 8; i++) 'line $i', ''].join('\n');
        await expectLater(
          started().startAgent('s1', AgentProgram.claude),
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
            started().startAgent('s1', AgentProgram.claude),
            endedAtOnce('Claude Code ended at once.'),
          );
        },
      );

      test('a finished terminal, or one that is gone, has ended', () async {
        hc.gets.add(t9(state: 'finished', foreground: null));
        hc.text = 'Exit code 1';
        await expectLater(
          started().startAgent('s1', AgentProgram.claude),
          endedAtOnce('Claude Code ended at once:\nExit code 1'),
        );
        // t10 gone at once: terminal.get is not_found.
        hc.errors['terminal.get'] = ['not_found'];
        hc.errors['terminal.read'] = ['not_found'];
        await expectLater(
          started().startAgent('s1', AgentProgram.claude),
          endedAtOnce('Claude Code ended at once.'),
        );
        expect(commands, isEmpty);
        expect(kills(), ['t9', 't10']);
      });

      test('the agent in front is a start', () async {
        hc.gets.addAll([
          t9(foreground: null),
          t9(),
          t9(),
          t9(foreground: ['claude']),
          t9(foreground: shellAgain),
        ]);
        await started().startAgent('s1', AgentProgram.claude);
        expect(gets(), 4);
        expect(commands, isEmpty);
      });

      test('a status the agent reported is a start, with the wrapper still '
          'in front, as under fish', () async {
        hc.gets.addAll([
          t9(),
          t9(status: {'state': 'idle', 'app': 'claude-code'}),
        ]);
        await started().startAgent('s1', AgentProgram.claude);
        expect(gets(), 2);
      });

      test('no verdict by the deadline is a start', () async {
        await started(startDeadline: Duration.zero)
            .startAgent('s1', AgentProgram.claude);
        expect(gets(), 1);
        expect(commands, isEmpty);
      });

      test('reads that fail three times in a row end the wait as a start, '
          'fewer do not', () async {
        hc.errors['terminal.get'] = ['unavailable', 'timeout', 'unavailable'];
        hc.runForeground = shellAgain;
        await started().startAgent('s1', AgentProgram.claude);
        expect(gets(), HcSessionControl.maxFailures);
        expect(commands, isEmpty);

        hc.errors['terminal.get'] = ['unavailable', 'unavailable'];
        await expectLater(
          started().startAgent('s1', AgentProgram.claude),
          throwsA(isA<HerdrAppException>()),
        );
      });

      test('the shapes in front of an agent\'s terminal', () {
        HcLaunch launch(List<String>? argv) =>
            hcAgentLaunch(
              HcTerminal.fromJson(t9(foreground: argv)),
              run: AgentProgram.claude.run,
            );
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
          expect(launch(argv), HcLaunch.starting, reason: '$argv');
        }
        for (final argv in [
          shellAgain,
          ['/usr/bin/fish', '-i'],
          ['/bin/zsh', '-li'],
        ]) {
          expect(launch(argv), HcLaunch.ended, reason: '$argv');
        }
        for (final argv in [
          ['claude'],
          ['node', '/home/u/.local/bin/codex', '--no-daemon'],
          // A shell that runs a script, not the app's wrapper.
          [bash, '-c', 'make'],
          ['pwsh', '-NoExit', '-Command', 'claude'],
          [bash],
        ]) {
          expect(launch(argv), HcLaunch.running, reason: '$argv');
        }
        expect(
          hcAgentLaunch(
            HcTerminal.fromJson(t9(state: 'finished', foreground: null)),
            run: AgentProgram.claude.run,
          ),
          HcLaunch.ended,
        );
        expect(
          hcAgentLaunch(
            HcTerminal.fromJson(
              t9(foreground: shellAgain, status: {'state': 'done'}),
            ),
            run: AgentProgram.claude.run,
          ),
          HcLaunch.running,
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
          expect(
            hcAgentLaunch(t, run: AgentProgram.claude.run),
            HcLaunch.starting,
            reason: '$argv',
          );
        }
      });

      test('a reply that names no terminal is not followed', () async {
        await withApp().createSpace(name: 'api', agent: AgentProgram.claude);
        expect(gets(), 0);
      });

      test('a kill that fails leaves the start\'s error', () async {
        hc.gets.add(t9(foreground: shellAgain));
        hc.text = 'claude: not found';
        hc.errors['terminal.kill'] = ['unavailable'];
        await expectLater(
          started().startAgent('s1', AgentProgram.claude),
          endedAtOnce('Claude Code ended at once:\nclaude: not found'),
        );
        expect(kills(), ['t9']);
      });
    });

    test('without the window, spaces cannot change', () async {
      final control = HcSessionControl(client);
      expect(control.canChangeSpaces, isFalse);
      expect(withApp().canChangeSpaces, isTrue);
      expect(() => control.createSpace(name: 'api'), throwsStateError);
      expect(() => control.closeSpace('s1'), throwsStateError);
    });
  });
}
