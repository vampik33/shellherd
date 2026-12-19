import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'api/hc_client.dart';
import 'agent_kind.dart';
import 'api/herdr_client.dart';
import 'hc_snapshot.dart';
import 'herdr_app.dart';

/// What a read of a pane gave.
class PaneText {
  const PaneText(this.text, {this.historyWaits = false});

  /// With escape sequences where the server keeps them.
  final String text;

  /// History was asked for, but only the screen came, because the program
  /// is busy: herdr-core reads a full-screen program's history by scrolling
  /// it, which it does not while the program works, is blocked or has an
  /// error. A read once it is idle can bring it.
  final bool historyWaits;
}

/// What a pane screen asks of the server: its text, and input to it.
///
/// Errors are [HerdrException]s; a pane that is gone is a
/// [HerdrApiException] with the code `pane_not_found`, a blocked agent one
/// with `agent_blocked`.
abstract interface class PaneApi {
  /// The text of [paneId]: the visible screen for [ReadSource.visible],
  /// else the screen with up to [lines] of history.
  Future<PaneText> read(
    String paneId, {
    required ReadSource source,
    int? lines,
  });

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

/// What the lists ask of the server: spaces and agents, made and ended.
/// Nothing moves the focus on the PC.
///
/// Errors are [HerdrException]s, and [HerdrAppException]s from the Herdr
/// app's window.
///
/// The Herdr app's spaces and tabs are in herdr-core's `herdr-app` document,
/// which only its window writes: change them with `herdr-app do` over an SSH
/// exec (lib/herdr/herdr_app.dart), never with `doc.set`. An agent starts
/// through herdr-core instead, in a terminal labeled with its space, which
/// every Herdr window that shows the space adopts as a tab: also one that
/// runs on another computer with this one as its machine, and none needs
/// to run ([HcSessionControl]). herdr's `agent.start`
/// answers before the agent runs, so a start follows the agent with
/// `agent.get` until it takes input or waits on a question (a folder-trust
/// one), and fails when it ends first. herdr starts an agent by its
/// kind ([AgentProgram.key]) with the args after its program; the
/// Herdr app runs an argv ([AgentProgram.run]). Each link has its table
/// of agents (agent_programs.dart). The Herdr app runs an agent in
/// the user's shell, which stays when the agent ends: a start there waits until herdr-core shows the agent,
/// and one that ended at once fails ([HcSessionControl]).
///
/// Pins are the Herdr app's `herdr.pinned` label, which every Herdr client
/// shares (its labels.md): written through herdr-core, as the window's
/// `terminal.pin` does, so they need no window. herdr has none.
abstract interface class SessionControl {
  /// False where spaces cannot be made or closed; an agent can still be
  /// started and closed.
  bool get canChangeSpaces;

  /// Makes a space named [name] (empty: the server names it) whose
  /// terminals start in [folder] (null: the server's choice), with
  /// [agent] running in it (null: none).
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentProgram? agent,
  });

  /// Closes [spaceId] and ends everything that runs in it.
  Future<void> closeSpace(String spaceId);

  /// Starts [agent] in a new tab of [spaceId].
  Future<void> startAgent(String spaceId, AgentProgram agent);

  /// Closes the pane of the agent in [paneId], which ends the agent.
  Future<void> closeAgent(String paneId);

  /// False where agents cannot be pinned.
  bool get canPin;

  /// Pins the agent in [paneId] first in the lists, or unpins it.
  Future<void> pinAgent(String paneId, {required bool pinned});
}

/// herdr's name for the [agent] started in [paneId]: herdr's kind of it
/// (`claude-`, `codex-`, `agy-`) and the pane id in the letters herdr takes
/// (a-z, 0-9, - and _, up to 32). Pane ids are unique among live panes, so
/// the name is free.
String herdrAgentName(String paneId, AgentProgram agent) {
  final name =
      '${agent.key}-${paneId.toLowerCase().replaceAll(RegExp('[^a-z0-9_-]'), '-')}';
  return name.length > 32 ? name.substring(0, 32) : name;
}

/// The argv herdr-core runs for [agent] ([AgentProgram.run]) in a Herdr app space:
/// the user's shell (`$SHELL`), with its login and interactive profiles,
/// runs the agent and stays when it ends, as the Herdr app starts one on
/// another machine (herdr-app remote_shell.rs `launch`, checked at
/// herdr-app 11ca88f). A shell other than these runs it under `sh`, then
/// takes over.
List<String> hcAgentArgv(AgentProgram agent) => [
  'sh',
  '-c',
  _hcLaunch,
  'sh',
  ...agent.run,
];

const _hcLaunch = r'''shell=${SHELL:-/bin/sh}
case "${shell##*/}" in
  fish) exec "$shell" -lic 'command $argv[2..]; exec $argv[1] -li' "$shell" "$@" ;;
  sh|bash|zsh|dash|ksh) exec "$shell" -lic '"$@"; exec "$0" -li' "$shell" "$@" ;;
  *) exec sh -c '"$@"; exec "${SHELL:-sh}" -i' sh "$@" ;;
esac''';

class HerdrSessionControl implements SessionControl {
  const HerdrSessionControl(
    this._client, {
    this.startDeadline = const Duration(seconds: 30),
    this.launchPoll = const Duration(milliseconds: 500),
    this.busyFor = const Duration(seconds: 5),
    this.busyPoll = const Duration(milliseconds: 250),
    this.launchGrace = const Duration(seconds: 5),
  });

  final HerdrClient _client;

  /// How long herdr gives a new agent to take input before it drops its
  /// name; one that waits on a question keeps it.
  final Duration startDeadline;

  /// How often [_untilStarted] asks herdr about a new agent, and for how
  /// long past [startDeadline]: herdr may take a moment to drop a name.
  final Duration launchPoll;
  final Duration launchGrace;

  /// Failed asks in a row after which [_untilStarted] stops asking.
  static const maxFailures = 3;

  /// How long a start is tried again while the new pane's shell is not at
  /// its prompt yet (`agent_pane_busy`), and how often.
  final Duration busyFor;
  final Duration busyPoll;

  @override
  bool get canChangeSpaces => true;

  @override
  Future<void> createSpace({
    required String name,
    String? folder,
    AgentProgram? agent,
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
  Future<void> startAgent(String spaceId, AgentProgram agent) async =>
      _startIn(await _client.tabCreate(spaceId), agent);

  @override
  Future<void> closeAgent(String paneId) => _client.paneClose(paneId);

  @override
  bool get canPin => false;

  @override
  Future<void> pinAgent(String paneId, {required bool pinned}) =>
      throw UnsupportedError('herdr has no pins');

  /// Starts [agent] in [pane], a new one, and returns once the agent takes
  /// input. herdr answers the start before the agent runs, so a program
  /// that is not installed would look started: [_untilStarted] follows it.
  ///
  /// One that waits at its start, for example to be told the folder is
  /// safe, runs and needs the user: that is no failure. Nor is a reply that
  /// was lost or could not be read, nor a failed start, if herdr lists an
  /// agent in the pane: it may have started, and closing its pane would end
  /// it. On a failure the pane goes, so no shell is left where the agent
  /// should be; with it goes a tab or a workspace that has no other pane.
  /// The error thrown is the start's.
  Future<void> _startIn(String pane, AgentProgram agent) async {
    final name = herdrAgentName(pane, agent);
    try {
      await _startAtPrompt(pane, name, agent);
    } on HerdrException catch (e) {
      // Any other answer of herdr's says that no agent started.
      final mayRun = switch (e) {
        HerdrApiException(:final code) => code == 'agent_not_ready',
        _ => true,
      };
      // A snapshot that fails leaves the start's error to tell.
      if (mayRun && (await _hasAgent(pane) ?? false)) return;
      await _closeQuietly(pane);
      rethrow;
    }
    final failed = await _untilStarted(name);
    // The start went through: a snapshot that fails leaves the pane, which
    // may hold an agent that took input late.
    if (failed == null || (await _hasAgent(pane) ?? true)) return;
    await _closeQuietly(pane);
    throw failed;
  }

  /// Starts the agent, again while the shell of the new pane is not at its
  /// prompt yet: herdr then refuses with `agent_pane_busy` and types
  /// nothing, so a second try cannot start a second agent.
  Future<void> _startAtPrompt(
    String pane,
    String name,
    AgentProgram agent,
  ) async {
    final waited = Stopwatch()..start();
    while (true) {
      try {
        return await _client.agentStart(
          pane,
          name: name,
          kind: agent.key,
          args: agent.run.sublist(1),
          ready: startDeadline,
        );
      } on HerdrApiException catch (e) {
        if (e.code != 'agent_pane_busy' || waited.elapsed >= busyFor) rethrow;
      }
      await Future<void>.delayed(busyPoll);
    }
  }

  /// Follows the agent named [name] after its start, as herdr 0.9.5 reports
  /// it: `launch_pending` until it takes input (`interactive_ready`) or
  /// waits on a question (`blocked`, still pending); the name dropped when
  /// it ends first or at the deadline. Null once it takes input or waits,
  /// and when herdr cannot be asked [maxFailures] times in a row or has not
  /// decided some time after its deadline: the agent may run. Else why it
  /// did not start.
  Future<HerdrApiException?> _untilStarted(String name) async {
    final waited = Stopwatch()..start();
    var failures = 0;
    while (true) {
      final AgentLaunch launch;
      try {
        launch = await _client.agentLaunch(name);
        failures = 0;
      } on HerdrException catch (e) {
        if (e case HerdrApiException(code: 'agent_not_found')) {
          return const HerdrApiException(
            'agent.start',
            'agent_start_failed',
            'the agent ended, or did not take input in time',
          );
        }
        if (++failures >= maxFailures) return null;
        await Future<void>.delayed(launchPoll);
        continue;
      }
      if (launch.ready || launch.status == 'blocked') return null;
      // herdr 0.9.5 drops the name instead; its CLI checks for this too.
      if (!launch.pending &&
          (launch.status == 'idle' || launch.status == 'done')) {
        return const HerdrApiException(
          'agent.start',
          'agent_start_failed',
          'the agent ended before it took input',
        );
      }
      if (waited.elapsed > startDeadline + launchGrace) return null;
      await Future<void>.delayed(launchPoll);
    }
  }

  /// `agent_not_ready` also comes for an agent that has quit to the shell.
  /// Null when the snapshot fails.
  Future<bool?> _hasAgent(String pane) async {
    try {
      return (await _client.snapshot()).agentIn(pane) != null;
    } on HerdrException {
      return null;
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
/// window's) they are not offered. An agent starts without the window:
/// herdr-core runs it in a terminal labeled `herdr.space=<space>` (and
/// `herdr.seen=0`, as the window's own starts), where the space's first
/// live terminal is now, the one the app names the space after, else in
/// the folder the space was made in ([hcStartFolder]), and only
/// in a space the layout or those terminals still have. A
/// Herdr window that shows the space adopts such a terminal as a new tab
/// (its SKILL.md; window.rs `reconcile`, `adopt_layout`), also a window on
/// another computer that has this one as a machine, where `herdr-app do`
/// here finds no window; until one does, the lists show it there as well
/// (`withAdopted`). The agent runs in the user's login shell, as the
/// window starts one on another machine ([hcAgentArgv]). An agent's pane closes when its
/// terminal ends. With the runner, the window ends it as on the PC: its
/// hidden sub-agents too, also those started to outlive it, but not one
/// with a pane or space of its own (herdr-app 0.1.21, which replies once
/// it has started the kill). Without a window, or when the window
/// did nothing, herdr-core ends it, and with it only the children that
/// end with their parent.
///
/// herdr-core answers `terminal.run`, and the window `space.new`, once the
/// terminal runs, not the agent: the agent runs in the user's shell, which
/// stays when the agent ends, so a program that is not installed leaves a
/// shell. So the agent's terminal, which the reply names, is read from herdr-core
/// until the agent runs ([hcAgentLaunch]). An agent that ended there is a
/// failure: herdr-core kills the shell left in its terminal (it has no
/// sub-agents for the window to end), and the Herdr app
/// removes its pane, if it adopted it, and with it a tab or space that has
/// no other pane (model.rs `remove_pane`, herdr-app 0.1.21). So a pane,
/// tab or program added to them meanwhile stays, which closing the tab or
/// space would end. The error has the terminal's lines that name the program, such as
/// `claude: command not found`, else its last lines. No verdict within
/// [startDeadline], [maxFailures] failed reads in a row, or a reply that
/// names no terminal (an older Herdr app) end the wait as a start.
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
    AgentProgram? agent,
  }) async {
    final reply = await _app('space.new', {
      if (name.isNotEmpty) 'name': name,
      'folder': ?folder,
      if (agent != null) 'argv': agent.run,
      'focus': false,
    });
    if (agent != null) await _follow(reply, agent);
  }

  @override
  Future<void> closeSpace(String spaceId) =>
      _app('space.close', {'id': spaceId, 'confirmed': true});

  @override
  Future<void> startAgent(String spaceId, AgentProgram agent) async {
    // As the lists show it now, with the spaces that live terminals bring
    // before a window adopts them: one closed since the user picked it
    // gets nothing, since its label would bring it back.
    // Both on the way at once; Future.wait rethrows the first error as it is.
    final layoutRead = _client.layout();
    final terminalsRead = _client.terminals();
    await Future.wait([layoutRead, terminalsRead]);
    final live = (await terminalsRead).where((t) => t.live);
    final space = withAdopted(
      await layoutRead,
      live,
    ).spaces.where((s) => s.id == spaceId).firstOrNull;
    if (space == null) {
      throw const HerdrAppException(
        'The space is no longer there.',
        nothingRan: true,
      );
    }
    final folder = hcStartFolder(space, live);
    final terminal = await _client.start(
      hcAgentArgv(agent),
      cwd: folder.isEmpty ? null : folder,
      labels: {HcTerminal.spaceLabel: spaceId, HcTerminal.seenLabel: '0'},
    );
    await _follow({'terminal': terminal}, agent);
  }

  @override
  Future<void> closeAgent(String paneId) async {
    if (_herdrApp case final app?) {
      try {
        await app('terminal.kill', {'terminal': paneId});
        return;
      } on HerdrAppException catch (e) {
        // Only when nothing ran: otherwise the window may be ending it,
        // and the error says so.
        if (!e.nothingRan) rethrow;
      }
    }
    await _client.kill(paneId);
  }

  @override
  bool get canPin => true;

  @override
  Future<void> pinAgent(String paneId, {required bool pinned}) =>
      _client.label(paneId, {HcTerminal.pinnedLabel: pinned ? '1' : ''});

  /// Waits for [agent] in the terminal that [reply] names. If it ended,
  /// kills that terminal, the shell left in it, and throws.
  Future<void> _follow(Map<String, Object?> reply, AgentProgram agent) async {
    if (reply['terminal'] case final String terminal) {
      final ended = await _ended(terminal, agent);
      if (ended == null) return;
      try {
        await _client.kill(terminal);
      } on HerdrException {
        // Gone already, or no link: the error to tell is the start's.
      }
      throw HerdrAppException(
        ended.isEmpty
            ? '${agent.label} ended at once.'
            : '${agent.label} ended at once:\n$ended',
      );
    }
  }

  /// Reads [terminal] until its agent runs. Returns null when it runs, or
  /// when no verdict came; else what the terminal says of [agent]'s program (see
  /// [_said]), which can be nothing.
  Future<String?> _ended(String terminal, AgentProgram agent) async {
    final waited = Stopwatch()..start();
    var failures = 0;
    while (true) {
      HcLaunch launch;
      try {
        launch = hcAgentLaunch(
          await _client.terminal(terminal),
          run: agent.run,
        );
        failures = 0;
      } on HerdrException catch (e) {
        // A gone terminal has ended; another failure says nothing.
        if (e is HerdrApiException && e.code == 'pane_not_found') {
          launch = HcLaunch.ended;
        } else {
          if (++failures >= maxFailures) return null;
          launch = HcLaunch.starting;
        }
      }
      switch (launch) {
        case HcLaunch.running:
          return null;
        case HcLaunch.ended:
          return _said(terminal, agent.program);
        case HcLaunch.starting:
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
      )).text.split('\n').where((l) => l.trim().isNotEmpty).toList();
    } on HerdrException {
      return '';
    }
    final naming = lines.where((l) => l.contains(program)).toList();
    final told = naming.isEmpty ? lines : naming;
    return told.sublist(max(0, told.length - 5)).join('\n');
  }
}

/// Where the launch of an agent in a terminal of the Herdr app stands.
enum HcLaunch { starting, running, ended }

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
/// only a status or the deadline tells. The agent's own argv [run] in
/// front is the agent whatever its shape, such as a `programs.json` entry
/// of `[python3, -i]` (its program found on PATH or by a path), and so is
/// the end of it, which a launcher such as `[env, python3, -i]` leaves in
/// front once it replaced itself.
HcLaunch hcAgentLaunch(HcTerminal t, {required List<String> run}) {
  if (!t.live) return HcLaunch.ended;
  if (t.status != null) return HcLaunch.running;
  if (_isRun(t.foregroundArgv, run)) return HcLaunch.running;
  return switch (t.foregroundArgv) {
    null || [] => HcLaunch.starting,
    [_, '-i' || '-li'] => HcLaunch.ended,
    [_, '-c' || '-ic' || '-lic', final String script, ...]
        when script.contains('exec') =>
      HcLaunch.starting,
    _ => HcLaunch.running,
  };
}

/// Whether [argv] is [run] as it was started, or the end of it: the same
/// args, and the same program by its last path segment.
bool _isRun(List<String>? argv, List<String> run) {
  if (argv == null || argv.isEmpty || argv.length > run.length) return false;
  final tail = run.sublist(run.length - argv.length);
  String name(String path) => path.split('/').last;
  return name(argv.first) == name(tail.first) &&
      listEquals(argv.sublist(1), tail.sublist(1));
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
  Future<PaneText> read(
    String paneId, {
    required ReadSource source,
    int? lines,
  }) async => PaneText(
    await _client.paneRead(
      paneId,
      source: source,
      format: ReadFormat.ansi,
      lines: lines,
    ),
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
  Future<PaneText> read(
    String paneId, {
    required ReadSource source,
    int? lines,
  }) async {
    final asked = source == ReadSource.visible ? 0 : lines ?? 0;
    final r = await _client.read(paneId, lines: asked);
    return PaneText(r.text, historyWaits: r.historyWaits);
  }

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

/// The folder an agent started in [space] runs in: where the space's first
/// live terminal of [live] is now, in layout order, as the Herdr app names
/// the space after it; else the folder the space was made in, which can be
/// another space's (the window makes a space in the focused pane's folder)
/// or one its terminals have since left. The window itself starts a new tab
/// where the focused pane of its shown tab is (window.rs `folder_for`,
/// herdr-app 0.1.21), which only that window knows. A folder deleted under
/// its shell is skipped: herdr-core 0.1.23 reports it as Linux names it,
/// with " (deleted)" after it, and fails a start there (`spawn_failed`).
String hcStartFolder(HcSpace space, Iterable<HcTerminal> live) {
  final cwds = {for (final t in live) t.address: t.cwd};
  for (final tab in space.tabs) {
    for (final address in tab.terminals) {
      if (cwds[address] case final cwd?
          when cwd.isNotEmpty && !cwd.endsWith(' (deleted)')) {
        return cwd;
      }
    }
  }
  return space.folder;
}
