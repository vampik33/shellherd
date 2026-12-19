import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../ssh/host.dart';
import '../../ui/confirm_dialog.dart';
import '../../ui/link_status.dart';
import '../../ui/palette.dart';
import '../agent_kind.dart';
import '../api/herdr_client.dart';
import '../herdr_app.dart';
import '../herdr_connection.dart';
import '../server_api.dart';
import '../snapshot_store.dart';
import 'chat_details.dart';
import 'earlier_row.dart';
import 'herdr_lists.dart';
import 'link_chip.dart';
import 'new_agent_dialog.dart';
import 'new_space_dialog.dart';
import 'pane_screen.dart';

/// From this width on, the herdr screen shows the sidebar and the pane side
/// by side.
const wideLayoutWidth = 840.0;

/// The herdr session of one PC: phone lists, or on a wide screen the
/// sidebar and the open pane side by side.
class HerdrScreen extends StatefulWidget {
  const HerdrScreen({
    super.key,
    required this.host,
    required this.createConnection,
    required this.onTerminal,
    this.openPane,
    this.onPaneShown,
    this.onDisconnect,
    this.chatDetails,
    this.snapshots,
  });

  final Host host;

  /// Called once. A route can build this widget again, for example when the
  /// screen turns, and that must not start a second connection.
  final HerdrConnection Function() createConnection;

  /// Opens a plain terminal on the PC.
  final VoidCallback onTerminal;

  /// A pane to open at once, for a tapped notification.
  final String? openPane;

  /// Gets each pane that comes on the screen or goes from it.
  final void Function(String paneId, bool shown)? onPaneShown;

  /// The user pressed Disconnect; the screen goes back to the host list.
  final VoidCallback? onDisconnect;

  /// See [PaneScreen.chatDetails].
  final ChatDetails? chatDetails;

  /// Where the lists of the last screen of [host] are saved, to show at
  /// once; null to save nothing.
  final SnapshotStore? snapshots;

  @override
  State<HerdrScreen> createState() => _HerdrScreenState();
}

class _HerdrScreenState extends State<HerdrScreen> {
  /// The last item of the bar is no tab: it opens the terminal on top.
  static const _terminalDestination = 2;

  late final HerdrConnection _link;
  SnapshotSaver? _saver;
  var _tab = 0;

  /// The open pane, in either layout.
  String? _pane;

  /// Keeps the pane screen, its text and what the user typed, when the
  /// layout changes. A new one for each pane.
  var _paneKey = GlobalKey();

  /// What the user typed in each pane, kept while another one is open.
  final _drafts = <String, PaneDraft>{};

  /// A change of spaces or agents is on its way; no other starts.
  var _busy = false;

  /// The agents the menus of the spaces offer: the ones the PC can start,
  /// every one where that is not known, none while the check runs.
  List<AgentProgram> _menuAgents = const [];

  /// Identifies the latest check of [_checkInstalled]: an older one that
  /// answers later changes nothing.
  var _installedRun = 0;

  @override
  void initState() {
    super.initState();
    _link = widget.createConnection();
    if (widget.snapshots case final store?) {
      _saver = SnapshotSaver(store, widget.host, _link);
    }
    _link.state.addListener(_onLinkState);
    _link.connect();
    _pane = widget.openPane;
  }

  /// A live link asks which agents the PC can start, for the menus.
  void _onLinkState() {
    if (_link.state.value is LinkLive) _checkInstalled();
  }

  /// Asks which agents the PC can start (the link keeps an answer for a
  /// minute) and offers them in the menus once it answers. Gives null
  /// where the link cannot tell (every agent); its answer is null when the
  /// check failed, so that no error reaches a dialog that listens later.
  Future<Set<AgentProgram>?>? _checkInstalled() {
    final run = ++_installedRun;
    final check = _link.installedAgents;
    if (check == null) {
      setState(() => _menuAgents = AgentProgram.values);
      return null;
    }
    void offer(List<AgentProgram> agents) {
      if (mounted && run == _installedRun) {
        setState(() => _menuAgents = agents);
      }
    }

    return check().then<Set<AgentProgram>?>(
      (found) {
        offer([
          for (final a in AgentProgram.values)
            if (found.contains(a)) a,
        ]);
        return found;
      },
      onError: (Object e) {
        // dartssh2's errors are no Exceptions; an Error is a bug.
        if (e is Error) throw e;
        offer(AgentProgram.values);
        return null;
      },
    );
  }

  @override
  void dispose() {
    for (final draft in _drafts.values) {
      draft.dispose();
    }
    _saver?.dispose();
    _link.state.removeListener(_onLinkState);
    _link.dispose();
    super.dispose();
  }

  String get _title => switch (widget.host.herdrSession) {
    final session? => '${widget.host.label} · $session',
    null => widget.host.label,
  };

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= wideLayoutWidth;
    final pane = _pane;
    return PopScope(
      // On a phone, back closes the open pane first.
      canPop: wide || pane == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closePane();
      },
      child: switch ((wide, pane)) {
        (false, final pane?) => _paneScreen(pane, wide: false),
        _ => ValueListenableBuilder(
          valueListenable: _link.state,
          builder: (context, state, _) => _scaffold(state, wide: wide),
        ),
      },
    );
  }

  /// The phone and the wide layout differ only in the body and in where
  /// the terminal opens.
  Widget _scaffold(LinkState state, {required bool wide}) => Scaffold(
    appBar: AppBar(
      title: Text(_title),
      actions: [
        if (wide)
          IconButton(
            tooltip: 'terminal',
            icon: const Icon(Icons.terminal),
            onPressed: widget.onTerminal,
          ),
        ...linkActions(
          context,
          herdrLinkChip(state),
          onDisconnect: widget.onDisconnect,
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          ?_banner(state),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: wide
                ? _sideBySide(state)
                : _withSnapshot(
                    state,
                    (s, {required saved, asOf}) =>
                        _lists(s, state, saved: saved, asOf: asOf),
                  ),
          ),
        ],
      ),
    ),
    bottomNavigationBar: wide ? null : _navigationBar(),
    floatingActionButton:
        !wide && _tab == 0 && _actions(state).newAgent != null
        ? FloatingActionButton(
            tooltip: 'new agent',
            onPressed: _newAgentInSpace,
            child: const Icon(Icons.add),
          )
        : null,
  );

  NavigationBar _navigationBar() => NavigationBar(
    selectedIndex: _tab,
    onDestinationSelected: (i) {
      if (i == _terminalDestination) {
        widget.onTerminal();
      } else {
        setState(() => _tab = i);
      }
    },
    destinations: const [
      NavigationDestination(
        icon: Icon(Icons.smart_toy_outlined),
        label: 'agents',
      ),
      NavigationDestination(
        icon: Icon(Icons.view_list_outlined),
        label: 'spaces',
      ),
      NavigationDestination(icon: Icon(Icons.terminal), label: 'terminal'),
    ],
  );

  /// The sidebar, and the open pane beside it.
  Widget _sideBySide(LinkState state) => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SizedBox(
        width: 320,
        child: ColoredBox(
          color: Graphite.chrome,
          child: _withSnapshot(
            state,
            (snapshot, {required saved, asOf}) => HerdrSidebar(
              snapshot,
              onOpen: saved ? _openNothing : _openPane,
              selected: _pane,
              actions: _actions(state),
              asOf: asOf,
            ),
          ),
        ),
      ),
      const VerticalDivider(width: 1),
      Expanded(
        child: switch (_pane) {
          final pane? => _paneScreen(pane, wide: true),
          null => const Center(child: Text('Pick a pane')),
        },
      ),
    ],
  );

  /// [build] with the last known snapshot, or one a screen before saved,
  /// dimmed and with the time it is as of while it may be out of date. A
  /// saved one shows only before the first sync, never live: the lists
  /// offer no actions then, and [build] gets [saved] to open no pane: a
  /// pane on the screen holds its alerts back.
  Widget _withSnapshot(
    LinkState state,
    Widget Function(
      HerdrSnapshot snapshot, {
      required bool saved,
      DateTime? asOf,
    })
    build,
  ) => ListenableBuilder(
    listenable: Listenable.merge([_link.snapshot, _link.saved]),
    builder: (context, _) {
      final live = _link.snapshot.value;
      final saved = _link.saved.value;
      final snapshot = live ?? saved?.snapshot;
      if (snapshot == null) {
        return switch (state) {
          LinkNoServer() || LinkFailed() => const SizedBox.shrink(),
          LinkOffline() ||
          LinkConnecting() ||
          LinkSyncing() ||
          LinkLive() ||
          LinkReconnecting() => const Center(
            child: CircularProgressIndicator(),
          ),
        };
      }
      final current = live != null && state is LinkLive;
      final asOf = current ? null : (live != null ? _link.snapshotAt : saved?.at);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (asOf != null) DimNote('As of ${_when(context, asOf)}'),
          Expanded(
            child: Opacity(
              opacity: current ? 1 : 0.5,
              child: build(snapshot, saved: live == null, asOf: asOf),
            ),
          ),
        ],
      );
    },
  );

  /// [time] as the user's locale writes it: the time of day, and the day
  /// too when it was not today.
  static String _when(BuildContext context, DateTime time) {
    final local = MaterialLocalizations.of(context);
    final now = DateTime.now();
    final clock = local.formatTimeOfDay(TimeOfDay.fromDateTime(time));
    return time.year == now.year &&
            time.month == now.month &&
            time.day == now.day
        ? clock
        : '${local.formatShortMonthDay(time)} $clock';
  }

  Widget _lists(
    HerdrSnapshot snapshot,
    LinkState state, {
    bool saved = false,
    DateTime? asOf,
  }) {
    final open = saved ? _openNothing : _openPane;
    return _tab == 0
        ? AgentsList(
            snapshot,
            onOpen: open,
            actions: _actions(state),
            asOf: asOf,
          )
        : SpacesList(snapshot, onOpen: open, actions: _actions(state));
  }

  static void _openNothing(String paneId) {}

  /// What the lists offer now: changes need the live link, one at a time.
  ListActions _actions(LinkState state) {
    final control = _link.control;
    if (_busy || state is! LinkLive || control == null) {
      return ListActions.none;
    }
    final spaces = control.canChangeSpaces;
    return ListActions(
      newSpace: spaces ? _newSpace : null,
      newAgent: _newAgent,
      closeSpace: spaces ? _closeSpace : null,
      closeAgent: (a) => _closeAgent(a.paneId, a.displayName),
      pinAgent: control.canPin ? _pinAgent : null,
      agents: _menuAgents,
    );
  }

  /// The menu can outlive its row: an agent that has quit, or another one
  /// in its pane by then, is not pinned, since the pin stays on the pane.
  Future<void> _pinAgent(Agent agent, bool pinned) async {
    final name = agent.displayName;
    final what = pinned ? 'pinned' : 'unpinned';
    if (_agentIn(agent.paneId) != _who(agent)) {
      _say('$name is no longer running there. Nothing was $what.');
      return;
    }
    await _change(
      (c) => c.pinAgent(agent.paneId, pinned: pinned),
      failed: '$name was not $what',
    );
  }

  Future<void> _newSpace() async {
    final space = await newSpaceDialog(
      context,
      installed: _checkInstalled(),
      pc: widget.host.label,
    );
    if (space == null) return;
    await _change(
      (c) => c.createSpace(
        name: space.name,
        folder: space.folder,
        agent: space.agent,
      ),
      failed: 'The space was not made',
    );
  }

  /// Asks for the agent, then for the space, and starts it there.
  Future<void> _newAgentInSpace() async {
    // The spaces as of each step: they can change while the user picks.
    List<Workspace> spaces() => _link.snapshot.value?.workspaces ?? const [];
    void noSpace() =>
        _say('No space to start an agent in. Make one under spaces.');
    if (spaces().isEmpty) return noSpace();
    final agent = await pickAgentDialog(
      context,
      installed: _checkInstalled(),
      pc: widget.host.label,
    );
    if (agent == null || !mounted) return;
    if (spaces().isEmpty) return noSpace();
    final space = await pickSpaceDialog(context, agent, spaces());
    if (space == null || !mounted) return;
    if (!spaces().any((w) => w.id == space.id)) {
      _say('${space.label} is gone. ${agent.label} did not start.');
      return;
    }
    await _newAgent(space, agent);
  }

  Future<void> _newAgent(Workspace space, AgentProgram agent) => _change(
    (c) => c.startAgent(space.id, agent),
    failed: '${agent.label} did not start in ${space.label}',
  );

  Future<void> _closeSpace(Workspace space) async {
    final yes = await confirmDialog(
      context,
      title: 'Close ${space.label}?',
      content: const Text(
        'Its tabs and panes close, and every program and agent in them ends.',
      ),
      action: 'Close space',
    );
    if (!yes) return;
    // Before the change: the snapshot after it has the pane no more.
    final open = _link.snapshot.value?.pane(_pane ?? '');
    final closed = await _change(
      (c) => c.closeSpace(space.id),
      failed: '${space.label} was not closed',
    );
    // The user can open another pane while it closes.
    if (closed &&
        mounted &&
        open != null &&
        _pane == open.id &&
        open.workspaceId == space.id) {
      _closePane();
    }
  }

  /// Also for the open pane's own button. The agent can quit while the
  /// dialog is open, and the pane run something else then: the server
  /// closes only by pane, so the pane closes only if the last snapshot
  /// still shows the agent the dialog was about.
  Future<void> _closeAgent(String paneId, String name) async {
    final agent = _agentIn(paneId);
    final yes = await confirmDialog(
      context,
      title: 'Close $name?',
      content: const Text('Its pane closes, and the agent in it ends.'),
      action: 'Close agent',
    );
    if (!yes) return;
    if (agent == null || _agentIn(paneId) != agent) {
      _say('$name is no longer running there. Nothing was closed.');
      return;
    }
    final closed = await _change(
      (c) => c.closeAgent(paneId),
      failed: '$name was not closed',
    );
    if (closed && mounted && _pane == paneId) _closePane();
  }

  /// Which agent runs in [paneId] by the last snapshot; null for none.
  /// [Agent] has no ==: these fields tell one apart.
  (String?, String?, String?)? _agentIn(String paneId) =>
      switch (_link.snapshot.value?.agentIn(paneId)) {
        final a? => _who(a),
        null => null,
      };

  static (String?, String?, String?) _who(Agent a) =>
      (a.name, a.agent, a.displayAgent);

  /// Runs [change] over the live link and says why it [failed], if it
  /// did. True if it worked.
  Future<bool> _change(
    Future<void> Function(SessionControl control) change, {
    required String failed,
  }) async {
    final control = _link.control;
    if (_busy) {
      _say('$failed: another change is on its way.');
      return false;
    }
    if (control == null) {
      _say('$failed: no link to ${widget.host.label}.');
      return false;
    }
    setState(() => _busy = true);
    try {
      await change(control);
      return true;
    } catch (e) {
      // dartssh2's errors are no Exceptions; an Error is a bug.
      if (e is Error) rethrow;
      _say('$failed: ${_why(e)}');
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _why(Object e) => switch (e) {
    HerdrAppException(:final message) => message,
    HerdrApiException(:final message, :final code) =>
      message.isEmpty ? code : message,
    HerdrTimeoutException() || HerdrConnectionClosedException() =>
      'no answer from ${widget.host.herdrKind.label}. It may have happened '
          'anyway.',
    _ => '$e',
  };

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Widget _paneScreen(String paneId, {required bool wide}) => PaneScreen(
    key: _paneKey,
    draft: _drafts.putIfAbsent(paneId, PaneDraft.new),
    connection: _link,
    paneId: paneId,
    onShown: (shown) => widget.onPaneShown?.call(paneId, shown),
    onClose: wide ? null : _closePane,
    showLink: !wide,
    onDisconnect: widget.onDisconnect,
    server: widget.host.herdrKind.label,
    pc: widget.host.label,
    exactFirst: widget.host.herdrKind == HerdrKind.herdr,
    chatDetails: widget.chatDetails,
    onCloseAgent: _closeAgent,
    busy: _busy,
  );

  void _openPane(String paneId) {
    if (paneId == _pane) return;
    setState(() {
      _pane = paneId;
      _paneKey = GlobalKey();
    });
  }

  void _closePane() => setState(() => _pane = null);

  Widget? _banner(LinkState state) {
    return switch (state) {
      LinkOffline() || LinkConnecting() || LinkSyncing() || LinkLive() => null,
      LinkReconnecting(:final cause, retryAt: null) => StatusBanner(
        'No link. Retrying…',
        detail: '$cause',
      ),
      LinkReconnecting(:final cause, :final retryAt?) => _RetryBanner(
        key: ValueKey(retryAt),
        cause: cause,
        retryAt: retryAt,
        onNow: _link.connect,
      ),
      LinkNoServer() || LinkFailed() => linkStoppedBanner(
        state,
        server: widget.host.herdrKind.label,
        pc: widget.host.label,
        retry: _link.connect,
      ),
    };
  }
}

/// Counts down to the next attempt.
class _RetryBanner extends StatefulWidget {
  const _RetryBanner({
    super.key,
    required this.cause,
    required this.retryAt,
    required this.onNow,
  });

  final Object cause;
  final DateTime retryAt;
  final VoidCallback onNow;

  @override
  State<_RetryBanner> createState() => _RetryBannerState();
}

class _RetryBannerState extends State<_RetryBanner> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ms = widget.retryAt.difference(DateTime.now()).inMilliseconds;
    return StatusBanner(
      'No link. Retrying in ${max(0, (ms / 1000).ceil())} s.',
      detail: '${widget.cause}',
      action: ('Now', widget.onNow),
    );
  }
}
