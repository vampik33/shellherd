import 'dart:async';

import 'package:flutter/foundation.dart';

import '../herdr/api/herdr_client.dart';
import '../herdr/herdr_connection.dart';
import '../herdr/transcript/transcript_stream.dart' show retryWait;
import '../ssh/host.dart';
import 'notifier.dart';

/// The statuses that notify: the agent needs the user, or it finished.
const alertStatuses = {AgentStatus.blocked, AgentStatus.done};

/// What a notification says about one agent.
class AgentAlert {
  const AgentAlert({
    required this.paneId,
    required this.status,
    required this.agent,
    required this.where,
    this.kind,
    this.message,
    this.update = false,
  });

  final String paneId;

  /// One of [alertStatuses]. An agent that finished as idle (see
  /// [agentChanges]) alerts as done.
  final AgentStatus status;

  /// The name of the agent, for example "claude".
  final String agent;

  /// Workspace and tab, for example "api-server › 1".
  final String where;

  /// What a blocked agent waits for, when it says.
  final BlockedKind? kind;

  /// What the agent says it is doing, or its title (herdr): "Apply these
  /// changes?".
  final String? message;

  /// Its notification is up already, and this changes only its words.
  final bool update;

  /// What the notification of this alert says, besides the host.
  Object get words => (status, agent, where, kind, message);

  AgentAlert asUpdate() => AgentAlert(
    paneId: paneId,
    status: status,
    agent: agent,
    where: where,
    kind: kind,
    message: message,
    update: true,
  );
}

/// The notifications to show and to take back, from the statuses [before]
/// (pane id to status) to [now].
///
/// An agent alerts when its status changes into one of [alertStatuses]. Its
/// notification goes when it leaves them, or the agent goes away. One that
/// stays in the same of them is in `stay`, with what it says now: a
/// blocked agent can come to ask something else. A sub-agent
/// ([Agent.subAgent]) never alerts: it counts as gone.
///
/// An agent that goes from working to idle alerts as done too: a finish
/// nobody watched can come as idle. herdr 0.9.5 reports one in the active
/// tab so when no client is attached; the Herdr app marks one seen while
/// its window is active with the agent on screen. [idleAlerts] are the
/// panes alerted that way and still idle: their notification goes when
/// the agent leaves idle or goes away, and turning done does not alert
/// again (the Herdr app's idle can come before its turn goes up). The
/// result holds the new set.
({
  List<AgentAlert> show,
  List<AgentAlert> stay,
  List<String> cancel,
  Set<String> idleAlerts,
})
agentChanges(
  Map<String, AgentStatus> before,
  HerdrSnapshot now, {
  Set<String> idleAlerts = const {},
}) {
  final show = <AgentAlert>[];
  final stay = <AgentAlert>[];
  final current = <String>{};
  final idle = <String>{};
  for (final agent in now.agents) {
    if (agent.subAgent) continue;
    final was = before[agent.paneId];
    final stays = idleAlerts.contains(agent.paneId);
    if (agent.status == AgentStatus.idle &&
        (stays || was == AgentStatus.working)) {
      idle.add(agent.paneId);
      if (!stays) show.add(_alert(now, agent, AgentStatus.done));
      continue;
    }
    if (!alertStatuses.contains(agent.status)) continue;
    current.add(agent.paneId);
    if (was == agent.status) {
      stay.add(_alert(now, agent, agent.status));
      continue;
    }
    if (stays && agent.status == AgentStatus.done) continue;
    show.add(_alert(now, agent, agent.status));
  }
  final cancel = [
    for (final MapEntry(key: paneId, value: status) in before.entries)
      if ((alertStatuses.contains(status) || idleAlerts.contains(paneId)) &&
          !current.contains(paneId) &&
          !idle.contains(paneId))
        paneId,
  ];
  return (show: show, stay: stay, cancel: cancel, idleAlerts: idle);
}

AgentAlert _alert(HerdrSnapshot s, Agent agent, AgentStatus status) =>
    AgentAlert(
      paneId: agent.paneId,
      status: status,
      agent: agent.displayName,
      where: _where(s, agent),
      kind: status == AgentStatus.blocked ? agent.blockedKind : null,
      message: agent.title,
    );

String _where(HerdrSnapshot s, Agent agent) {
  final workspace = s.workspace(agent.workspaceId)?.label;
  final tab = s.tab(agent.workspaceId, agent.tabId)?.label;
  return [?workspace, ?tab].join(' › ');
}

/// Watches the agents of one host over [connection], which it owns, and
/// notifies when one needs the user or is done.
///
/// The first snapshot only sets the statuses to compare with: turning the
/// watch on does not notify about what is already on the screen. The
/// statuses stay over a lost link, so a change during the gap notifies once
/// the link is back, and nothing notifies twice.
///
/// A watcher before this one, or an earlier run, may have left alerts up
/// that it can no longer take back. So the first snapshot takes back those
/// of the agents that neither alert nor are idle, and of the [alerted]
/// panes that are gone; an idle agent's goes once it leaves idle for a
/// status that does not alert, or goes away. Where the system lists its
/// notifications (Android), the first snapshot also takes back the host's
/// alerts of panes that are gone, as an earlier run leaves them.
class AgentWatcher {
  AgentWatcher(
    this.host,
    this.connection, {
    required this.notifier,
    this.noServerRetry = const Duration(minutes: 1),
    this._alerted = const {},
  });

  final Host host;
  final HerdrConnection connection;
  final Notifier notifier;

  /// How long to wait before looking again for a herdr server that was not
  /// running; [HerdrConnection] does not retry that by itself. Each look
  /// is a new SSH login, so the wait doubles with each look that finds no
  /// server, up to 16 times this, and starts over once the link is live.
  final Duration noServerRetry;

  Map<String, AgentStatus>? _last;
  Set<String> _idleAlerts = const {};

  /// The panes whose alert a watcher of this host before this one may have
  /// left up, until the first snapshot.
  Set<String> _alerted;

  /// The agents idle in the first snapshot and since: an earlier watcher
  /// may have left their done alert up.
  final _idleAtStart = <String>{};

  /// The words of each alert this watcher showed, while it may be up: an
  /// agent that stays blocked can say something else, which updates it.
  final _words = <String, Object>{};
  String? _shown;
  Timer? _retry;

  /// The looks that found no server since the link was last live.
  var _noServer = 0;
  var _disposed = false;

  void start() {
    connection.snapshot.addListener(_onSnapshot);
    connection.state.addListener(_onState);
    connection.connect();
  }

  /// The pane that the user has on the screen, or null. It does not notify,
  /// and its notification goes.
  set shownPane(String? paneId) {
    _shown = paneId;
    if (paneId != null) _cancel(paneId);
  }

  void _cancel(String paneId) {
    _words.remove(paneId);
    unawaited(_logged('cancel', notifier.cancel(host.id, paneId)));
  }

  void _show(AgentAlert alert) {
    _words[alert.paneId] = alert.words;
    unawaited(_logged('show', notifier.show(host, alert)));
  }

  /// Waits for [call]; a failure, as on a desktop with no notification
  /// server, is only logged.
  static Future<void> _logged(String what, Future<void> call) async {
    try {
      await call;
    } catch (e) {
      debugPrint('shellherd watch: cannot $what a notification: $e');
    }
  }

  void _onSnapshot() {
    final snapshot = connection.snapshot.value;
    if (snapshot == null) return;
    final before = _last;
    final now = _last = {
      for (final a in snapshot.agents)
        if (!a.subAgent) a.paneId: a.status,
    };
    if (before == null) {
      for (final MapEntry(key: paneId, value: status) in now.entries) {
        if (status == AgentStatus.idle) {
          _idleAtStart.add(paneId);
        } else if (!alertStatuses.contains(status)) {
          _cancel(paneId);
        }
      }
      _alerted.where((paneId) => !now.containsKey(paneId)).forEach(_cancel);
      _alerted = const {};
      unawaited(
        _logged(
          'take back an earlier',
          notifier.cancelStale(
            host.id,
            // Those of the panes still there were taken care of above. A
            // watcher replaced meanwhile may not know a new alert: none go.
            keep: () => _disposed ? null : {...?_last?.keys, ...alerted},
          ),
        ),
      );
      return;
    }
    final changes = agentChanges(before, snapshot, idleAlerts: _idleAlerts);
    _idleAlerts = changes.idleAlerts;
    changes.cancel.forEach(_cancel);
    _idleAtStart.removeWhere((paneId) {
      final status = now[paneId];
      if (status == AgentStatus.idle) return false;
      if (status == null || !alertStatuses.contains(status)) _cancel(paneId);
      return true;
    });
    for (final alert in changes.show) {
      if (alert.paneId != _shown) _show(alert);
    }
    for (final alert in changes.stay) {
      final words = _words[alert.paneId];
      if (words != null && words != alert.words) _show(alert.asUpdate());
    }
  }

  /// The panes that may have an alert up: for the watcher that replaces
  /// this one, or to take back.
  Set<String> get alerted => {
    ..._alerted,
    for (final MapEntry(key: paneId, value: status) in (_last ?? {}).entries)
      if (alertStatuses.contains(status) ||
          _idleAlerts.contains(paneId) ||
          _idleAtStart.contains(paneId))
        paneId,
  };

  /// Takes back the alerts of this host, which no longer is watched: no
  /// watcher would take them back later. With [all], also every other
  /// alert of the host that the system shows, such as one an earlier run
  /// left whose sweep this watcher did not finish. Completes when the
  /// notifier has taken them.
  Future<void> cancelAlerts({bool all = false}) => Future.wait([
    for (final paneId in alerted)
      _logged('cancel', notifier.cancel(host.id, paneId)),
    if (all)
      _logged(
        'take back an earlier',
        notifier.cancelStale(host.id, keep: () => const {}),
      ),
  ]);

  void _onState() {
    _retry?.cancel();
    _retry = null;
    final state = connection.state.value;
    if (state is LinkLive) _noServer = 0;
    if (state is LinkNoServer) {
      final wait = retryWait(++_noServer, noServerRetry, noServerRetry * 16);
      _retry = Timer(wait, connection.connect);
    }
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
    connection.snapshot.removeListener(_onSnapshot);
    connection.state.removeListener(_onState);
    connection.dispose();
  }
}
