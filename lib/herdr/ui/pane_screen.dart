import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../terminal/key_bar.dart';
import '../../ui/link_status.dart';
import '../../ui/palette.dart';
import '../agent_kind.dart';
import '../api/herdr_client.dart';
import '../earlier_load.dart';
import '../herdr_connection.dart';
import '../pane_history.dart';
import '../pane_poller.dart';
import '../pane_stream.dart';
import '../seen_marker.dart';
import '../server_api.dart';
import '../transcript/slash_commands.dart';
import '../transcript/opencode_session.dart';
import '../transcript/transcript_stream.dart';
import 'ansi_text.dart';
import 'chat_details.dart';
import 'chat_view.dart';
import 'earlier_row.dart';
import 'herdr_lists.dart';
import 'link_chip.dart';
import 'slash_menu.dart';

const _paneStyle = TextStyle(fontFamily: monoFont, fontSize: 13, height: 1.3);

const _paneKeys = [
  ('esc', 'esc'),
  ('ctrl+c', 'ctrl+c'),
  ('tab', 'tab'),
  ('shift+tab', 'shift+tab'),
  ('↑', 'up'),
  ('↓', 'down'),
  ('←', 'left'),
  ('→', 'right'),
  ('enter', 'enter'),
];

/// The answers to the numbered question of a blocked agent.
const _answerKeys = [('1', '1'), ('2', '2'), ('3', '3'), ('esc', 'esc')];

/// What the user typed in a pane, kept by the screen below while the pane
/// is closed. A send that lands after the pane closed clears it, unless it
/// is [disposed].
class PaneDraft extends TextEditingController {
  PaneDraft({super.text});

  /// A send of this draft is on its way, from this view of the pane or an
  /// earlier one: no other starts until it ends.
  bool get sending => _sending;
  var _sending = false;
  set sending(bool value) {
    if (value == _sending) return;
    _sending = value;
    notifyListeners();
  }

  /// How a send of this draft failed after the view that sent it closed:
  /// the next view of the pane shows it.
  (String, String?)? get failure => _failure;
  (String, String?)? _failure;
  set failure((String, String?)? value) {
    if (value == _failure) return;
    _failure = value;
    notifyListeners();
  }

  bool get disposed => _disposed;
  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// One pane of the herdr session: its text, and input to it.
class PaneScreen extends StatefulWidget {
  const PaneScreen({
    super.key,
    required this.connection,
    required this.paneId,
    this.onShown,
    this.onClose,
    this.showLink = true,
    this.onDisconnect,
    this.draft,
    this.server = 'herdr',
    this.pc = 'the PC',
    this.exactFirst = false,
    this.chatDetails,
    this.onCloseAgent,
    this.busy = false,
  });

  /// Owned by the screen below this one.
  final HerdrConnection connection;
  final String paneId;

  /// True while the pane is on the screen, false when the app hides, a
  /// screen covers it or it goes.
  final void Function(bool shown)? onShown;

  /// The back arrow. The pane is no route of its own: it stands in the
  /// herdr screen.
  final VoidCallback? onClose;

  /// The chip of the link, the Disconnect button and why a link stopped;
  /// off where the herdr screen shows them already.
  final bool showLink;

  /// The user pressed Disconnect; the screen goes back to the host list.
  final VoidCallback? onDisconnect;

  /// The text being typed, when the screen below keeps it while the pane
  /// is closed. A send that herdr took empties it, also after the pane
  /// closed.
  final PaneDraft? draft;

  /// The server's name in messages: herdr, or the Herdr app.
  final String server;

  /// The PC's name in messages.
  final String pc;

  /// Opens a pane without an agent session on the exact screen
  /// instead of the text view: where the server streams it, that view is
  /// live. The pane of a session opens on its chat.
  final bool exactFirst;

  /// Whether the chat shows thinking and tool calls; the app's saved
  /// choice. Without it, the screen keeps its own, hidden at first.
  final ChatDetails? chatDetails;

  /// Closes the pane of the agent in it, by its id and name; a button for
  /// it shows while an agent runs there and the link is live.
  final void Function(String paneId, String name)? onCloseAgent;

  /// A change of spaces or agents is on its way: the button to close the
  /// agent waits.
  final bool busy;

  @override
  State<PaneScreen> createState() => _PaneScreenState();
}

class _PaneScreenState extends State<PaneScreen> {
  late final PanePoller _poller;
  late final PaneStream _stream;
  late final TranscriptStream _transcript;
  late final OpenCodeStream _openCode;
  late final PaneSender _sender;
  late final AppLifecycleListener _lifecycle;
  late final Listenable _changes;
  late final _composer = widget.draft ?? PaneDraft();
  final _composerFocus = FocusNode();

  /// The agent's slash commands and skills on the host, for the menu.
  final _slash = SlashCommands();

  /// The app is in front, and no other screen covers the pane.
  var _appShown = true;
  ValueListenable<TickerModeData>? _uncovered;

  /// The route the pane is on, and its animation: a route that closes
  /// takes the pane off the screen as its close starts.
  ModalRoute<Object?>? _modalRoute;
  Animation<double>? _route;
  var _shown = true;

  /// The poller reads: the pane is shown and the stream does not draw it.
  var _polling = true;

  /// Message and detail of the last input that failed.
  (String, String?)? _failure;

  late final SeenMarker _seen;

  /// The chat or the exact screen is on the screen and current, for
  /// [_seen].
  final _current = ValueNotifier(false);

  late final _details = widget.chatDetails ?? ChatDetails();

  @override
  void initState() {
    super.initState();
    PaneApi? api() => widget.connection.api;
    _poller = PanePoller(api, widget.paneId);
    _sender = PaneSender(api, widget.paneId, onSent: _poller.kick);
    _lifecycle = AppLifecycleListener(
      onHide: () => _setAppShown(false),
      onShow: () => _setAppShown(true),
    );
    widget.onShown?.call(true);
    final link = Listenable.merge([
      widget.connection.state,
      widget.connection.snapshot,
    ]);
    // Before the seen marker: on the snapshot where its agent stops, the
    // OpenCode chat stops being current before the marker reads [_current].
    _openCode = OpenCodeStream(
      () => widget.connection.openCode,
      () => _openCodeSession,
      () => _pane?.status,
      changes: link,
    );
    _seen = SeenMarker(
      widget.connection,
      widget.paneId,
      _poller,
      current: _current,
    );
    _stream = PaneStream(
      () => widget.connection.screens,
      widget.paneId,
      _paneSize,
      changes: link,
    );
    _transcript = TranscriptStream(
      () => widget.connection.transcripts,
      () => _fileSession,
      changes: link,
      ranges: () => widget.connection.transcriptRanges,
      tails: () => widget.connection.transcriptTails,
    );
    _changes = Listenable.merge([
      link,
      _poller.view,
      _stream.view,
      _stream.unavailable,
      _stream.live,
      _transcript.view,
      _transcript.unavailable,
      _transcript.live,
      _openCode.view,
      _openCode.unavailable,
      _openCode.live,
      _details,
    ])..addListener(_applySource);
    widget.connection.state.addListener(_clearNoLinkFailure);
    _failure = _composer.failure;
    _composer.failure = null;
    _composer.addListener(_takeDraftFailure);
    _changes.addListener(_wantSlashCommands);
    _composer.addListener(_wantSlashCommands);
    // A read that ends can be for a directory the pane has left.
    _slash.addListener(_wantSlashCommands);
    // A draft can start with a slash.
    _wantSlashCommands();
    // Before the first read: with a stream, the poller does not read.
    _applySource();
    _poller.start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A screen pushed on top, such as the terminal from a wide herdr
    // screen, turns the tickers of this one off.
    final uncovered = TickerMode.getValuesNotifier(context);
    _modalRoute = ModalRoute.of(context);
    final route = _modalRoute?.animation;
    if (uncovered == _uncovered && route == _route) return;
    _uncovered?.removeListener(_followShown);
    _uncovered = uncovered..addListener(_followShown);
    _route?.removeStatusListener(_followRoute);
    _route = route?..addStatusListener(_followRoute);
    _followShown();
  }

  void _followRoute(AnimationStatus _) => _followShown();

  void _setAppShown(bool shown) {
    _appShown = shown;
    _followShown();
  }

  /// Polls and tells [PaneScreen.onShown] only while the pane can be seen.
  void _followShown() {
    // A popped route is no longer active; a predictive back gesture that
    // commits restarts its close from the end, which passes "completed".
    final closing =
        !(_modalRoute?.isActive ?? true) ||
        switch (_route?.status) {
          AnimationStatus.reverse || AnimationStatus.dismissed => true,
          _ => false,
        };
    final shown = _appShown && (_uncovered?.value.enabled ?? true) && !closing;
    if (shown == _shown) return;
    _shown = shown;
    _applySource();
    widget.onShown?.call(shown);
    _seen.shown = shown;
  }

  /// The exact screen comes from the stream while an observer can run. It
  /// keeps its last text only while the link is down; a live link that
  /// cannot observe, for example without the pane size, reads the pane.
  bool get _streaming =>
      _exact &&
      (_stream.canObserve ||
          (!_stream.unavailable.value &&
              widget.connection.state.value is! LinkLive &&
              _stream.view.value.text != null));

  PaneSize? _paneSize() =>
      widget.connection.snapshot.value?.paneSizes[widget.paneId];

  Pane? get _pane => widget.connection.snapshot.value?.pane(widget.paneId);

  /// The session of the pane whose transcript the chat shows.
  TranscriptSession? get _session => _pane?.agentSession?.transcript;

  /// [_session] when its chat comes from OpenCode's API, else null.
  TranscriptSession? get _openCodeSession => switch (_session) {
    final s? when s.kind == AgentKind.opencode => s,
    _ => null,
  };

  /// [_session] when its chat comes from a transcript file, else null.
  TranscriptSession? get _fileSession => switch (_session) {
    final s? when s.kind != AgentKind.opencode => s,
    _ => null,
  };

  /// What the chat of [_session] reads from.
  ChatFeed get _chatFeed =>
      _openCodeSession != null ? _openCode : _transcript;

  /// Claude Code, Codex or OpenCode, when it runs in the pane. Null for
  /// any other agent, or none.
  AgentKind? get _chatAgent => _session?.kind ?? AgentKind.of(_pane?.agent);

  /// Reads the host's slash commands while the menu shows, when they are
  /// not current. A terminal of another machine the Herdr app connects to
  /// (`machine/t7`) has its commands there: it gets only the built-ins.
  void _wantSlashCommands() {
    final agent = _chatAgent;
    if (agent == null || menuQuery(_composer.text, agent) == null) return;
    if (widget.paneId.contains('/')) return;
    _slash.want(widget.connection.slashCommands, agent, _pane?.cwd);
  }

  /// Puts [command] in the composer, ready for its arguments.
  void _pickSlashCommand(SlashCommand command) =>
      _setComposer('${command.typed} ');

  /// Puts [text] in the composer with the cursor after it. Not
  /// `_composer.text`, which drops the cursor: a field that has focus
  /// already would type before the text.
  void _setComposer(String text) {
    _composer.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _composerFocus.requestFocus();
  }

  /// The pane has a transcript the chat can show: one of a session that
  /// the snapshot names, whose read did not fail.
  bool get _chatAvailable => _session != null && !_chatFeed.unavailable.value;

  /// The chat shows in place of the text view while a read can run. It
  /// keeps its messages only while the link is down.
  bool get _chatting =>
      !_exact &&
      _chatAvailable &&
      (_chatFeed.canRead ||
          (widget.connection.state.value is! LinkLive &&
              _chatFeed.view.value.items != null));

  /// The chat is on the screen: it runs and has a message, or loads. Until
  /// the first message, for example before the agent wrote its
  /// transcript, the pane shows its text; so it does while the agent is
  /// blocked, as only the pane shows the question it asks.
  bool get _chatShown {
    if (!_chatting || _pane?.status == AgentStatus.blocked) return false;
    final view = _chatFeed.view.value;
    final items = view.items;
    return items == null || items.isNotEmpty || view.startsCut;
  }

  /// What shows the pane now. The banner and the content read only its
  /// view.
  _Feed get _feed => _streaming
      ? _Feed.stream
      : _chatShown
      ? _Feed.chat
      : _Feed.reads;

  /// Runs the stream, the transcript read or the poller, whichever shows
  /// the pane, and only while it is shown. The poller rests while the chat
  /// shows: a current chat is what [SeenMarker] waits for then.
  void _applySource() {
    if (_poller.source != _readSource) _poller.source = _readSource;
    final feed = _feed;
    _stream.running = _shown && feed == _Feed.stream;
    final chat = _chatFeed;
    _transcript.running = _shown && _chatting && chat == _transcript;
    _openCode.running = _shown && _chatting && chat == _openCode;
    _current.value =
        (feed == _Feed.chat && chat.live.value) ||
        (feed == _Feed.stream && _stream.live.value);
    final polling = _shown && feed == _Feed.reads;
    if (polling == _polling) return;
    _polling = polling;
    polling ? _poller.resume() : _poller.pause();
  }

  /// Once the link is up, "Nothing was sent" for want of it is old news.
  void _clearNoLinkFailure() {
    if (widget.connection.state.value is LinkLive &&
        _failure?.$1 == _noLinkFailure) {
      setState(() => _failure = null);
    }
  }

  String get _noLinkFailure => 'No link to ${widget.server}. Nothing was sent.';

  @override
  void dispose() {
    _changes.removeListener(_applySource);
    _changes.removeListener(_wantSlashCommands);
    _composer.removeListener(_wantSlashCommands);
    _composer.removeListener(_takeDraftFailure);
    _slash.removeListener(_wantSlashCommands);
    _slash.dispose();
    _composerFocus.dispose();
    widget.connection.state.removeListener(_clearNoLinkFailure);
    _uncovered?.removeListener(_followShown);
    _route?.removeStatusListener(_followRoute);
    _lifecycle.dispose();
    _seen.dispose();
    _current.dispose();
    if (widget.chatDetails == null) _details.dispose();
    if (_shown) widget.onShown?.call(false);
    _sender.cancel();
    _poller.dispose();
    _stream.dispose();
    _transcript.dispose();
    _openCode.dispose();
    if (widget.draft == null) _composer.dispose();
    super.dispose();
  }

  /// The user's own choice of the exact screen or not; null until they
  /// toggle.
  bool? _exactChosen;

  /// The exact screen, else the chat or the text view: the user's choice,
  /// else the exact screen when [PaneScreen.exactFirst] and the pane has no
  /// session with a transcript. The snapshot can name the session only
  /// after the pane opened, for example from a notification.
  bool get _exact => _exactChosen ?? (widget.exactFirst && _session == null);

  ReadSource get _readSource =>
      _exact ? ReadSource.visible : ReadSource.recentUnwrapped;

  void _toggleExact() => setState(() {
    _exactChosen = !_exact;
    _applySource();
  });

  /// Shows [failure], or leaves it with the draft for the next view of the
  /// pane when this one has closed.
  void _fail((String, String?) failure) {
    if (mounted) {
      setState(() => _failure = failure);
    } else if (!_composer.disposed) {
      _composer.failure = failure;
    }
  }

  /// A send from an earlier view of the pane failed after that view
  /// closed.
  void _takeDraftFailure() {
    final failure = _composer.failure;
    if (failure == null) return;
    _composer.failure = null;
    setState(() => _failure = failure);
  }

  /// Runs [send] and reports its failure. True if it worked.
  Future<bool> _guarded(Future<void> Function() send) async {
    try {
      await send();
      if (mounted) setState(() => _failure = null);
      return true;
    } on PaneInputNotSent catch (e) {
      if (e.noLink) _fail((_noLinkFailure, null));
      if (e.paneChanged) {
        _fail((
          'This pane changed before your text went out. Nothing was sent.',
          null,
        ));
      }
    } on HerdrException catch (e) {
      _fail(_sendFailure(e));
    }
    return false;
  }

  (String, String?) _sendFailure(HerdrException e) => switch (e) {
    HerdrApiException(code: 'agent_blocked') => (
      'The agent is waiting for an answer. Your text was not sent.',
      null,
    ),
    // herdr knows of an agent here, but it does not run in front now, for
    // example after it quit to the shell.
    HerdrApiException(code: 'agent_not_ready') => (
      'The agent is not running in this pane now. Your text was not sent.',
      null,
    ),
    // herdr-core refused it for now (a kept terminal starting its program
    // again), or did it but could not save that it did: its hint says
    // which.
    HerdrApiException(code: 'unavailable') => (
      'The terminal may have taken your input anyway. Check it before you '
          'send it again.',
      '$e',
    ),
    HerdrTimeoutException() || HerdrConnectionClosedException() => (
      'No answer from ${widget.server}. The input may have arrived anyway.',
      '$e',
    ),
    _ => ('${widget.server} did not take the input.', '$e'),
  };

  void _sendKey(String key) => unawaited(_guarded(() => _sender.keys([key])));

  Future<void> _submit(Pane? pane) async {
    final text = _composer.text;
    if (_composer.sending || text.trim().isEmpty) return;
    _composer.sending = true;
    try {
      final toAgent = pane?.agent != null;
      final sent = await _guarded(
        () => _sender.prompt(
          _sendable(text),
          toAgent: toAgent,
          // Input before this one can take a while: the pane may have
          // closed, or an agent started or quit in it, since.
          unchanged: () => switch (_pane) {
            final now? => (now.agent != null) == toAgent,
            null => false,
          },
        ),
      );
      // The user may have typed on while it was on its way. The draft of
      // the screen below outlives this one: the text it sent must not wait
      // there for the next visit.
      if (!_composer.disposed && sent && _composer.text == text) {
        _composer.clear();
      }
    } finally {
      if (!_composer.disposed) _composer.sending = false;
    }
  }

  /// [text] as it goes to the agent. OpenCode runs one of its own commands
  /// typed alone, such as `/review`, only with a space after it: without,
  /// its prompt's list of commands takes the Enter and only completes it.
  String _sendable(String text) {
    if (_chatAgent != AgentKind.opencode) return text;
    final name = _bareCommand.firstMatch(text)?[1];
    if (name == null) return text;
    final found = _slash.foundFor(AgentKind.opencode, _pane?.cwd);
    return found.any((c) => c.name == name) ? '$text ' : text;
  }

  /// A command's name typed alone after its slash.
  static final _bareCommand = RegExp(r'^/(\S+)$');

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _changes,
    builder: (context, _) {
      final snapshot = widget.connection.snapshot.value;
      final state = widget.connection.state.value;
      final feed = _feed;
      // The chat has no pane text: the poller rests under it, and what it
      // read last is old. A read still on its way when the chat came can
      // find the pane closed: that shows, its errors do not.
      final view = switch (feed) {
        _Feed.stream => _stream.view.value,
        _Feed.chat => PaneView(gone: _poller.view.value.gone),
        _Feed.reads => _poller.view.value,
      };
      final pane = snapshot?.pane(widget.paneId);
      // Where the toggle goes.
      final toggle = !_exact
          ? ('Exact screen', Icons.fit_screen_outlined)
          : _chatAvailable
          ? ('Chat', Icons.chat_bubble_outline)
          : ('Text view', Icons.notes);
      return Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          leading: switch (widget.onClose) {
            final close? => BackButton(onPressed: close),
            null => null,
          },
          title: _Header(paneId: widget.paneId, pane: pane, snapshot: snapshot),
          actions: [
            if (_exact) _feedIcon(state),
            if (feed == _Feed.chat) _detailsToggle(),
            IconButton(
              tooltip: toggle.$1,
              icon: Icon(toggle.$2),
              onPressed: _toggleExact,
            ),
            if ((widget.onCloseAgent, pane) case (final close?, final pane?)
                when pane.agent != null && state is LinkLive && !view.gone)
              IconButton(
                tooltip: 'Close agent',
                icon: const Icon(Icons.stop_circle_outlined),
                onPressed: widget.busy
                    ? null
                    : () => close(widget.paneId, pane.displayName),
              ),
            if (widget.showLink)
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
              ?_statusBanner(state, view),
              Expanded(child: _content(state, feed, view)),
              if (!view.gone) ...[
                if (pane?.status == AgentStatus.blocked)
                  _Answers(onKey: _sendKey),
                HerdrKeys(_paneKeys, onKey: _sendKey),
                if (_chatAgent case final agent?) _slashMenu(agent),
                _composerRow(pane),
              ],
            ],
          ),
        ),
      );
    },
  );

  /// Shows or hides the agent's thinking and tool calls in the chat.
  Widget _detailsToggle() {
    final shown = _details.value;
    return IconButton(
      tooltip: shown
          ? 'Hide thinking and tool calls'
          : 'Show thinking and tool calls',
      isSelected: shown,
      icon: const Icon(Icons.psychology_outlined),
      selectedIcon: const Icon(Icons.psychology, color: Graphite.accent),
      onPressed: () => unawaited(_details.choose(!shown)),
    );
  }

  /// How the exact screen gets here: pushed live, or read again and again.
  /// A tap says why.
  Widget _feedIcon(LinkState state) {
    final live = _streaming;
    final why = _stream.whyUnavailable;
    final message = live
        ? 'Live: ${widget.server} sends each change of the screen as it '
              'happens.'
        : _stream.unavailable.value
        ? 'Read again every few seconds: the live screen did not start'
              '${why == null ? '' : ' ($why)'}. It is tried again after the '
              'next reconnect.'
        : state is LinkLive
        ? 'Read again every few seconds: ${widget.server} sends no live '
              'screen.'
        : 'No link to ${widget.server} yet.';
    return IconButton(
      tooltip: live ? 'Live screen' : 'Screen read again',
      icon: Icon(
        live ? Icons.bolt : Icons.sync,
        color: live ? Graphite.green : Graphite.dim,
      ),
      onPressed: () => ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message))),
    );
  }

  Widget? _statusBanner(LinkState state, PaneView view) {
    if (view.gone) return const StatusBanner('This pane is closed.');
    if (_failure case (final message, final detail)) {
      return StatusBanner(
        message,
        detail: detail,
        action: ('OK', () => setState(() => _failure = null)),
      );
    }
    // The first connect is no failure: the content says it is loading.
    final lost = switch (state) {
      LinkReconnecting() || LinkNoServer() || LinkFailed() => true,
      LinkOffline() || LinkConnecting() || LinkSyncing() || LinkLive() => false,
    };
    if (lost) {
      // On a phone no herdr screen says why the link stopped: the pane
      // does, with its Retry.
      final stopped = widget.showLink
          ? linkStoppedBanner(
              state,
              server: widget.server,
              pc: widget.pc,
              retry: widget.connection.connect,
            )
          : null;
      return stopped ??
          StatusBanner('No link to ${widget.server}. This text may be old.');
    }
    if (view.error case final error?) {
      return StatusBanner('Cannot read this pane.', detail: '$error');
    }
    if (!_exact && _session != null && _chatFeed.unavailable.value) {
      return StatusBanner(
        'Cannot read the conversation. This is the pane\'s text.',
        detail: _chatFeed.whyUnavailable,
      );
    }
    return null;
  }

  Widget _chat(LinkState state) {
    final chat = _chatFeed;
    final transcript = chat.view.value;
    final items = transcript.items;
    if (items == null) return _loading(state, 'Loading the conversation…');
    return Opacity(
      opacity: state is LinkLive ? 1 : 0.5,
      child: ChatView(
        items: items,
        startsCut: transcript.startsCut,
        keys: transcript.keys,
        earlier: transcript.earlier,
        onLoadEarlier: chat.canLoadEarlier
            ? () => unawaited(chat.loadEarlier())
            : null,
        status: _pane?.status,
        showDetails: _details.value,
      ),
    );
  }

  Widget _content(LinkState state, _Feed feed, PaneView view) {
    if (feed == _Feed.chat) return _chat(state);
    final text = view.text;
    if (text == null) {
      if (view.gone || view.error != null) return const SizedBox.shrink();
      return _loading(state, 'Loading the pane…');
    }
    return Opacity(
      opacity: state is LinkLive && !view.gone ? 1 : 0.5,
      child: _exact
          ? _ExactScreen(text)
          : _ReflowedText(
              text,
              historyWaits: view.historyWaits,
              readHistory: _readHistory,
              screenRows: _paneSize()?.rows ?? 0,
            ),
    );
  }

  /// The pane's text with up to [lines] lines, for the text view's older
  /// lines.
  Future<PaneText> _readHistory(int lines) async {
    final api = widget.connection.api;
    if (api == null) throw StateError('no link to ${widget.server}');
    return api.read(
      widget.paneId,
      source: ReadSource.recentUnwrapped,
      lines: lines,
    );
  }

  /// A spinner while the content first loads, with [loading] once the
  /// link is up.
  Widget _loading(LinkState state, String loading) {
    final String? label;
    switch (state) {
      // Nothing retries: the banner says what is wrong.
      case LinkNoServer() || LinkFailed():
        return const SizedBox.shrink();
      // The banner says the link is lost.
      case LinkReconnecting():
        label = null;
      case LinkOffline() || LinkConnecting():
        label = 'Connecting to ${widget.server}…';
      case LinkSyncing() || LinkLive():
        label = loading;
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          if (label != null) ...[
            const SizedBox(height: 12),
            Text(label, style: const TextStyle(color: Graphite.dim)),
          ],
        ],
      ),
    );
  }

  /// The commands that match what is typed, while it is a slash command's
  /// name, or for Codex a skill's.
  Widget _slashMenu(AgentKind agent) => ListenableBuilder(
    listenable: Listenable.merge([_composer, _slash]),
    builder: (context, _) {
      final query = menuQuery(_composer.text, agent);
      if (query == null) return const SizedBox.shrink();
      final commands = slashMatches(
        query.query,
        _slash.foundFor(agent, _pane?.cwd),
        agent: agent,
        sign: query.sign,
        recent: recentSlashCommands(_chatFeed.view.value.items ?? const []),
      );
      final note = _slash.loading
          ? 'Reading the commands on the host…'
          : _slash.failed
          ? 'Cannot read the commands on the host.'
          : null;
      if (commands.isEmpty && note == null) return const SizedBox.shrink();
      return SlashMenu(
        commands: commands,
        onPick: _pickSlashCommand,
        note: note,
      );
    },
  );

  Widget _composerRow(Pane? pane) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 2, 6, 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (_chatAgent != null)
          ListenableBuilder(
            listenable: _composer,
            builder: (context, _) => IconButton(
              tooltip: 'Commands',
              onPressed: _composer.text.isEmpty
                  ? () => _setComposer('/')
                  : null,
              icon: const Text(
                '/',
                style: TextStyle(fontFamily: monoFont, fontSize: 20),
              ),
            ),
          ),
        Expanded(
          child: TextField(
            controller: _composer,
            focusNode: _composerFocus,
            minLines: 1,
            maxLines: 4,
            style: const TextStyle(fontFamily: monoFont, fontSize: 14),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: Graphite.raised,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide.none,
              ),
              hintText: pane?.agent == null
                  ? 'type to the shell…'
                  : 'prompt ${pane!.displayAgent ?? pane.agent}…',
            ),
          ),
        ),
        const SizedBox(width: 6),
        ListenableBuilder(
          listenable: _composer,
          builder: (context, _) => IconButton.filled(
            tooltip: 'Send',
            onPressed: _composer.sending || _composer.text.trim().isEmpty
                ? null
                : () => unawaited(_submit(pane)),
            icon: const Icon(Icons.arrow_upward),
          ),
        ),
      ],
    ),
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.paneId, this.pane, this.snapshot});

  final String paneId;
  final Pane? pane;
  final HerdrSnapshot? snapshot;

  @override
  Widget build(BuildContext context) {
    final pane = this.pane;
    final place = [
      if (pane != null) ...[
        ?snapshot?.workspace(pane.workspaceId)?.label,
        ?snapshot?.tab(pane.workspaceId, pane.tabId)?.label,
      ],
      paneId,
    ].join(' › ');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (pane != null) ...[
              StatusDot(pane.status),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Text(
                pane?.displayName ?? paneId,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: monoFont, fontSize: 16),
              ),
            ),
          ],
        ),
        Text(
          place,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontFamily: monoFont,
            fontSize: 11,
            color: Graphite.dim,
          ),
        ),
      ],
    );
  }
}

/// The quick answers. The question itself stands in the pane text.
class _Answers extends StatelessWidget {
  const _Answers({required this.onKey});

  final void Function(String key) onKey;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 12, top: 4),
    child: Row(
      children: [
        const StatusDot(AgentStatus.blocked),
        const SizedBox(width: 8),
        const Text(
          'needs you',
          style: TextStyle(
            fontFamily: monoFont,
            fontSize: 12,
            color: Graphite.blocked,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: HerdrKeys(_answerKeys, onKey: onKey)),
      ],
    ),
  );
}

/// Whole lines that wrap at the width of the phone, the newest at the
/// bottom. While the user reads further up, the text stays still; at the
/// top of a text of [PanePoller.historyLines] lines, older lines load
/// above, the steps of [historySteps] at a time, deeper in one load where
/// a step finds none. While the program is busy and herdr-core gives only
/// its screen ([PaneText.historyWaits]), they load once it is idle.
class _ReflowedText extends StatefulWidget {
  const _ReflowedText(
    this.text, {
    required this.readHistory,
    this.historyWaits = false,
    this.screenRows = 0,
  });

  final String text;

  /// [text] is only the screen of a busy program.
  final bool historyWaits;

  /// Reads the pane's text with up to the given number of lines.
  final Future<PaneText> Function(int lines) readHistory;

  /// The rows of the pane's screen: herdr counts the blank lines at its
  /// end in a read, but leaves them out of the text.
  final int screenRows;

  @override
  State<_ReflowedText> createState() => _ReflowedTextState();
}

class _ReflowedTextState extends State<_ReflowedText> {
  final _scroll = ScrollController();
  late String _shown;
  late List<TextSpan> _lines;

  /// How many lines the read of [_shown] asked for.
  var _depth = PanePoller.historyLines;

  /// The pane may have lines older than [_shown].
  var _older = false;

  /// [_shown] is only the screen of a busy program.
  var _shownWaits = false;
  var _earlier = EarlierLoad.idle;

  /// Bumped when [_shown] changes: a load for an older one is dropped.
  var _version = 0;

  /// Shows [text], read with up to [depth] lines; [older] when it may
  /// not hold the oldest. A text with fewer lines than it asked for, by
  /// more than [_ReflowedText.screenRows], holds them all, unless it
  /// [waits]: only the screen of a busy program came.
  void _show(
    String text, {
    int depth = PanePoller.historyLines,
    bool? older,
    bool waits = false,
  }) {
    _shownAs(
      text,
      parseAnsi(text),
      depth: depth,
      older: older ?? _full('\n'.allMatches(text).length + 1, depth),
      waits: waits,
    );
    while (_lines.isNotEmpty && _lines.last.children!.isEmpty) {
      _lines.removeLast();
    }
  }

  /// Shows [text], whose lines are [lines]; [waits] when it is only the
  /// screen of a busy program, whose older lines load once it is idle.
  void _shownAs(
    String text,
    List<TextSpan> lines, {
    required int depth,
    required bool older,
    bool waits = false,
  }) {
    _depth = depth;
    _older = older || waits;
    _shownWaits = waits;
    _shown = text;
    _lines = lines;
    _earlier = waits ? EarlierLoad.later : EarlierLoad.idle;
    _version++;
  }

  /// Reads the next step of [historySteps] and puts the lines older than
  /// [_shown] above it, which stays as it is. A full read that does not
  /// hold the start of [_shown], or nothing before it, goes on to the next
  /// step; [_shown] never takes a read that does not hold its start. Where
  /// no step is left, or a short read holds nothing more, the older lines
  /// are not loaded. A read of only the screen of a busy program is no
  /// answer: they load once it is idle. Where [_shown] is such a screen,
  /// redrawn since, as when the program went idle, no read holds its start:
  /// [_shown] takes the read, whose screen is at its bottom as [_shown]'s
  /// was.
  Future<void> _loadOlder() async {
    if (!_older || _earlier == EarlierLoad.loading) return;
    final version = _version;
    final shownLines = _shown.split('\n');
    setState(() => _earlier = EarlierLoad.loading);
    for (final depth in historySteps.where((d) => d > _depth)) {
      try {
        final reply = await widget.readHistory(depth);
        if (!mounted || version != _version) return;
        if (reply.historyWaits) {
          setState(() => _earlier = EarlierLoad.later);
          return;
        }
        final read = reply.text;
        final readLines = read.split('\n');
        final full = _full(readLines.length, depth);
        final older = olderLines(shownLines, readLines);
        if (older != null && (older > 0 || !full)) {
          setState(() {
            final above = readLines.take(older).join('\n');
            if (older == 0) {
              _shownAs(_shown, _lines, depth: depth, older: full);
            } else if (ansiCarries(above)) {
              // A colour the older lines leave on runs on into what shows.
              _show('$above\n$_shown', depth: depth, older: full);
            } else {
              // Only the older lines are new.
              _shownAs(
                '$above\n$_shown',
                [...parseAnsi(above), ..._lines],
                depth: depth,
                older: full,
              );
            }
            if (_older && depth == historySteps.last) {
              _earlier = EarlierLoad.capped;
            }
          });
          return;
        }
        if (older == null && _shownWaits) {
          setState(() => _show(read, depth: depth, older: full));
          return;
        }
        if (!full) break;
      } catch (e) {
        if (!mounted || version != _version) return;
        debugPrint('shellherd: cannot load older lines of the pane: $e');
        setState(() => _earlier = EarlierLoad.failed);
        return;
      }
    }
    setState(() => _earlier = EarlierLoad.capped);
  }

  /// A read of [lines] lines for [asked] may not hold the oldest.
  bool _full(int lines, int asked) => lines + widget.screenRows >= asked;

  bool get _scrolledUp => _scroll.hasClients && _scroll.offset > 1;

  @override
  void initState() {
    super.initState();
    _show(widget.text, waits: widget.historyWaits);
    _scroll.addListener(_release);
  }

  @override
  void didUpdateWidget(_ReflowedText old) {
    super.didUpdateWidget(old);
    final changed =
        widget.text != old.text || widget.historyWaits != old.historyWaits;
    if (changed && !_scrolledUp) {
      _show(widget.text, waits: widget.historyWaits);
    }
  }

  /// The widget has a read that [_shown] is not.
  bool get _isNew =>
      _shown != widget.text || _shownWaits != widget.historyWaits;

  void _release() {
    if (!_isNew || _scrolledUp) return;
    setState(() => _show(widget.text, waits: widget.historyWaits));
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView.builder(
    controller: _scroll,
    reverse: true,
    padding: const EdgeInsets.all(6),
    itemCount: _lines.length + (_older ? 1 : 0),
    itemBuilder: (context, i) => i == _lines.length
        ? EarlierRow(
            _earlier,
            () => unawaited(_loadOlder()),
            what: 'Older lines',
          )
        : Text.rich(_lines[_lines.length - 1 - i], style: _paneStyle),
  );
}

/// The pane exactly as herdr draws it, scaled to fit. Pinch to zoom.
class _ExactScreen extends StatefulWidget {
  const _ExactScreen(this.text);

  final String text;

  @override
  State<_ExactScreen> createState() => _ExactScreenState();
}

/// Parses the text only when it changes: the screen also rebuilds for the
/// link and the snapshot, and a stream draws often.
class _ExactScreenState extends State<_ExactScreen> {
  late var _lines = parseAnsi(widget.text);

  @override
  void didUpdateWidget(_ExactScreen old) {
    super.didUpdateWidget(old);
    if (widget.text != old.text) _lines = parseAnsi(widget.text);
  }

  @override
  Widget build(BuildContext context) => InteractiveViewer(
    maxScale: 8,
    child: FittedBox(
      fit: BoxFit.contain,
      alignment: Alignment.topLeft,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in _lines)
            Text.rich(line, style: _paneStyle, softWrap: false),
        ],
      ),
    ),
  );
}

/// What shows a pane.
enum _Feed {
  /// The exact screen, pushed by the stream.
  stream,

  /// The conversation, from the transcript.
  chat,

  /// The pane's text, read again and again by the poller.
  reads,
}
