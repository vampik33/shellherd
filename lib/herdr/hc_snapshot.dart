import 'agent_kind.dart';
import 'api/hc_client.dart';
import 'api/herdr_client.dart';

/// The Herdr app's session as a [HerdrSnapshot], so the lists, the pane
/// screen and the notifications serve both servers.
///
/// Spaces and tabs come from the app's [layout]; each terminal in them is a
/// pane, its address the pane id. A live terminal outside the layout
/// stands where the app puts it once it adopts it, see [withAdopted]; one
/// without a `herdr.space` label, such as a worker an agent started, is
/// left out, as the app leaves it out.
///
/// An agent is a live terminal that reports a status. One that another
/// terminal started (its `parent`) is a sub-agent: it reports to that one,
/// so it does not notify, as in the app.
///
/// A Claude Code or Codex agent's pane has its session from [sessions],
/// by its kind and the pid of the process in front of its terminal
/// ([agentPid]); an OpenCode agent's from [openCodeSessions], by its
/// terminal's address (see `openCodeSessionIn`).
HerdrSnapshot hcSnapshot(
  HcHello hello,
  List<HcTerminal> terminals,
  HcLayout layout, {
  Map<AgentKind, Map<int, String>> sessions = const {},
  Map<String, String> openCodeSessions = const {},
}) {
  AgentSession? session(AgentKind kind, String? id) => switch (id) {
    final id? => AgentSession(
      agent: kind.name,
      kind: AgentSessionKind.id,
      value: id,
    ),
    null => null,
  };
  Pane pane(HcTerminal t, String space, String tab) =>
      _pane(t, space, tab, switch (agentPid(t)) {
        (kind: AgentKind.opencode, pid: _) => session(
          AgentKind.opencode,
          openCodeSessions[t.address],
        ),
        (:final kind, :final pid) => session(kind, sessions[kind]?[pid]),
        null => null,
      });

  final live = {
    for (final t in terminals)
      if (t.live) t.address: t,
  };
  layout = withAdopted(layout, live.values);

  final panes = <Pane>[];
  final tabs = <Tab>[];
  final workspaces = <Workspace>[];
  for (final space in layout.spaces) {
    final spacePanes = <Pane>[];
    for (final (j, tab) in space.tabs.indexed) {
      final tabPanes = [
        for (final address in tab.terminals)
          if (live[address] case final t?) pane(t, space.id, tab.id),
      ];
      tabs.add(
        Tab(
          id: tab.id,
          workspaceId: space.id,
          label: tab.name.isNotEmpty ? tab.name : '${j + 1}',
          paneCount: tabPanes.length,
          status: _mostUrgent(tabPanes),
        ),
      );
      spacePanes.addAll(tabPanes);
    }
    workspaces.add(
      Workspace(
        id: space.id,
        label: space.name.isNotEmpty
            ? space.name
            : _derivedName(space, spacePanes, live),
        paneCount: spacePanes.length,
        status: _mostUrgent(spacePanes),
      ),
    );
    panes.addAll(spacePanes);
  }

  return HerdrSnapshot(
    version: hello.version,
    protocol: hello.generation,
    workspaces: workspaces,
    tabs: tabs,
    panes: panes,
    paneSizes: {
      for (final p in panes)
        if (live[p.id] case HcTerminal(:final cols?, :final rows?))
          p.id: PaneSize(cols, rows),
    },
    agents: [
      for (final p in panes)
        if (live[p.id] case final t? when t.status != null)
          Agent(
            paneId: t.address,
            workspaceId: p.workspaceId,
            tabId: p.tabId,
            status: p.status,
            name: t.name,
            agent: t.status!.app,
            displayAgent: t.status!.app,
            title: t.status!.msg,
            subAgent: t.parent?.isNotEmpty ?? false,
            blockedKind: t.status!.kind,
            since: t.since,
            pinned: t.pinned,
          ),
    ],
  );
}

/// [layout] with the live terminals outside it that the Herdr app adopts,
/// where it puts them (herdr-app 0.1.21, `adopt_layout`): those with a
/// `herdr.space` label, in the order of their addresses. A space that does
/// not exist is made first, after the others, in the folder of the
/// terminal, with its tab. Otherwise the terminal goes in the tab its
/// `herdr.tab` label names, after that tab's panes; without the label, or
/// for a tab that does not exist, in a new tab at the end of the space.
/// A new tab has the id of the label, else `adopt:tb:<address>`, which is
/// also its id where the label's is another space's tab: the app would
/// give two tabs that id. Where two tabs have one id already, as the app
/// can save them, a label finds the first, as the app's lookup does. The
/// app does it while its window runs; until then, and while it is closed,
/// this shows the same.
///
/// A terminal of another machine (`machine/t7`) has its place in that
/// machine's layout, which this one is not, so it stays out.
HcLayout withAdopted(HcLayout layout, Iterable<HcTerminal> live) {
  final inLayout = {
    for (final space in layout.spaces)
      for (final tab in space.tabs) ...tab.terminals,
  };
  final orphans = [
    for (final t in live)
      if (!inLayout.contains(t.address) &&
          !t.address.contains('/') &&
          (t.labels[HcTerminal.spaceLabel] ?? '').isNotEmpty)
        t,
  ]..sort((a, b) => a.address.compareTo(b.address));
  if (orphans.isEmpty) return layout;

  final spaces = [
    for (final space in layout.spaces)
      (id: space.id, name: space.name, folder: space.folder),
  ];
  final tabsOf = <String, List<_AdoptTab>>{
    for (final space in layout.spaces)
      space.id: [
        for (final tab in space.tabs)
          (id: tab.id, name: tab.name, terminals: [...tab.terminals]),
      ],
  };

  /// The first tab with each id: the app finds a tab by its id alone.
  final firstTab = <String, _AdoptTab>{};
  for (final tabs in tabsOf.values) {
    for (final tab in tabs) {
      firstTab.putIfAbsent(tab.id, () => tab);
    }
  }

  /// The app's id for something new that [address] brings, with [prefix]:
  /// the same on every screen, and taken by nothing yet.
  String adoptionId(String prefix, String address) {
    final base = 'adopt:$prefix:$address';
    var id = base;
    for (var suffix = 1; tabsOf.containsKey(id) || firstTab.containsKey(id);) {
      id = '$base:${suffix++}';
    }
    return id;
  }

  for (final t in orphans) {
    final space = t.labels[HcTerminal.spaceLabel]!;
    final label = t.labels[HcTerminal.tabLabel] ?? '';
    final newSpace = !tabsOf.containsKey(space);
    final tab = label.isEmpty || (newSpace && firstTab.containsKey(label))
        ? adoptionId('tb', t.address)
        : label;
    if (newSpace) {
      spaces.add((id: space, name: '', folder: t.cwd));
      tabsOf[space] = [];
    } else if (firstTab[tab] case final target?) {
      target.terminals.add(t.address);
      continue;
    }
    final added = (id: tab, name: '', terminals: [t.address]);
    tabsOf[space]!.add(added);
    firstTab[tab] = added;
  }
  return HcLayout([
    for (final space in spaces)
      HcSpace(
        id: space.id,
        name: space.name,
        folder: space.folder,
        tabs: [
          for (final tab in tabsOf[space.id]!)
            HcTab(id: tab.id, name: tab.name, terminals: tab.terminals),
        ],
      ),
  ]);
}

/// A tab of [withAdopted], which adopted terminals join.
typedef _AdoptTab = ({String id, String name, List<String> terminals});

/// The pane of [t], with [session] its agent's session.
Pane _pane(HcTerminal t, String space, String tab, AgentSession? session) =>
    Pane(
      id: t.address,
      workspaceId: space,
      tabId: tab,
      status: hcAgentStatus(t),
      agent: t.status?.app,
      displayAgent: t.status?.app,
      label: t.name,
      title: t.title.isEmpty ? null : t.title,
      cwd: t.cwd,
      turn: t.turn,
      agentSession: session,
    );

/// The agent and the pid whose session the pane of [t] shows: the process
/// in front of a live terminal of this machine whose agent reports as
/// Claude Code, Codex or OpenCode. A terminal of another machine the core connects
/// to (`machine/t7`) has its pid there, and its transcript too. A pid
/// that is not a process id has none: one such pid must not stop the
/// lookup of the others.
({AgentKind kind, int pid})? agentPid(HcTerminal t) =>
    switch ((AgentKind.of(t.status?.app), t.foregroundPid)) {
      (final AgentKind kind, final int pid)
          when pid > 0 && t.live && !t.address.contains('/') =>
        (kind: kind, pid: pid),
      _ => null,
    };

/// The state of [t] as herdr names it.
///
/// `error` needs the user as `blocked` does. An agent that finished while
/// nobody looked is `done`, as the Herdr app shows it: its [HcTerminal.turn]
/// is past the turn the app saw last. Without the app's label, the
/// program's own word counts.
AgentStatus hcAgentStatus(HcTerminal t) {
  final status = t.status;
  if (status == null) return AgentStatus.unknown;
  final seen = t.seen;
  return switch (status.state) {
    'working' => AgentStatus.working,
    'blocked' || 'error' => AgentStatus.blocked,
    'idle' || 'done' when seen != null =>
      t.turn > seen ? AgentStatus.done : AgentStatus.idle,
    'done' => AgentStatus.done,
    'idle' => AgentStatus.idle,
    _ => AgentStatus.unknown,
  };
}

/// blocked > done > working > idle, as the app sums a space or a tab up;
/// [AgentStatus.unknown] without any agent.
AgentStatus _mostUrgent(List<Pane> panes) {
  for (final s in const [
    AgentStatus.blocked,
    AgentStatus.done,
    AgentStatus.working,
    AgentStatus.idle,
  ]) {
    if (panes.any((p) => p.status == s)) return s;
  }
  return AgentStatus.unknown;
}

/// A space nobody named: the app's name for the place of its first
/// terminal ("space / tab"), else the last part of that terminal's folder,
/// else of the folder the space was made in.
String _derivedName(
  HcSpace space,
  List<Pane> panes,
  Map<String, HcTerminal> live,
) {
  final first = live[panes.firstOrNull?.id];
  final where = first?.labels[HcTerminal.whereLabel];
  if (where != null && where.contains(' / ')) {
    return where.substring(0, where.indexOf(' / '));
  }
  final folder = first?.cwd ?? space.folder;
  return folder.split('/').where((p) => p.isNotEmpty).lastOrNull ?? folder;
}
