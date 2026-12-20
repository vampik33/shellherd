import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_snapshot.dart';

import '../support/fake_hc.dart';

const _hello = HcHello(version: '0.1.20', generation: 1);

HerdrSnapshot _snapshot(
  List<Map<String, Object?>> terminals,
  List<Map<String, Object?>> spaces,
) => hcSnapshot(_hello, [
  for (final t in terminals) HcTerminal.fromJson(t),
], HcLayout.fromJson({'spaces': spaces}));

Map<String, Object?> _status(String state, {String? msg}) => {
  'state': state,
  'app': 'claude-code',
  'msg': ?msg,
};

AgentStatus _of(Map<String, Object?> terminal) =>
    hcAgentStatus(HcTerminal.fromJson(terminal));

void main() {
  group('hcSnapshot', () {
    test('each pane has the grid of its terminal; a bad one leaves the pane '
        'without, and the rest as they are', () {
      final s = _snapshot(
        [
          hcTerminal('t1'),
          {...hcTerminal('t2'), 'cols': 80.5},
          {...hcTerminal('t3'), 'rows': 'many'},
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2', 't3']),
          ]),
        ],
      );
      expect(s.panes, hasLength(3));
      expect(s.paneSizes, {'t1': const PaneSize(80, 24)});
    });

    test('an agent has what it waits for while blocked, and when its status '
        'changed; a bad or unknown value leaves it without', () {
      Map<String, Object?> blocked(Object? kind, {String state = 'blocked'}) =>
          {..._status(state), 'kind': kind};
      final s = _snapshot(
        [
          {...hcTerminal('t1', status: blocked('permission')), 'status_ms': 5000},
          hcTerminal('t2', status: blocked('question')),
          hcTerminal('t3', status: blocked('auth')),
          hcTerminal('t4', status: blocked('captcha')),
          {...hcTerminal('t5', status: blocked(7)), 'status_ms': 'soon'},
          // Only a blocked agent waits for something.
          {...hcTerminal('t6', status: blocked('permission', state: 'error')), 'status_ms': -1},
          hcTerminal('t7', status: blocked('question', state: 'working')),
          // Past what a DateTime holds.
          {...hcTerminal('t8', status: blocked('auth')), 'status_ms': 1 << 62},
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2', 't3', 't4', 't5', 't6', 't7', 't8']),
          ]),
        ],
      );
      expect(s.agents.map((a) => (a.paneId, a.blockedKind)), [
        ('t1', BlockedKind.permission),
        ('t2', BlockedKind.question),
        ('t3', BlockedKind.auth),
        ('t4', null),
        ('t5', null),
        ('t6', null),
        ('t7', null),
        ('t8', BlockedKind.auth),
      ]);
      expect(s.agents.first.since, DateTime.fromMillisecondsSinceEpoch(5000));
      expect(s.agents.skip(1).map((a) => a.since), everyElement(isNull));
      expect(s.agents[5].status, AgentStatus.blocked, reason: 'an error');
    });

    test('a saved agent whose time is past what a DateTime holds has none', () {
      final a = Agent.fromJson({
        'pane_id': 'w1:p1',
        'workspace_id': 'w1',
        'tab_id': 't1',
        'agent_status': 'blocked',
        Agent.statusMsField: 1 << 62,
        Agent.blockedKindField: 'auth',
      });
      expect((a.since, a.blockedKind), (null, BlockedKind.auth));
    });

    test('spaces, tabs and panes follow the layout', () {
      final s = _snapshot(
        [
          hcTerminal('t1', name: 'build'),
          hcTerminal('t2', title: 'vim notes'),
          hcTerminal('t3'),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t2', 't1'], name: 'fix login'),
            hcTab('b2', ['t3']),
          ], name: 'web'),
        ],
      );
      expect(s.version, '0.1.20');
      expect(s.protocol, 1);
      final w = s.workspaces.single;
      expect((w.id, w.label, w.paneCount), ('s1', 'web', 3));
      expect(s.tabs.map((t) => (t.id, t.label, t.paneCount)), [
        ('b1', 'fix login', 2),
        // An unnamed tab is called by its place.
        ('b2', '2', 1),
      ]);
      expect(s.panes.map((p) => (p.id, p.tabId, p.displayName)), [
        ('t2', 'b1', 'vim notes'),
        ('t1', 'b1', 'build'),
        ('t3', 'b2', 't3'),
      ]);
      expect(s.panes.first.cwd, '/home/u/work');
      expect(s.agents, isEmpty);
    });

    test('a terminal that is gone or finished has no pane', () {
      final s = _snapshot(
        [hcTerminal('t1'), hcTerminal('t2', state: 'finished')],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2', 't9']),
          ]),
        ],
      );
      expect(s.panes.map((p) => p.id), ['t1']);
      expect(s.tabs.single.paneCount, 1);
    });

    test('an unnamed space takes the app name of its place', () {
      final s = _snapshot(
        [
          hcTerminal('t1', labels: {'where': 'shop / Fix checkout'}),
          hcTerminal('t2', cwd: '/home/u/notes'),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1']),
          ]),
          hcSpace('s2', [
            hcTab('b2', ['t2']),
          ]),
          hcSpace('s3', [hcTab('b3', [])], folder: '/home/u/empty'),
        ],
      );
      expect(s.workspaces.map((w) => w.label), ['shop', 'notes', 'empty']);
    });

    test('an agent is a terminal that reports a status', () {
      final s = _snapshot(
        [
          hcTerminal(
            't1',
            name: 'review',
            status: _status('working', msg: 'reading x.rs'),
          ),
          hcTerminal('t2'),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2']),
          ]),
        ],
      );
      final a = s.agents.single;
      expect((a.paneId, a.workspaceId, a.tabId), ('t1', 's1', 'b1'));
      expect(a.status, AgentStatus.working);
      expect(a.displayName, 'review');
      expect(a.title, 'reading x.rs');
      expect(s.pane('t1')!.agent, 'claude-code');
      expect(s.pane('t2')!.agent, isNull);
      expect(s.pane('t2')!.status, AgentStatus.unknown);
    });

    test('an agent is pinned while its herdr.pinned label is not empty', () {
      final working = _status('working');
      final s = _snapshot(
        [
          hcTerminal('t1', status: working, labels: {'herdr.pinned': '1'}),
          hcTerminal('t2', status: working, labels: {'herdr.pinned': 'yes'}),
          hcTerminal('t3', status: working, labels: {'herdr.pinned': ''}),
          hcTerminal('t4', status: working),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2', 't3', 't4']),
          ]),
        ],
      );
      expect(s.agents.map((a) => (a.paneId, a.pinned)), [
        ('t1', true),
        ('t2', true),
        ('t3', false),
        ('t4', false),
      ]);
    });

    test('a terminal outside the layout stands where the app adopts it', () {
      final s = _snapshot(
        [
          hcTerminal('t1', status: _status('idle')),
          // In the tab of its label, after that tab's panes.
          hcTerminal(
            't2',
            status: _status('working'),
            labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
          ),
          // In a tab of its own, at the end of its space.
          hcTerminal('t3', labels: {'herdr.space': 's1'}),
          // In the new tab its label names, both of them.
          hcTerminal(
            't4',
            status: _status('working'),
            labels: {'herdr.space': 's1', 'herdr.tab': 'b9'},
          ),
          hcTerminal('t5', labels: {'herdr.space': 's1', 'herdr.tab': 'b9'}),
          // In a new space, called after its folder.
          hcTerminal('t6', cwd: '/home/u/side', labels: {'herdr.space': 's2'}),
          // Left out: a worker an agent started, another app's agent, a
          // tab label alone, an empty space label, a finished terminal, and
          // one of another machine.
          hcTerminal('t7', status: _status('working'), parent: 't1'),
          hcTerminal('t8', status: _status('working')),
          hcTerminal('t9', labels: {'herdr.tab': 'b1'}),
          hcTerminal('u1', labels: {'herdr.space': ''}),
          hcTerminal('u2', state: 'finished', labels: {'herdr.space': 's1'}),
          hcTerminal('m/t2', labels: {'herdr.space': 's1'}),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1']),
          ], name: 'web'),
        ],
      );
      expect(s.panes.map((p) => (p.id, p.workspaceId, p.tabId)), [
        ('t1', 's1', 'b1'),
        ('t2', 's1', 'b1'),
        ('t3', 's1', 'adopt:tb:t3'),
        ('t4', 's1', 'b9'),
        ('t5', 's1', 'b9'),
        ('t6', 's2', 'adopt:tb:t6'),
      ]);
      expect(s.tabs.map((t) => (t.id, t.label)), [
        ('b1', '1'),
        ('adopt:tb:t3', '2'),
        ('b9', '3'),
        ('adopt:tb:t6', '1'),
      ]);
      expect(s.workspaces.map((w) => (w.id, w.label)), [
        ('s1', 'web'),
        ('s2', 'side'),
      ]);
      expect(s.agents.map((a) => a.paneId), ['t1', 't2', 't4']);
    });

    test('terminals are adopted in the order of their addresses, as text', () {
      final s = _snapshot(
        [
          hcTerminal('t9', labels: {'herdr.space': 's1', 'herdr.tab': 'b1'}),
          hcTerminal('t10', labels: {'herdr.space': 's1', 'herdr.tab': 'b1'}),
        ],
        [
          hcSpace('s1', [hcTab('b1', [])]),
        ],
      );
      expect(s.panes.map((p) => p.id), ['t10', 't9']);
    });

    test('a space that does not exist is made first, even where its tab '
        'label names a tab of another space', () {
      final s = _snapshot(
        [
          hcTerminal('t1'),
          hcTerminal('t2', labels: {'herdr.space': 's2', 'herdr.tab': 'b1'}),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1']),
          ]),
        ],
      );
      expect(s.panes.map((p) => (p.id, p.workspaceId, p.tabId)), [
        ('t1', 's1', 'b1'),
        ('t2', 's2', 'adopt:tb:t2'),
      ]);
    });

    test('two tabs with one id keep their own panes when a terminal is '
        'adopted, and a label finds the first, as the app does', () {
      final s = _snapshot(
        [
          hcTerminal('t1'),
          hcTerminal('t2'),
          hcTerminal('t3', labels: {'herdr.space': 's2', 'herdr.tab': 'b1'}),
          hcTerminal('t4', labels: {'herdr.space': 's2'}),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1'], name: 'one'),
          ]),
          hcSpace('s2', [
            hcTab('b1', ['t2'], name: 'two'),
          ]),
        ],
      );
      expect(s.panes.map((p) => (p.id, p.workspaceId, p.tabId)), [
        ('t1', 's1', 'b1'),
        ('t3', 's1', 'b1'),
        ('t2', 's2', 'b1'),
        ('t4', 's2', 'adopt:tb:t4'),
      ]);
      expect(s.tabs.map((t) => (t.workspaceId, t.id, t.label, t.paneCount)), [
        ('s1', 'b1', 'one', 2),
        ('s2', 'b1', 'two', 1),
        ('s2', 'adopt:tb:t4', '2', 1),
      ]);
    });

    test("a new tab's id does not take one the layout has", () {
      final s = _snapshot(
        [
          hcTerminal('t3', labels: {'herdr.space': 's1'}),
        ],
        [
          hcSpace('s1', [hcTab('adopt:tb:t3', [])]),
        ],
      );
      expect(s.pane('t3')!.tabId, 'adopt:tb:t3:1');
    });

    test('an agent another terminal started is a sub-agent', () {
      final s = _snapshot(
        [
          hcTerminal('t1', status: _status('working')),
          hcTerminal('t2', status: _status('blocked'), parent: 't1'),
          hcTerminal('t3', status: _status('idle'), parent: ''),
          hcTerminal(
            't4',
            status: _status('blocked'),
            parent: 't1',
            labels: {'herdr.space': 's1'},
          ),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2', 't3']),
          ]),
        ],
      );
      expect(s.agents.map((a) => (a.paneId, a.subAgent)), [
        ('t1', false),
        ('t2', true),
        ('t3', false),
        ('t4', true),
      ]);
    });

    test('property: adoption keeps the layout, adds each labelled terminal '
        'once, keeps ids unique, and adopts nothing more a second time', () {
      for (var seed = 0; seed < 300; seed++) {
        final random = Random(seed);
        T pick<T>(List<T> from) => from[random.nextInt(from.length)];
        final addresses = [
          for (var i = 1; i <= 10; i++) 't$i',
          'm/t1',
          'm/t5',
        ];
        final spaces = [
          for (final space in ['s1', 's2', 's3'].take(random.nextInt(4)))
            space,
        ];
        final tabIds = ['b1', 'b2', 'b3', 'b4', 'adopt:tb:t1', 'adopt:tb:t2']
          ..shuffle(random);
        final placed = <String, List<String>>{};
        final layout = HcLayout([
          for (final space in spaces)
            HcSpace(
              id: space,
              name: '',
              folder: '/w',
              tabs: [
                for (var i = random.nextInt(3); i > 0 && tabIds.isNotEmpty; i--)
                  HcTab(
                    id: tabIds.removeLast(),
                    name: '',
                    terminals: [],
                  ),
              ],
            ),
        ]);
        // Each terminal in at most one tab.
        final allTabs = [
          for (final s in layout.spaces) ...s.tabs,
        ];
        final tabsWith = <String, List<String>>{
          for (final tab in allTabs) tab.id: [],
        };
        for (final address in addresses) {
          if (allTabs.isNotEmpty && random.nextBool()) {
            tabsWith[pick(allTabs).id]!.add(address);
          }
        }
        final withTerminals = HcLayout([
          for (final s in layout.spaces)
            HcSpace(
              id: s.id,
              name: s.name,
              folder: s.folder,
              tabs: [
                for (final t in s.tabs)
                  HcTab(id: t.id, name: t.name, terminals: tabsWith[t.id]!),
              ],
            ),
        ]);
        for (final tab in tabsWith.entries) {
          for (final a in tab.value) {
            (placed[a] ??= []).add(tab.key);
          }
        }
        final live = [
          for (final address in addresses)
            if (random.nextInt(4) > 0)
              HcTerminal.fromJson(
                hcTerminal(
                  address,
                  labels: {
                    if (random.nextInt(3) > 0)
                      'herdr.space': pick(['', 's1', 's2', 's3', 's4']),
                    if (random.nextBool())
                      'herdr.tab': pick(['', 'b1', 'b2', 'b5', 'adopt:tb:t1']),
                  },
                ),
              ),
        ];

        final adopted = withAdopted(withTerminals, live);
        final reason = 'seed $seed';
        List<(String, String, List<String>)> tabsOf(HcLayout l) => [
          for (final s in l.spaces)
            for (final t in s.tabs) (s.id, t.id, t.terminals),
        ];
        // The layout keeps its spaces and tabs in their order, and each
        // tab its terminals first.
        final before = tabsOf(withTerminals);
        final after = tabsOf(adopted);
        for (final (space, tab, terminals) in before) {
          final now = after.firstWhere((t) => t.$2 == tab);
          expect(now.$1, space, reason: reason);
          expect(now.$3.take(terminals.length), terminals, reason: reason);
        }
        expect(
          adopted.spaces.take(withTerminals.spaces.length).map((s) => s.id),
          withTerminals.spaces.map((s) => s.id),
          reason: reason,
        );
        // Each labelled local terminal outside the layout is added once;
        // nothing else is.
        final added = [
          for (final (_, _, terminals) in after) ...terminals,
        ]..removeWhere(placed.containsKey);
        final expected = [
          for (final t in live)
            if (!placed.containsKey(t.address) &&
                !t.address.contains('/') &&
                (t.labels['herdr.space'] ?? '').isNotEmpty)
              t.address,
        ];
        expect(added..sort(), expected..sort(), reason: reason);
        // Ids stay unique.
        final ids = after.map((t) => t.$2).toList();
        expect(ids.toSet(), hasLength(ids.length), reason: reason);
        final spaceIds = adopted.spaces.map((s) => s.id).toList();
        expect(spaceIds.toSet(), hasLength(spaceIds.length), reason: reason);
        // A second time finds nothing more to adopt.
        String flat(HcLayout l) => [
          for (final (space, tab, terminals) in tabsOf(l))
            '$space/$tab:${terminals.join(',')}',
        ].join(' ');
        expect(flat(withAdopted(adopted, live)), flat(adopted), reason: reason);
      }
    });

    test('property: where tabs share an id, each keeps its place and its '
        'own terminals first, and each terminal is in one tab', () {
      for (var seed = 0; seed < 300; seed++) {
        final random = Random(seed);
        T pick<T>(List<T> from) => from[random.nextInt(from.length)];
        final addresses = [for (var i = 1; i <= 8; i++) 't$i'];
        final free = [...addresses]..shuffle(random);
        final layout = HcLayout([
          for (final space in ['s1', 's2', 's3'].take(1 + random.nextInt(3)))
            HcSpace(
              id: space,
              name: '',
              folder: '/w',
              tabs: [
                for (var i = random.nextInt(3); i > 0; i--)
                  HcTab(
                    id: pick(['b1', 'b2']),
                    name: '',
                    terminals: [
                      for (var j = random.nextInt(3); j > 0 && free.isNotEmpty; j--)
                        free.removeLast(),
                    ],
                  ),
              ],
            ),
        ]);
        final live = [
          for (final address in addresses)
            HcTerminal.fromJson(
              hcTerminal(
                address,
                labels: {
                  'herdr.space': pick(['s1', 's2', 's3', 's4']),
                  if (random.nextBool()) 'herdr.tab': pick(['b1', 'b2', 'b3']),
                },
              ),
            ),
        ];
        final adopted = withAdopted(layout, live);
        final reason = 'seed $seed';
        for (final space in layout.spaces) {
          final now = adopted.spaces.firstWhere((s) => s.id == space.id);
          for (final (i, tab) in space.tabs.indexed) {
            expect(now.tabs[i].id, tab.id, reason: reason);
            expect(now.tabs[i].terminals.take(tab.terminals.length), tab.terminals, reason: reason);
          }
        }
        final all = [
          for (final s in adopted.spaces)
            for (final t in s.tabs) ...t.terminals,
        ];
        expect(all..sort(), [...addresses]..sort(), reason: reason);
      }
    });

    test('a space and a tab show their most urgent agent', () {
      final s = _snapshot(
        [
          hcTerminal('t1', status: _status('working')),
          hcTerminal('t2', status: _status('blocked')),
          hcTerminal('t3', status: _status('idle')),
          hcTerminal('t4'),
        ],
        [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't3']),
            hcTab('b2', ['t2']),
          ]),
          hcSpace('s2', [
            hcTab('b3', ['t4']),
          ]),
        ],
      );
      expect(s.tabs.map((t) => t.status), [
        AgentStatus.working,
        AgentStatus.blocked,
        AgentStatus.unknown,
      ]);
      expect(s.workspaces.map((w) => w.status), [
        AgentStatus.blocked,
        AgentStatus.unknown,
      ]);
    });
  });

  group('hcAgentStatus', () {
    Map<String, Object?> agent(String state, {int turn = 3, int? seen}) =>
        hcTerminal(
          't1',
          status: _status(state),
          turn: turn,
          labels: {'herdr.seen': ?seen?.toString()},
        );

    test('working and blocked are themselves; error needs the user too', () {
      expect(_of(agent('working')), AgentStatus.working);
      expect(_of(agent('blocked')), AgentStatus.blocked);
      expect(_of(agent('error')), AgentStatus.blocked);
    });

    test('a turn nobody saw in the app is done; a seen one is idle', () {
      expect(_of(agent('idle', turn: 4, seen: 3)), AgentStatus.done);
      expect(_of(agent('done', turn: 4, seen: 3)), AgentStatus.done);
      expect(_of(agent('idle', turn: 4, seen: 4)), AgentStatus.idle);
      expect(_of(agent('done', turn: 4, seen: 4)), AgentStatus.idle);
    });

    test("without the app's label the program's word counts", () {
      expect(_of(agent('done')), AgentStatus.done);
      expect(_of(agent('idle')), AgentStatus.idle);
    });

    test('no status, or a word this build does not know, is unknown', () {
      expect(_of(hcTerminal('t1')), AgentStatus.unknown);
      expect(_of(agent('pondering')), AgentStatus.unknown);
    });
  });

  group('Claude Code sessions', () {
    const id = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
    final spaces = [
      hcSpace('s1', [
        hcTab('b1', ['t1', 't2', 't3', 't4']),
      ]),
    ];

    test('a Claude Code pane has the session of its foreground pid', () {
      final s = hcSnapshot(
        _hello,
        [
          for (final t in [
            hcTerminal('t1', status: _status('idle'), pid: 41),
            // Another agent with the same pid in the map has none.
            hcTerminal(
              't2',
              status: {'state': 'idle', 'app': 'codex'},
              pid: 42,
            ),
            // A Claude Code pane whose pid has no session.
            hcTerminal('t3', status: _status('working'), pid: 43),
            // A shell.
            hcTerminal('t4', pid: 44),
          ])
            HcTerminal.fromJson(t),
        ],
        HcLayout.fromJson({'spaces': spaces}),
        sessions: {
          AgentKind.claude: {41: id, 42: id, 44: id},
        },
      );
      final sessions = {
        for (final p in s.panes) p.id: p.agentSession?.transcript?.id,
      };
      expect(sessions, {'t1': id, 't2': null, 't3': null, 't4': null});
    });

    test('a Codex pane has the session of its foreground pid', () {
      const codexId = '01a22ba5-ff88-7fe3-8ab3-c1e081b3acde';
      final s = hcSnapshot(
        _hello,
        [
          for (final t in [
            hcTerminal('t1', status: _status('idle'), pid: 41),
            hcTerminal(
              't2',
              status: {'state': 'idle', 'app': 'codex'},
              pid: 42,
            ),
            // A Codex pane whose pid has no session.
            hcTerminal(
              't3',
              status: {'state': 'working', 'app': 'codex'},
              pid: 43,
            ),
          ])
            HcTerminal.fromJson(t),
        ],
        HcLayout.fromJson({'spaces': spaces}),
        sessions: {
          AgentKind.claude: {41: id, 42: id},
          // The Claude Code pane's pid in the Codex sessions: not its own.
          AgentKind.codex: {41: codexId, 42: codexId},
        },
      );
      final sessions = {
        for (final p in s.panes) p.id: p.agentSession?.transcript,
      };
      expect(sessions, {
        't1': (kind: AgentKind.claude, id: id),
        't2': (kind: AgentKind.codex, id: codexId),
        't3': null,
      });
    });

    test('a finished terminal has no foreground pid', () {
      final t = HcTerminal.fromJson({
        ...hcTerminal('t1', state: 'finished', status: _status('idle')),
        'foreground': null,
      });
      expect(t.foregroundPid, isNull);
      expect(agentPid(t), isNull);
      expect(
        agentPid(HcTerminal.fromJson(hcTerminal('t2', pid: 9))),
        isNull,
        reason: 'not an agent',
      );
      expect(
        agentPid(
          HcTerminal.fromJson(
            hcTerminal('t3', status: _status('idle'), pid: 9),
          ),
        ),
        (kind: AgentKind.claude, pid: 9),
      );
      expect(
        agentPid(
          HcTerminal.fromJson(
            hcTerminal('t3', status: {'state': 'idle', 'app': 'codex'}, pid: 9),
          ),
        ),
        (kind: AgentKind.codex, pid: 9),
      );
      expect(
        agentPid(
          HcTerminal.fromJson(
            hcTerminal('t3', status: {'state': 'idle', 'app': 'pi'}, pid: 9),
          ),
        ),
        isNull,
        reason: 'an agent whose session is not read',
      );
      expect(
        agentPid(
          HcTerminal.fromJson(
            hcTerminal('rohan/t3', status: _status('idle'), pid: 9),
          ),
        ),
        isNull,
        reason: 'a pid of another machine',
      );
      for (final pid in [0, -1]) {
        expect(
          agentPid(
            HcTerminal.fromJson(
              hcTerminal('t3', status: _status('idle'), pid: pid),
            ),
          ),
          isNull,
          reason: 'not a process id: $pid',
        );
      }
    });
  });
}
