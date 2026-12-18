/// herdr-core knows no session: `HcCache` looks it up by the terminal's
/// foreground pid, again every 15 s for `/clear`, `/new` and `/resume`: for
/// Claude Code in its `~/.claude/sessions/<pid>.json` (claude_sessions.dart);
/// for Codex by the thread locks and rollouts held open by the first process,
/// of that pid and those under it in breadth-first order, that holds a lock (an
/// npm install runs Codex under node), from `/proc/<pid>/fd` or `lsof`
/// (codex_sessions.dart). Codex keeps earlier threads open after `/new` and
/// `/resume` and opens one per subagent, so the most recently active thread
/// that is no subagent counts. By default Codex runs its threads in a shared
/// background server, which no pid ties to a terminal: only `codex --no-daemon`
/// (or `daemon_auto_start` off) holds them itself. OpenCode's session is not
/// looked up: its status reports name it while it runs (opencode_session.dart).
/// Without a session the pane shows its text.
library;

import 'dart:async';
import 'dart:collection';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../../ssh/ssh_exec.dart';
import '../../timing.dart';

/// Finds the session of an agent's process for each process in [pids] on
/// the remote host, by pid; a process without one is left out.
typedef AgentSessionLookup = Future<Map<int, String>> Function(List<int> pids);

/// An [AgentSessionLookup] that runs [command] for the pids on the remote
/// host, on its own bounded exec channel, and reads its output with
/// [parse]; [name] names the agent in the error of a failed command.
AgentSessionLookup sshAgentSessionLookup(
  SSHClient ssh,
  String name,
  String Function(List<int> pids) command,
  Map<int, String> Function(String output, Iterable<int> pids) parse, {
  Duration timeout = const Duration(seconds: 15),
}) => (pids) async {
  final (out, code) = await sshExec(ssh, command(pids), timeout);
  if (code != 0) {
    throw ExecFailed('$name session lookup', code ?? -1, out.trim());
  }
  return parse(out, pids);
};

/// The sessions of one kind of agent (see [AgentSessionLookup]) of one link
/// to the Herdr app, by the pid of the process in front of their terminal.
///
/// [want] names the pids to know. A pid is looked up when it first comes,
/// then again every [refreshEvery] while it stays wanted: `/clear`,
/// `/new` and `/resume` change the session in the same process, and
/// nothing tells of that. [onChange] runs when [known] changed by a lookup. A failed lookup
/// keeps what was known and tries again at the next refresh. A known
/// session goes only when two lookups in a row miss it: Claude Code
/// rewrites its session file in place, and a read between the truncate
/// and the write finds none.
class AgentSessions {
  AgentSessions(
    this._lookup, {
    required this.name,
    required this.onChange,
    this.refreshEvery = const Duration(seconds: 15),
  }) {
    _timer = Timer.periodic(refreshEvery, (_) => unawaited(_run(all: true)));
  }

  final AgentSessionLookup _lookup;

  /// The agent's name, for the log.
  final String name;
  final void Function() onChange;
  final Duration refreshEvery;

  late final Timer _timer;
  final _known = <int, String>{};
  var _wanted = <int>{};

  /// Pids looked up, or being looked up, since they became wanted.
  final _asked = <int>{};

  /// Pids whose known session the last lookup missed.
  final _missed = <int>{};
  var _busy = false;
  var _closed = false;

  /// The session of each wanted pid that has one.
  Map<int, String> get known => UnmodifiableMapView(_known);

  /// Sets the pids to know; drops the others, and looks up new ones.
  void want(Set<int> pids) {
    if (_closed) return;
    _wanted = {...pids};
    _known.removeWhere((pid, _) => !_wanted.contains(pid));
    _asked.removeWhere((pid) => !_wanted.contains(pid));
    _missed.removeWhere((pid) => !_wanted.contains(pid));
    if (_wanted.any((pid) => !_asked.contains(pid))) unawaited(_run());
  }

  /// Looks up the wanted pids not asked yet, or with [all] every wanted
  /// pid; then the pids that became wanted meanwhile. One lookup at a time:
  /// a refresh that comes during one waits for the next.
  Future<void> _run({bool all = false}) async {
    if (_busy || _closed) return;
    _busy = true;
    try {
      while (!_closed) {
        final pids = [
          for (final pid in _wanted)
            if (all || !_asked.contains(pid)) pid,
        ]..sort();
        all = false;
        if (pids.isEmpty) return;
        _asked.addAll(pids);
        final Map<int, String> found;
        try {
          found = await timed(
            '$name session lookup (${pids.length} pids)',
            () => _lookup(pids),
          );
        } catch (e) {
          debugPrint('shellherd: $name session lookup failed: $e');
          return;
        }
        if (_closed) return;
        var changed = false;
        for (final pid in pids) {
          if (!_wanted.contains(pid)) continue;
          final session = found[pid];
          if (session != null) _missed.remove(pid);
          if (_known[pid] == session) continue;
          if (session == null && _missed.add(pid)) continue;
          changed = true;
          if (session == null) {
            _known.remove(pid);
            _missed.remove(pid);
          } else {
            _known[pid] = session;
          }
        }
        if (changed) onChange();
      }
    } finally {
      _busy = false;
    }
  }

  void close() {
    _closed = true;
    _timer.cancel();
  }
}
