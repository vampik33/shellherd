import 'package:flutter/material.dart' hide Tab;
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/ui/herdr_lists.dart';

final _now = DateTime(2026, 12, 15, 12);

HerdrSnapshot _snapshot(List<Agent> agents) => HerdrSnapshot(
  version: '0.1.23',
  protocol: 1,
  workspaces: const [],
  tabs: const [],
  panes: const [],
  agents: agents,
);

Agent _agent(
  String pane,
  AgentStatus status, {
  DateTime? since,
  String? title,
}) => Agent(
  paneId: pane,
  workspaceId: 'w1',
  tabId: 't1',
  status: status,
  agent: pane,
  title: title,
  since: since,
);

void main() {
  late DateTime now;

  setUp(() {
    now = _now;
    listClock = () => now;
  });
  tearDown(() => listClock = DateTime.now);

  Future<void> pump(WidgetTester tester, List<Agent> agents, {DateTime? asOf}) =>
      tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AgentsList(_snapshot(agents), onOpen: (_) {}, asOf: asOf),
          ),
        ),
      );

  test('an age is in whole minutes, hours or days; under a minute, or '
      'ahead, is just now', () {
    expect(
      [
        for (final age in [
          -const Duration(minutes: 5),
          Duration.zero,
          const Duration(seconds: 59),
          const Duration(minutes: 1),
          const Duration(minutes: 59, seconds: 59),
          const Duration(hours: 1),
          const Duration(hours: 23, minutes: 59),
          const Duration(days: 1),
          const Duration(days: 40),
        ])
          ageText(age),
      ],
      [
        'just now',
        'just now',
        'just now',
        '1 min',
        '59 min',
        '1 h',
        '23 h',
        '1 d',
        '40 d',
      ],
    );
  });

  testWidgets('the state line of an agent ends with how long it has been so; '
      'without the time, or for an idle agent, nothing', (tester) async {
    await pump(tester, [
      _agent(
        'a',
        AgentStatus.blocked,
        since: _now.subtract(const Duration(minutes: 4)),
        title: 'Apply?',
      ),
      _agent('b', AgentStatus.working, since: _now.subtract(const Duration(hours: 2))),
      _agent('c', AgentStatus.done),
      _agent('d', AgentStatus.idle, since: _now),
      // The computer's clock ahead of the phone's.
      _agent('e', AgentStatus.working, since: _now.add(const Duration(minutes: 3))),
    ]);
    expect(find.text('Apply?'), findsOneWidget);
    expect(find.text(' · 4 min'), findsOneWidget);
    expect(find.text(' · 2 h'), findsOneWidget);
    expect(find.text(' · just now'), findsOneWidget);
    expect(find.text('done'), findsOneWidget);
    expect(find.textContaining(' · '), findsNWidgets(3), reason: 'c and d: none');
  });

  testWidgets('a current list goes on counting each minute; one as of a '
      'time counts to that time and stays', (tester) async {
    final since = _now.subtract(const Duration(minutes: 4));
    await pump(tester, [_agent('a', AgentStatus.working, since: since)]);
    expect(find.text(' · 4 min'), findsOneWidget);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(find.text(' · 5 min'), findsOneWidget);

    await pump(tester, [
      _agent('a', AgentStatus.working, since: since),
    ], asOf: _now.add(const Duration(minutes: 1)));
    now = now.add(const Duration(hours: 3));
    await tester.pump(const Duration(minutes: 1));
    expect(find.text(' · 5 min'), findsOneWidget);
  });

  testWidgets('two spaces with one tab id each keep their own panes and tab '
      'labels', (tester) async {
    // The Herdr app can save two spaces whose tabs share an id.
    const snapshot = HerdrSnapshot(
      version: '0.1.23',
      protocol: 1,
      workspaces: [
        Workspace(id: 'w1', label: 'alpha', paneCount: 1, status: AgentStatus.working),
        Workspace(id: 'w2', label: 'beta', paneCount: 1, status: AgentStatus.working),
      ],
      tabs: [
        Tab(id: 'b1', workspaceId: 'w1', label: 'one', paneCount: 1, status: AgentStatus.working),
        Tab(id: 'b1', workspaceId: 'w2', label: 'two', paneCount: 1, status: AgentStatus.working),
      ],
      panes: [
        Pane(id: 'p1', workspaceId: 'w1', tabId: 'b1', status: AgentStatus.working, label: 'pane one'),
        Pane(id: 'p2', workspaceId: 'w2', tabId: 'b1', status: AgentStatus.working, label: 'pane two'),
      ],
      agents: [
        Agent(paneId: 'p1', workspaceId: 'w1', tabId: 'b1', status: AgentStatus.working, name: 'first'),
        Agent(paneId: 'p2', workspaceId: 'w2', tabId: 'b1', status: AgentStatus.working, name: 'second'),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SpacesList(snapshot, onOpen: (_) {})),
      ),
    );
    expect(find.text('pane one'), findsOneWidget);
    expect(find.text('pane two'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AgentsList(snapshot, onOpen: (_) {})),
      ),
    );
    expect(find.text('alpha › one'), findsOneWidget);
    expect(find.text('beta › two'), findsOneWidget);
  });
}
