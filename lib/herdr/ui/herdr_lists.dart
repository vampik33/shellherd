import 'dart:async';

import 'package:flutter/material.dart';

import '../../ui/palette.dart';
import '../agent_kind.dart';
import '../api/herdr_client.dart';

/// The colour of an agent state, as in Herdr app. An unknown state is hollow.
class StatusDot extends StatelessWidget {
  const StatusDot(this.status, {super.key});

  final AgentStatus status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      AgentStatus.blocked => Graphite.blocked,
      AgentStatus.working => Graphite.working,
      AgentStatus.done => Graphite.done,
      AgentStatus.idle => Graphite.idle,
      AgentStatus.unknown => null,
    };
    return Semantics(
      label: status.name,
      child: Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color,
          border: color == null ? Border.all(color: Graphite.dim) : null,
        ),
      ),
    );
  }
}

/// What the lists offer besides opening a pane. A null action is not
/// offered: there is no link, the server cannot, or another change is on
/// its way.
class ListActions {
  const ListActions({
    this.newSpace,
    this.newAgent,
    this.closeSpace,
    this.closeAgent,
    this.pinAgent,
    this.agents = AgentProgram.values,
  });

  static const none = ListActions();

  final VoidCallback? newSpace;

  /// Starts the agent in a new tab of the space.
  final void Function(Workspace space, AgentProgram agent)? newAgent;
  final void Function(Workspace space)? closeSpace;
  final void Function(Agent agent)? closeAgent;

  /// Pins the agent, or unpins it with false.
  final void Function(Agent agent, bool pinned)? pinAgent;

  /// The agents [newAgent] offers: the ones the PC can start, as far as
  /// known.
  final List<AgentProgram> agents;
}

/// All agents of the session, the ones that need attention first, and
/// pinned ones first in each group.
class AgentsList extends StatelessWidget {
  const AgentsList(
    this.snapshot, {
    super.key,
    required this.onOpen,
    this.actions = ListActions.none,
    this.asOf,
  });

  final HerdrSnapshot snapshot;

  /// Opens the pane with this id.
  final void Function(String paneId) onOpen;
  final ListActions actions;

  /// The time an out-of-date [snapshot] is as of; null while it is current.
  final DateTime? asOf;

  @override
  Widget build(BuildContext context) => snapshot.agents.isEmpty
      ? const _Empty(_noAgents)
      : ListView(
          key: const PageStorageKey('agents'),
          children: _agentRows(
            snapshot,
            onOpen: onOpen,
            actions: actions,
            asOf: asOf,
          ),
        );
}

const _noAgents = 'No agents are running.';
const _noSpaces = 'No spaces yet.';

const _agentGroups = [
  ('needs you', [AgentStatus.blocked, AgentStatus.done]),
  ('working', [AgentStatus.working]),
  ('idle', [AgentStatus.idle, AgentStatus.unknown]),
];

/// The agents in [_agentGroups], each group under its title.
List<Widget> _agentRows(
  HerdrSnapshot snapshot, {
  required void Function(String paneId) onOpen,
  required ListActions actions,
  String? selected,
  DateTime? asOf,
}) {
  final workspaces = {for (final w in snapshot.workspaces) w.id: w.label};
  final tabs = {for (final t in snapshot.tabs) t.id: t.label};

  Widget row(Agent a) => _Row(
    status: a.status,
    title: a.displayName,
    aside: '${workspaces[a.workspaceId]} › ${tabs[a.tabId]}',
    detail: a.title ?? _statusLine(a.status),
    detailColor: a.status == AgentStatus.blocked ? Graphite.blocked : null,
    since: a.since,
    asOf: asOf,
    selected: a.paneId == selected,
    pinned: a.pinned,
    onTap: () => onOpen(a.paneId),
    menu: [
      if (actions.pinAgent case final pin?)
        (a.pinned ? 'Unpin' : 'Pin', () => pin(a, !a.pinned)),
      if (actions.closeAgent case final close?) ('Close agent', () => close(a)),
    ],
  );

  List<Widget> section(String title, List<AgentStatus> statuses) {
    final group = [
      for (final s in statuses) ...snapshot.agents.where((a) => a.status == s),
    ];
    final agents = [
      ...group.where((a) => a.pinned),
      ...group.where((a) => !a.pinned),
    ];
    return agents.isEmpty
        ? const []
        : [_Section(title, agents.length), ...agents.map(row)];
  }

  return [
    for (final (title, statuses) in _agentGroups) ...section(title, statuses),
  ];
}

/// An idle agent has nothing to say.
String? _statusLine(AgentStatus status) => switch (status) {
  AgentStatus.idle || AgentStatus.unknown => null,
  _ => status.name,
};

/// Workspaces, their tabs and their panes, as in the herdr sidebar.
class SpacesList extends StatelessWidget {
  const SpacesList(
    this.snapshot, {
    super.key,
    required this.onOpen,
    this.actions = ListActions.none,
  });

  final HerdrSnapshot snapshot;

  /// Opens the pane with this id.
  final void Function(String paneId) onOpen;
  final ListActions actions;

  @override
  Widget build(BuildContext context) =>
      snapshot.workspaces.isEmpty && actions.newSpace == null
      ? const _Empty(_noSpaces)
      : ListView(
          key: const PageStorageKey('spaces'),
          children: _spaceRows(snapshot, onOpen: onOpen, actions: actions),
        );
}

/// With no spaces, a note under the title, where a new one can be made.
List<Widget> _spaceRows(
  HerdrSnapshot snapshot, {
  required void Function(String paneId) onOpen,
  required ListActions actions,
  String? selected,
}) => [
  _Section('spaces', snapshot.workspaces.length, onAdd: actions.newSpace),
  if (snapshot.workspaces.isEmpty) const _Note(_noSpaces),
  for (final w in snapshot.workspaces) ...[
    _Row(
      status: w.status,
      title: w.label,
      aside: '${w.paneCount} pane${w.paneCount == 1 ? '' : 's'}',
      menu: [
        if (actions.newAgent case final start?)
          for (final kind in actions.agents)
            ('New ${kind.label} agent', () => start(w, kind)),
        if (actions.closeSpace case final close?)
          ('Close space', () => close(w)),
      ],
    ),
    for (final t in snapshot.tabs.where((t) => t.workspaceId == w.id)) ...[
      _Row(status: t.status, title: t.label, indent: 1),
      for (final p in snapshot.panes.where((p) => p.tabId == t.id))
        _Row(
          status: p.status,
          title: p.displayName,
          aside: p.cwd,
          indent: 2,
          selected: p.id == selected,
          onTap: () => onOpen(p.id),
        ),
    ],
  ],
];

/// Both lists in one column, spaces first, as the herdr sidebar on a wide
/// screen. The row of the [selected] pane stands out.
class HerdrSidebar extends StatelessWidget {
  const HerdrSidebar(
    this.snapshot, {
    super.key,
    required this.onOpen,
    this.selected,
    this.actions = ListActions.none,
    this.asOf,
  });

  final HerdrSnapshot snapshot;

  /// Opens the pane with this id.
  final void Function(String paneId) onOpen;
  final String? selected;
  final ListActions actions;

  /// The time an out-of-date [snapshot] is as of; null while it is current.
  final DateTime? asOf;

  @override
  Widget build(BuildContext context) => ListView(
    key: const PageStorageKey('sidebar'),
    children: [
      if (snapshot.workspaces.isEmpty && actions.newSpace == null)
        const _Note(_noSpaces)
      else
        ..._spaceRows(
          snapshot,
          onOpen: onOpen,
          actions: actions,
          selected: selected,
        ),
      if (snapshot.agents.isEmpty)
        const _Note(_noAgents)
      else
        ..._agentRows(
          snapshot,
          onOpen: onOpen,
          actions: actions,
          selected: selected,
          asOf: asOf,
        ),
    ],
  );
}

class _Section extends StatelessWidget {
  const _Section(this.title, this.count, {this.onAdd});

  final String title;
  final int count;

  /// What a "New space" + button after the count does; null, no button.
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontFamily: monoFont,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: Graphite.muted,
          ),
        ),
        Row(
          children: [
            Text(
              '$count',
              style: const TextStyle(
                fontFamily: monoFont,
                fontSize: 12,
                color: Graphite.dim,
              ),
            ),
            if (onAdd case final onPressed?)
              _SmallButton(
                child: IconButton(
                  tooltip: 'New space',
                  padding: EdgeInsets.zero,
                  iconSize: 18,
                  icon: const Icon(Icons.add, color: Graphite.muted),
                  onPressed: onPressed,
                ),
              ),
          ],
        ),
      ],
    ),
  );
}

/// Keeps a button from making its row taller.
class _SmallButton extends StatelessWidget {
  const _SmallButton({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 4),
    child: SizedBox(width: 28, height: 20, child: child),
  );
}

/// One line with a state dot, and an optional second line under it.
class _Row extends StatelessWidget {
  const _Row({
    required this.status,
    required this.title,
    this.aside,
    this.detail,
    this.detailColor,
    this.since,
    this.asOf,
    this.indent = 0,
    this.selected = false,
    this.pinned = false,
    this.onTap,
    this.menu = const [],
  });

  final AgentStatus status;
  final String title;
  final String? aside;
  final String? detail;
  final Color? detailColor;

  /// When the state on the [detail] line began; its age follows the line.
  final DateTime? since;

  /// What the age counts to: the time an out-of-date row is as of; null,
  /// now, as it goes on.
  final DateTime? asOf;
  final int indent;
  final bool selected;

  /// A pin after the title.
  final bool pinned;
  final VoidCallback? onTap;

  /// Items of a menu at the end of the title line; none, no menu.
  final List<(String, VoidCallback)> menu;

  static const _dim = TextStyle(
    fontFamily: monoFont,
    fontSize: 12,
    color: Graphite.dim,
  );

  @override
  Widget build(BuildContext context) {
    final row = _content();
    return Semantics(
      selected: selected,
      // Only the selected row gets a Material of its own, for its colour.
      child: selected ? Material(color: Graphite.selected, child: row) : row,
    );
  }

  Widget _content() => InkWell(
    onTap: onTap,
    child: Padding(
      padding: EdgeInsets.fromLTRB(12.0 + 16 * indent, 9, 12, 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusDot(status),
              const SizedBox(width: 8),
              // Without an aside, the title takes the room up to the menu.
              Flexible(
                fit: aside == null && menu.isNotEmpty
                    ? FlexFit.tight
                    : FlexFit.loose,
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: monoFont,
                    fontWeight: indent == 0 ? FontWeight.w700 : null,
                  ),
                ),
              ),
              if (pinned) ...[
                const SizedBox(width: 4),
                const Icon(
                  Icons.push_pin,
                  size: 12,
                  color: Graphite.muted,
                  semanticLabel: 'pinned',
                ),
              ],
              if (aside case final aside?) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    aside,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _dim,
                  ),
                ),
              ],
              if (menu.isNotEmpty)
                _SmallButton(
                  child: PopupMenuButton<VoidCallback>(
                    tooltip: 'Actions for $title',
                    padding: EdgeInsets.zero,
                    iconSize: 18,
                    icon: const Icon(Icons.more_vert, color: Graphite.dim),
                    onSelected: (action) => action(),
                    itemBuilder: (context) => [
                      for (final (label, action) in menu)
                        PopupMenuItem(value: action, child: Text(label)),
                    ],
                  ),
                ),
            ],
          ),
          if (detail case final detail?)
            Padding(
              padding: const EdgeInsets.only(left: 17),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _dim.copyWith(color: detailColor),
                    ),
                  ),
                  if (since case final since?) _Age(since, asOf: asOf),
                ],
              ),
            ),
        ],
      ),
    ),
  );
}

/// A dim line in place of an empty list.
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
    child: Text(text, style: _Row._dim),
  );
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(child: Text(text));
}

/// " · 4 min": how long ago [since] was, at [asOf] or, without it, now,
/// which it follows each minute. A time after that, as a computer's clock
/// ahead of the phone's gives, is "just now".
class _Age extends StatefulWidget {
  const _Age(this.since, {this.asOf});

  final DateTime since;
  final DateTime? asOf;

  @override
  State<_Age> createState() => _AgeState();
}

class _AgeState extends State<_Age> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _ticks();
  }

  @override
  void didUpdateWidget(_Age old) {
    super.didUpdateWidget(old);
    _ticks();
  }

  /// A minute tick while the age counts to now; none for a time as of.
  void _ticks() {
    if (widget.asOf != null) {
      _tick?.cancel();
      _tick = null;
    } else {
      _tick ??= Timer.periodic(
        const Duration(minutes: 1),
        (_) => setState(() {}),
      );
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
    ' · ${ageText((widget.asOf ?? listClock()).difference(widget.since))}',
    maxLines: 1,
    style: _Row._dim,
  );
}

/// The time the ages count to while the lists are current.
@visibleForTesting
DateTime Function() listClock = DateTime.now;

/// [age] as the lists write it: "just now", "4 min", "3 h", "2 d".
@visibleForTesting
String ageText(Duration age) => switch (age) {
  _ when age.inMinutes < 1 => 'just now',
  _ when age.inHours < 1 => '${age.inMinutes} min',
  _ when age.inDays < 1 => '${age.inHours} h',
  _ => '${age.inDays} d',
};
