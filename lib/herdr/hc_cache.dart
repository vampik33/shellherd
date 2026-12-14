import 'dart:async';

import 'agent_kind.dart';
import 'api/hc_client.dart';
import 'api/herdr_client.dart';
import 'hc_snapshot.dart';
import 'server_api.dart';
import 'transcript/agent_sessions.dart';

/// Keeps a copy of the Herdr app's session current, over one link.
///
/// As [HerdrCache] does, every change only marks the copy as old; the new
/// state comes from a whole read of the terminals and the layout. The
/// subscription starts before the first read, so no change falls between
/// them.
///
/// herdr-core sends a heartbeat every 15 s. A stalled network ends no
/// connection by itself (the SSH connection's [LinkLiveness] does, sooner),
/// so silence for [stallAfter] also counts as a lost link, after
/// [stallGrace] more: Android may freeze a paused app, and on thaw the
/// overdue deadline can fire before the heartbeat that came meanwhile is
/// read.
///
/// With [claudeSessions] and [codexSessions], the panes of Claude Code
/// and Codex agents get their sessions, which herdr-core does not know:
/// see [AgentSessions]. A session found or changed later marks the copy as
/// old.
class HcCache extends DebouncedCache {
  HcCache(
    this._client, {
    required super.onSnapshot,
    super.debounce = const Duration(milliseconds: 150),
    this.stallAfter = defaultStallAfter,
    this.stallGrace = const Duration(seconds: 2),
    AgentSessionLookup? claudeSessions,
    AgentSessionLookup? codexSessions,
    Duration sessionRefresh = const Duration(seconds: 15),
  }) {
    for (final (kind, lookup, name) in [
      (AgentKind.claude, claudeSessions, 'Claude Code'),
      (AgentKind.codex, codexSessions, 'Codex'),
    ]) {
      if (lookup == null) continue;
      _sessions[kind] = AgentSessions(
        lookup,
        name: name,
        onChange: markStale,
        refreshEvery: sessionRefresh,
      );
    }
  }

  /// How late a grace timer may fire before it counts as frozen meanwhile.
  static const _late = Duration(milliseconds: 250);

  /// Two heartbeats missed, and some slack.
  static const defaultStallAfter = Duration(seconds: 35);

  final HcClient _client;

  final Duration stallAfter;

  /// How long a deadline that ran out waits for a note before it counts.
  final Duration stallGrace;

  HcSubscription? _subscription;
  Timer? _stall;
  final _sessions = <AgentKind, AgentSessions>{};

  @override
  Future<void> start() async {
    final subscription = _subscription = await _client.subscribe();
    if (closed) {
      await subscription.close();
      return;
    }
    subscription.notes.listen(
      _onNote,
      onError: lose,
      onDone: () => lose(const HerdrConnectionClosedException('events')),
    );
    unawaited(
      _client.done.then(
        (_) => lose(const HerdrConnectionClosedException('requests')),
      ),
    );
    _watchStall();
    await syncExclusive();
  }

  void _onNote(String method) {
    _watchStall();
    if (method == 'heartbeat') return;
    markStale();
  }

  void _watchStall() {
    _stall?.cancel();
    if (closed) return;
    _stall = Timer(stallAfter, _waitGrace);
  }

  void _waitGrace() {
    final waited = Stopwatch()..start();
    _stall = Timer(stallGrace, () {
      // Later than set: frozen again meanwhile, so wait once more.
      if (waited.elapsed > stallGrace + _late) return _waitGrace();
      lose(HerdrTimeoutException('heartbeat', stallAfter));
    });
  }

  @override
  Future<void> sync() async {
    stale = false;
    // Both requests go out at once; an error of the second still reaches
    // the await below.
    final layoutRead = _client.layout()..ignore();
    final terminals = await _client.terminals();
    final layout = await layoutRead;
    if (closed) return;
    final pids = {for (final kind in _sessions.keys) kind: <int>{}};
    for (final a in terminals.map(agentPid).nonNulls) {
      pids[a.kind]?.add(a.pid);
    }
    pids.forEach((kind, wanted) => _sessions[kind]!.want(wanted));
    onSnapshot(
      hcSnapshot(
        _client.hello,
        terminals,
        layout,
        sessions: {
          for (final MapEntry(:key, :value) in _sessions.entries)
            key: value.known,
        },
      ),
    );
  }

  @override
  Future<void> close() async {
    await super.close();
    _stall?.cancel();
    for (final sessions in _sessions.values) {
      sessions.close();
    }
    await _subscription?.close();
  }
}
