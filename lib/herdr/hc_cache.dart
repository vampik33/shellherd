import 'dart:async';

import 'package:flutter/foundation.dart';

import 'agent_kind.dart';
import 'api/hc_client.dart';
import 'api/herdr_client.dart';
import 'hc_snapshot.dart';
import 'server_api.dart';
import 'transcript/agent_sessions.dart';
import 'transcript/opencode_session.dart';

/// Keeps a copy of the Herdr app's session current, over one link.
///
/// The terminals come with the subscription, and each event changes them
/// in place ([HcTerminalEvents]), so a change costs no request. The layout
/// is a document of the core, whose event carries no value: it is read at
/// the start, after a change of it, and after `missed`, which may have
/// hidden one. The subscription starts before that first read, so no
/// change falls between them. Changes that come close together give one
/// new snapshot, after [debounce].
///
/// herdr-core sends a heartbeat every 15 s. A stalled network ends no
/// connection by itself (the SSH connection's [LinkLiveness] does, sooner),
/// so silence for [stallAfter] also counts as a lost link. While [paused]
/// holds (the app is in the background, where Android may freeze it),
/// silence does not count; when it ends, the link gets a full
/// [stallAfter] again.
/// Once the first snapshot is available, a read that times out across a
/// pause is read again once the pause ends.
///
/// With [claudeSessions] and [codexSessions], the panes of Claude Code
/// and Codex agents get their sessions, which herdr-core does not know:
/// see [AgentSessions]. A session found or changed later marks the copy as
/// old.
/// The OpenCode session of each terminal of a herdr-core, by its address,
/// with the pid of the agent it is of (see [HcCache]).
typedef OpenCodeSessions = Map<String, ({int pid, String id})>;

class HcCache extends DebouncedCache {
  HcCache(
    this._client, {
    required super.onSnapshot,
    super.debounce = const Duration(milliseconds: 150),
    this.stallAfter = defaultStallAfter,
    this.paused,
    AgentSessionLookup? claudeSessions,
    AgentSessionLookup? codexSessions,
    Duration sessionRefresh = const Duration(seconds: 15),
    OpenCodeSessions? openCodeSessions,
  }) : _openCode = openCodeSessions ?? {} {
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
    paused?.addListener(_onPause);
  }

  /// Two heartbeats missed, and some slack.
  static const defaultStallAfter = Duration(seconds: 35);

  final HcClient _client;

  final Duration stallAfter;

  /// While true, silence does not lose the link: the screens' connector
  /// sets it while the app is in the background.
  final ValueListenable<bool>? paused;

  HcSubscription? _subscription;
  Timer? _stall;
  var _hasSnapshot = false;

  /// The terminals as the events tell them; set by [start].
  late HcTerminalEvents _terminals;

  /// The layout last read, and whether it needs a read.
  var _layout = const HcLayout([]);
  var _layoutStale = true;

  /// The pauses begun so far: a read that spans one may have been frozen.
  var _pauses = 0;

  /// A read timed out while paused: it comes again once the pause ends.
  var _readAgain = false;

  bool get _isPaused => paused?.value ?? false;
  final _sessions = <AgentKind, AgentSessions>{};

  /// The session of each OpenCode agent of this machine, by its
  /// terminal's address: the last one its status records named (see
  /// [openCodeSessionIn]), with the agent's pid. It goes with the agent:
  /// when the terminal ends, or runs another process. Kept by the link's
  /// opener, so that a cache after a reconnect knows an idle agent's.
  final OpenCodeSessions _openCode;

  @override
  Future<void> start() async {
    final subscription = _subscription = await _client.subscribe();
    if (closed) {
      await subscription.close();
      return;
    }
    _terminals = HcTerminalEvents(subscription.snapshot);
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

  void _onNote(HcNote note) {
    _watchStall();
    final HcChanged changed;
    try {
      changed = _terminals.apply(note);
    } on HerdrException catch (e) {
      lose(e);
      return;
    }
    if (changed.layout) _layoutStale = true;
    if (changed.terminals || changed.layout) markStale();
  }

  void _watchStall() {
    _stall?.cancel();
    if (closed || _isPaused) return;
    _stall = Timer(
      stallAfter,
      () => lose(HerdrTimeoutException('heartbeat', stallAfter)),
    );
  }

  void _onPause() {
    if (_isPaused) _pauses++;
    // Before start, which arms the first deadline itself.
    if (_subscription == null) return;
    _watchStall();
    if (!_isPaused && _readAgain) {
      _readAgain = false;
      markStale();
    }
  }

  @override
  Future<void> sync() async {
    stale = false;
    if (_layoutStale) {
      // Before the read: a change during it brings another.
      _layoutStale = false;
      final pauses = _pauses;
      final pausedBefore = _isPaused;
      try {
        _layout = await _client.layout();
      } on HerdrTimeoutException {
        _layoutStale = true;
        // Startup must either publish the first snapshot or fail: returning
        // here would let the connection present an unsynced link as live.
        if (!_hasSnapshot) rethrow;
        // Android may have frozen the app across the read, and on thaw
        // fired its deadline before taking the reply that came meanwhile:
        // no loss, the heartbeat judges the link. The read comes again
        // once resumed.
        if (!pausedBefore && pauses == _pauses && !_isPaused) rethrow;
        if (_isPaused) {
          _readAgain = true;
        } else {
          markStale();
        }
        return;
      }
    }
    if (closed) return;
    final terminals = _terminals.terminals();
    final pids = {for (final kind in _sessions.keys) kind: <int>{}};
    for (final a in terminals.map(agentPid).nonNulls) {
      pids[a.kind]?.add(a.pid);
    }
    pids.forEach((kind, wanted) => _sessions[kind]!.want(wanted));
    final openCode = {
      for (final t in terminals)
        if (agentPid(t) case (kind: AgentKind.opencode, :final pid))
          t.address: (pid: pid, keys: t.recordKeys),
    };
    _openCode.removeWhere(
      (address, known) => openCode[address]?.pid != known.pid,
    );
    openCode.forEach((address, t) {
      final id = openCodeSessionIn(t.keys, _openCode[address]?.id);
      if (id != null) _openCode[address] = (pid: t.pid, id: id);
    });
    onSnapshot(
      hcSnapshot(
        _client.hello,
        terminals,
        _layout,
        sessions: {
          for (final MapEntry(:key, :value) in _sessions.entries)
            key: value.known,
        },
        openCodeSessions: {
          for (final MapEntry(:key, :value) in _openCode.entries)
            key: value.id,
        },
      ),
    );
    _hasSnapshot = true;
  }

  @override
  Future<void> close() async {
    await super.close();
    paused?.removeListener(_onPause);
    _stall?.cancel();
    for (final sessions in _sessions.values) {
      sessions.close();
    }
    await _subscription?.close();
  }
}
