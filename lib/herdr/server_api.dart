import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'api/hc_client.dart';
import 'agent_kind.dart';
import 'api/herdr_client.dart';
import 'herdr_app.dart';

/// What a pane screen asks of the server: its text, and input to it.
///
/// Errors are [HerdrException]s; a pane that is gone is a
/// [HerdrApiException] with the code `pane_not_found`, a blocked agent one
/// with `agent_blocked`.
abstract interface class PaneApi {
  /// The text of [paneId]: the visible screen for [ReadSource.visible],
  /// else the screen with up to [lines] of history. With escape sequences
  /// where the server keeps them.
  Future<String> read(String paneId, {required ReadSource source, int? lines});

  /// Presses key names such as `esc`, `enter` or `ctrl+c`.
  Future<void> keys(String paneId, List<String> keys);

  /// Submits [text] with Enter: to the agent's prompt when [toAgent].
  Future<void> submit(String paneId, String text, {required bool toAgent});

  /// Tells the server that a person is looking at the agent of [paneId],
  /// so it stops being done on every client. Only while it is really on
  /// the screen, with the app in front.
  ///
  /// [acked] is the turn this view marked already: it is not marked again,
  /// so a "mark unread" from another client stays. [looking] is asked
  /// again right before the write: the pane can go while the server
  /// answers. [upTo] is the last turn whose text the screen shows: a later
  /// one stays done. Returns the turn marked, for the next call; null where
  /// the server has no turns.
  Future<int?> markSeen(
    String paneId, {
    int? acked,
    int? upTo,
    required bool Function() looking,
  });
}

/// What the lists ask of the server: spaces and Claude Code or Codex agents, made
/// and ended. Nothing moves the focus on the PC.
///
/// Errors are [HerdrException]s, and [HerdrAppException]s from the Herdr
/// app's window.
///
/// The Herdr app's spaces and tabs are in herdr-core's `herdr-app` document,
/// which only its window writes: change them with `herdr-app do` over an SSH
/// exec (lib/herdr/herdr_app.dart), never with `doc.set`. herdr's `agent.start`
/// fails with `agent_not_ready` for an agent blocked at its start (a
/// folder-trust question), but the agent runs. herdr starts an agent by its
/// kind (`claude`, `codex`) with args after its program; the Herdr app runs an
/// argv. Both come from `agentArgs`: Codex starts as `codex --no-daemon`, since
/// under its shared server herdr's Codex hook gives the session to the server's
/// pane, not the new one (herdr #4649), and in the Herdr app no pid leads to
/// it. The Herdr app runs an agent in the user's shell, which stays when
/// the agent ends: a start there waits until herdr-core shows the agent,
/// and one that ended at once fails ([HcSessionControl]).
abstract interface class SessionControl {
  /// False where spaces cannot be made or closed, nor agents started; an
  /// agent can still be closed.
  bool get canChangeSpaces;

  /// Makes a space named [name] (empty: the server names it) whose
  /// terminals start in [folder] (null: the server's choice), with
  /// [agent] running in it (null: none).
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentKind? agent,
  });

  /// Closes [spaceId] and ends everything that runs in it.
  Future<void> closeSpace(String spaceId);

  /// Starts [agent] in a new tab of [spaceId].
  Future<void> startAgent(String spaceId, AgentKind agent);

  /// Closes the pane of the agent in [paneId], which ends the agent.
  Future<void> closeAgent(String paneId);
}

/// herdr's name for the [agent] started in [paneId]: herdr's kind of it
/// (`claude-`, `codex-`) and the pane id in the letters herdr takes
/// (a-z, 0-9, - and _, up to 32). Pane ids are unique among live panes, so
/// the name is free.
String herdrAgentName(String paneId, AgentKind agent) {
  final name =
      '${agent.name}-${paneId.toLowerCase().replaceAll(RegExp('[^a-z0-9_-]'), '-')}';
  return name.length > 32 ? name.substring(0, 32) : name;
}

/// The args [agent] starts with, after its program: herdr starts the
/// program of its kind with them. Codex runs without its shared background
/// server: under it, herdr's hook would give the session to the server's
/// pane, not the new one, and in the Herdr app no terminal's pid would lead
/// to the session's files (`codex_sessions.dart`).
List<String> agentArgs(AgentKind agent) => switch (agent) {
  AgentKind.claude => const [],
  AgentKind.codex => const ['--no-daemon'],
};

/// The command the Herdr app runs for [agent]: its program, named as
/// herdr's kind, and [agentArgs].
List<String> agentArgv(AgentKind agent) => [agent.name, ...agentArgs(agent)];

class HerdrSessionControl implements SessionControl {
  const HerdrSessionControl(this._client);

  final HerdrClient _client;

  @override
  bool get canChangeSpaces => true;

  @override
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentKind? agent,
  }) async {
    final pane = await _client.workspaceCreate(
      label: name.isEmpty ? null : name,
      cwd: folder,
    );
    if (agent != null) await _startIn(pane, agent);
  }

  @override
  Future<void> closeSpace(String spaceId) => _client.workspaceClose(spaceId);

  @override
  Future<void> startAgent(String spaceId, AgentKind agent) async =>
      _startIn(await _client.tabCreate(spaceId), agent);

  @override
  Future<void> closeAgent(String paneId) => _client.paneClose(paneId);

  /// Starts [agent] in [pane], a new one at its shell prompt. One that
  /// waits at its start, for example to be told the folder is safe, runs
  /// and needs the user: that is no failure, if herdr still lists it. Nor
  /// is a reply that was lost or could not be read, if herdr lists the
  /// agent: it may have started, and closing its pane would end it. On a
  /// failure the pane goes, so no shell is left where the agent should be;
  /// with it goes a tab or a workspace that has no other pane. The error
  /// thrown is the start's.
  Future<void> _startIn(String pane, AgentKind agent) async {
    try {
      await _client.agentStart(
        pane,
        name: herdrAgentName(pane, agent),
        kind: agent.name,
        args: agentArgs(agent),
      );
    } on HerdrException catch (e) {
      // Any other answer of herdr's says that no agent started.
      final mayRun = switch (e) {
        HerdrApiException(:final code) => code == 'agent_not_ready',
        _ => true,
      };
      if (mayRun && await _hasAgent(pane)) return;
      await _closeQuietly(pane);
      rethrow;
    }
  }

  /// `agent_not_ready` also comes for an agent that has quit to the shell.
  /// False when the snapshot fails: the start's error is the one to tell.
  Future<bool> _hasAgent(String pane) async {
    try {
      return (await _client.snapshot()).agentIn(pane) != null;
    } on HerdrException {
      return false;
    }
  }

  /// The error that matters is the one before this.
  Future<void> _closeQuietly(String pane) async {
    try {
      await _client.paneClose(pane);
    } on HerdrException {
      // Already gone, or no link: nothing more to do.
    }
  }
}

/// The Herdr app keeps its spaces and tabs in a document of herdr-core
/// that it alone writes, so changes to them go through its window, over
/// [herdrApp]; without that runner (a host on another hc session than the
/// window's) they are not offered. An agent's pane closes when its
/// terminal ends, which herdr-core does alone.
///
/// The window answers `space.new` and `tab.new` once the terminal runs,
/// not the agent: it starts an agent in the user's shell, which stays when
/// the agent ends, so a program that is not installed leaves a shell. So
/// the agent's terminal, which the reply names, is read from herdr-core
/// until the agent runs ([hcAgentLaunch]). An agent that ended there is a
/// failure: the tab or space the call made closes through the window, and
/// the error has the terminal's lines that name the program, such as
/// `claude: command not found`, else its last lines. No verdict within [startDeadline], [maxFailures] failed reads
/// in a row, or a reply that names no terminal (an older Herdr app) end
/// the wait as a start.
class HcSessionControl implements SessionControl {
  const HcSessionControl(
    this._client, {
    this._herdrApp,
    this.startDeadline = const Duration(seconds: 30),
    this.startPoll = const Duration(milliseconds: 500),
  });

  final HcClient _client;
  final HerdrAppRunner? _herdrApp;

  /// How long to read the agent's terminal after its start.
  final Duration startDeadline;

  /// How often to read it.
  final Duration startPoll;

  /// Failed reads in a row that end the wait.
  static const maxFailures = 3;

  @override
  bool get canChangeSpaces => _herdrApp != null;

  HerdrAppRunner get _app =>
      _herdrApp ??
      (throw StateError('no Herdr app window for this host\'s hc session'));

  @override
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentKind? agent,
  }) async {
    final reply = await _app('space.new', {
      if (name.isNotEmpty) 'name': name,
      'folder': ?folder,
      if (agent != null) 'argv': agentArgv(agent),
      'focus': false,
    });
    if (agent != null) await _follow(reply, agent, 'space.close', 'space');
  }

  @override
  Future<void> closeSpace(String spaceId) =>
      _app('space.close', {'id': spaceId, 'confirmed': true});

  @override
  Future<void> startAgent(String spaceId, AgentKind agent) async {
    final reply = await _app('tab.new', {
      'space': spaceId,
      'argv': agentArgv(agent),
      'focus': false,
    });
    await _follow(reply, agent, 'tab.close', 'tab');
  }

  @override
  Future<void> closeAgent(String paneId) => _client.kill(paneId);

  /// Waits for [agent] in the terminal that [reply] names. If it ended,
  /// closes what the reply's [made] names with [close], and throws.
  Future<void> _follow(
    Map<String, Object?> reply,
    AgentKind agent,
    String close,
    String made,
  ) async {
    if (reply['terminal'] case final String terminal) {
      final ended = await _ended(terminal, agentArgv(agent).first);
      if (ended == null) return;
      if (reply[made] case final String id) {
        try {
          await _app(close, {'id': id, 'confirmed': true});
        } on HerdrAppException {
          // The error to tell is the start's.
        }
      }
      throw HerdrAppException(
        ended.isEmpty
            ? '${agent.label} ended at once.'
            : '${agent.label} ended at once:\n$ended',
      );
    }
  }

  /// Reads [terminal] until its agent runs. Returns null when it runs, or
  /// when no verdict came; else what the terminal says of [program] (see
  /// [_said]), which can be nothing.
  Future<String?> _ended(String terminal, String program) async {
    final waited = Stopwatch()..start();
    var failures = 0;
    while (true) {
      AgentLaunch launch;
      try {
        launch = hcAgentLaunch(await _client.terminal(terminal));
        failures = 0;
      } on HerdrApiException catch (e) {
        // A gone terminal has ended; another refusal says nothing.
        if (e.code == 'pane_not_found') {
          launch = AgentLaunch.ended;
        } else {
          if (++failures >= maxFailures) return null;
          launch = AgentLaunch.starting;
        }
      } on HerdrException {
        if (++failures >= maxFailures) return null;
        launch = AgentLaunch.starting;
      }
      switch (launch) {
        case AgentLaunch.running:
          return null;
        case AgentLaunch.ended:
          return _said(terminal, program);
        case AgentLaunch.starting:
          if (waited.elapsed >= startDeadline) return null;
          await Future<void>.delayed(startPoll);
      }
    }
  }

  /// The last five lines of [terminal] that name [program], such as
  /// `claude: command not found`; without one, its last five lines with
  /// text, as the Herdr app shows a launch that failed. The shell that
  /// stays can print more after the error (fish its greeting), so the
  /// last lines alone can miss it. Nothing when it cannot be read.
  Future<String> _said(String terminal, String program) async {
    final List<String> lines;
    try {
      lines = (await _client.read(
        terminal,
        lines: 20,
      )).split('\n').where((l) => l.trim().isNotEmpty).toList();
    } on HerdrException {
      return '';
    }
    final naming = lines.where((l) => l.contains(program)).toList();
    final told = naming.isEmpty ? lines : naming;
    return told.sublist(max(0, told.length - 5)).join('\n');
  }
}

/// Where the launch of an agent in a terminal of the Herdr app stands.
enum AgentLaunch { starting, running, ended }

/// Where the agent's launch in [t] stands, from herdr-core's view of it.
/// The Herdr app starts an agent in the user's shell as
/// `[sh, -ic, '"$@"; exec "$0" -i', sh, ...argv]` (`-lic` and `-li` where
/// it loads login profiles; fish and other shells, and another machine,
/// wrap it alike: window.rs `unix_agent_argv`, remote_shell.rs; checked
/// against herdr-app 0.1.21's source and hc 0.1.21). While that wrapper is
/// in front the agent is starting; a shell in front as `[<shell>, -i]` or
/// `[<shell>, -li]` is what the wrapper became once the agent ended, or
/// never ran. Anything else in front, or a status the program reported,
/// is the agent. Under fish, and in the plain `sh -c` the app runs for
/// other shells, the wrapper stays in front while the agent runs, so there
/// only a status or the deadline tells.
AgentLaunch hcAgentLaunch(HcTerminal t) {
  if (!t.live) return AgentLaunch.ended;
  if (t.status != null) return AgentLaunch.running;
  return switch (t.foregroundArgv) {
    null || [] => AgentLaunch.starting,
    [_, '-i' || '-li'] => AgentLaunch.ended,
    [_, '-c' || '-ic' || '-lic', final String script, ...]
        when script.contains('exec') =>
      AgentLaunch.starting,
    _ => AgentLaunch.running,
  };
}

/// Keeps a copy of the session current over one link.
abstract interface class SnapshotCache {
  /// Publishes the first snapshot. Throws a [HerdrException] if that
  /// fails; [close] still has to run.
  Future<void> start();

  /// Completes with the cause when the copy can no longer be kept current.
  Future<Object> get lost;

  /// Stops updates. Nothing is published after this.
  Future<void> close();
}

/// The read scheduling of a [SnapshotCache]: a change only marks the copy
/// [stale], and a whole read follows after [debounce]. Reads never overlap;
/// a change during a read leaves the copy stale, so that another read
/// follows.
abstract class DebouncedCache implements SnapshotCache {
  DebouncedCache({required this.onSnapshot, required this.debounce});

  /// Gets each new state, oldest first.
  final void Function(HerdrSnapshot) onSnapshot;

  /// How long to collect changes before the next read. It does not restart
  /// with each change, so busy agents cannot hold the update back.
  final Duration debounce;

  final _lost = Completer<Object>();
  Timer? _timer;
  var _syncing = false;
  var _closed = false;

  /// Set by a change; [sync] clears it before it reads.
  @protected
  var stale = false;

  @protected
  bool get closed => _closed;

  @override
  Future<Object> get lost => _lost.future;

  /// Reads the whole state and passes it to [onSnapshot], unless [closed].
  @protected
  Future<void> sync();

  @protected
  void markStale() {
    stale = true;
    schedule();
  }

  /// Runs [sync], with no other read at the same time.
  @protected
  Future<void> syncExclusive() async {
    _syncing = true;
    try {
      await sync();
    } finally {
      _syncing = false;
      if (stale) schedule();
    }
  }

  /// Reads after [debounce], unless a read is already due or running.
  @protected
  void schedule() {
    if (_closed || _syncing || _timer != null) return;
    _timer = Timer(debounce, _refresh);
  }

  Future<void> _refresh() async {
    _timer = null;
    try {
      await syncExclusive();
    } catch (e) {
      lose(e);
    }
  }

  @protected
  void lose(Object cause) {
    if (!_closed && !_lost.isCompleted) _lost.complete(cause);
  }

  @override
  @mustCallSuper
  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
  }
}

class HerdrPaneApi implements PaneApi {
  const HerdrPaneApi(this._client);

  final HerdrClient _client;

  @override
  Future<String> read(
    String paneId, {
    required ReadSource source,
    int? lines,
  }) => _client.paneRead(
    paneId,
    source: source,
    format: ReadFormat.ansi,
    lines: lines,
  );

  @override
  Future<void> keys(String paneId, List<String> keys) =>
      _client.paneSendKeys(paneId, keys);

  @override
  Future<void> submit(String paneId, String text, {required bool toAgent}) =>
      toAgent
      ? _client.agentPrompt(paneId, text)
      : _client.paneSendInput(paneId, text: text, keys: const ['enter']);

  /// herdr marks a pane seen only when its own client focuses it, which
  /// would move the focus on the PC.
  @override
  Future<int?> markSeen(
    String paneId, {
    int? acked,
    int? upTo,
    required bool Function() looking,
  }) async => null;
}

/// Panes of the Herdr app are terminals of herdr-core, the pane id their
/// address. herdr-core keeps no colours in what it reads, and pastes text
/// the same way for an agent and for a shell.
class HcPaneApi implements PaneApi {
  const HcPaneApi(this._client);

  final HcClient _client;

  @override
  Future<String> read(
    String paneId, {
    required ReadSource source,
    int? lines,
  }) => _client.read(
    paneId,
    lines: source == ReadSource.visible ? 0 : lines ?? 0,
  );

  @override
  Future<void> keys(String paneId, List<String> keys) =>
      _client.keys(paneId, keys);

  /// herdr-core pastes into whatever runs in front, so text for an agent
  /// that has quit to its shell would run as commands. The core drops the
  /// status when the program leaves; the check here asks it just before the
  /// send. It is not atomic: `terminal.send`'s `if` takes only idle or
  /// working, and a finished Claude Code says `done`.
  @override
  Future<void> submit(
    String paneId,
    String text, {
    required bool toAgent,
  }) async {
    if (toAgent && (await _client.terminal(paneId)).status == null) {
      throw const HerdrApiException(
        'terminal.send',
        'agent_not_ready',
        'no program reports a status',
      );
    }
    await _client.send(paneId, text);
  }

  /// Raises the `herdr.seen` label to the agent's turn, as the Herdr app
  /// does for the agent a person looks at; also when the label is missing,
  /// so that terminals started elsewhere join. Never lowers it: that is
  /// "mark unread" on another client.
  @override
  Future<int?> markSeen(
    String paneId, {
    int? acked,
    int? upTo,
    required bool Function() looking,
  }) async {
    final t = await _client.terminal(paneId);
    if (t.status == null) return acked;
    final turn = upTo == null ? t.turn : min(upTo, t.turn);
    final seen = t.seen;
    final marked = (seen != null && seen >= turn) ||
        (acked != null && acked >= turn);
    if (marked) return turn;
    if (!looking()) return acked;
    await _client.label(paneId, {HcTerminal.seenLabel: '$turn'});
    return turn;
  }
}
