import 'dart:async';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../ssh/host.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_pool.dart';
import '../timing.dart';
import 'api/herdr_client.dart';
import 'api/hc_client.dart';
import 'hc_cache.dart';
import 'hc_link.dart';
import 'hc_screen.dart';
import 'herdr_app.dart';
import 'herdr_cache.dart';
import 'herdr_link.dart';
import 'installed_agents.dart';
import 'pane_stream.dart';
import 'server_api.dart';
import 'snapshot_store.dart';
import 'socket_paths.dart';
import 'transcript/agent_sessions.dart';
import 'transcript/claude_sessions.dart';
import 'transcript/codex_sessions.dart';
import 'transcript/opencode_session.dart';
import 'transcript/slash_commands.dart';
import 'transcript/transcript_command.dart';
import 'transcript/transcript_stream.dart';

/// Where a [HerdrConnection] stands. The top bar of the herdr screens shows
/// it.
sealed class LinkState {
  const LinkState();
}

/// Not connected, because no one asked or the user left.
class LinkOffline extends LinkState {
  const LinkOffline();
}

/// The first attempt: SSH login and the herdr ping.
class LinkConnecting extends LinkState {
  const LinkConnecting();
}

/// SSH works and herdr answered; reading the session.
class LinkSyncing extends LinkState {
  const LinkSyncing();
}

/// Events arrive and the snapshot is current.
class LinkLive extends LinkState {
  const LinkLive();
}

/// The link failed and the app tries again by itself.
class LinkReconnecting extends LinkState {
  const LinkReconnecting(this.cause, {this.retryAt});
  final Object cause;

  /// When the next attempt starts; null while an attempt runs.
  final DateTime? retryAt;
}

/// SSH works, but nothing listens on the herdr socket. Only
/// [HerdrConnection.connect] tries again.
class LinkNoServer extends LinkState {
  const LinkNoServer(this.cause);
  final Object cause;
}

/// Trying again cannot help: the login or the host key was refused, the
/// host's session name is not one the server can have, or herdr speaks
/// something this build cannot read. Only [HerdrConnection.connect] tries
/// again.
class LinkFailed extends LinkState {
  const LinkFailed(this.cause);
  final Object cause;
}

/// Makes the cache that keeps the snapshot of one link current.
typedef CacheFactory = SnapshotCache Function(
  void Function(HerdrSnapshot) onSnapshot, {
  required Duration debounce,
  required Duration refreshEvery,
});

/// One open link to a herdr server or to the Herdr app.
class OpenLink {
  const OpenLink({
    required this.api,
    required this.control,
    required this.cache,
    required this.done,
    required this.close,
    this.screens,
    this.transcripts,
    this.transcriptRanges,
    this.transcriptTails,
    this.slashCommands,
    this.openCode,
    this.installedAgents,
  });

  /// A link to herdr.
  factory OpenLink.herdr(
    HerdrClient client, {
    required Future<void> done,
    required void Function({bool broken}) close,
    ScreenOpener? screens,
    TranscriptOpener? transcripts,
    TranscriptRangeReader? transcriptRanges,
    TranscriptTailReader? transcriptTails,
    SlashCommandLookup? slashCommands,
    OpenCodeReader? openCode,
    InstalledAgentsCheck? installedAgents,
  }) => OpenLink(
    api: HerdrPaneApi(client),
    control: HerdrSessionControl(client),
    screens: screens,
    transcripts: transcripts,
    transcriptRanges: transcriptRanges,
    transcriptTails: transcriptTails,
    slashCommands: slashCommands,
    openCode: openCode,
    installedAgents: installedAgents,
    cache: (onSnapshot, {required debounce, required refreshEvery}) =>
        HerdrCache(
          client,
          onSnapshot: onSnapshot,
          debounce: debounce,
          refreshEvery: refreshEvery,
        ),
    done: done,
    close: close,
  );

  /// A link to the Herdr app. herdr-core sends heartbeats, so its cache
  /// needs no periodic read. herdr-core does not know an agent's Claude
  /// Code or Codex session: with [claudeSessions] and [codexSessions], the
  /// cache finds them. Spaces change through the Herdr app's window, over
  /// [herdrApp]; without it they cannot. While [paused] holds, the cache
  /// does not count silence as a lost link (see [HcCache.paused]).
  factory OpenLink.hc(
    HcClient client, {
    required Future<void> done,
    required void Function({bool broken}) close,
    HerdrAppRunner? herdrApp,
    TranscriptOpener? transcripts,
    TranscriptRangeReader? transcriptRanges,
    TranscriptTailReader? transcriptTails,
    AgentSessionLookup? claudeSessions,
    AgentSessionLookup? codexSessions,
    SlashCommandLookup? slashCommands,
    OpenCodeReader? openCode,
    OpenCodeSessions? openCodeSessions,
    ValueListenable<bool>? paused,
    InstalledAgentsCheck? installedAgents,
  }) => OpenLink(
    api: HcPaneApi(client),
    control: HcSessionControl(client, herdrApp: herdrApp),
    screens: hcScreenOpener(client.dial, timeout: client.timeout),
    transcripts: transcripts,
    transcriptRanges: transcriptRanges,
    transcriptTails: transcriptTails,
    slashCommands: slashCommands,
    openCode: openCode,
    installedAgents: installedAgents,
    cache: (onSnapshot, {required debounce, required refreshEvery}) => HcCache(
      client,
      onSnapshot: onSnapshot,
      debounce: debounce,
      claudeSessions: claudeSessions,
      codexSessions: codexSessions,
      openCodeSessions: openCodeSessions,
      paused: paused,
    ),
    done: done,
    close: close,
  );

  final PaneApi api;

  /// Makes and ends spaces and agents.
  final SessionControl control;

  /// Starts live screen streams of panes; null where the server has none.
  final ScreenOpener? screens;

  /// Starts reads of agent transcripts; null where the server reports
  /// none.
  final TranscriptOpener? transcripts;

  /// Reads earlier parts of agent transcripts; null where the link cannot.
  final TranscriptRangeReader? transcriptRanges;

  /// Reads the end of agent transcripts in one go, smaller on the wire;
  /// null where the link cannot.
  final TranscriptTailReader? transcriptTails;

  /// Finds an agent's slash commands, and Codex's skills, on the host;
  /// null where the link cannot.
  final SlashCommandLookup? slashCommands;

  /// Reads OpenCode sessions on the host; null where the link cannot.
  final OpenCodeReader? openCode;

  /// Which agents the PC can start; null where the link cannot tell.
  final InstalledAgentsCheck? installedAgents;

  final CacheFactory cache;

  /// Completes, with or without an error, when the link ends.
  final Future<void> done;

  /// Ends the link. With broken, as after it failed or was lost, its SSH
  /// connection is not used again (see [SshLease.release]).
  final void Function({bool broken}) close;
}

/// Opens a link, or throws.
typedef LinkOpener = Future<OpenLink> Function();

/// Opens a link to [host] over a new SSH connection, which it owns, or
/// over one shared in [pool] (see [SshPool]).
///
/// With [chat] false, as for a watcher that shows no pane, a link to the
/// Herdr app does not look up Claude Code or Codex sessions. With
/// [socketPaths], a link goes to the socket path an earlier one found (see
/// [SocketPaths.connect]).
LinkOpener sshLinkOpener(
  SshConnector connector,
  Host host, {
  Duration timeout = const Duration(seconds: 15),
  bool chat = true,
  SocketPaths? socketPaths,
  SshPool? pool,
}) {
  // The OpenCode sessions the Herdr app's links found, by socket: OpenCode
  // names an idle session nowhere, so a new link after a lost one would not
  // know it.
  final openCodeSessions = <String, OpenCodeSessions>{};
  // Which agents the PC can start, kept across this host's links.
  final installed = InstalledAgentsCache();
  return () => _openSshLink(
    connector,
    host,
    timeout: timeout,
    chat: chat,
    socketPaths: socketPaths,
    pool: pool,
    openCodeSessions: openCodeSessions,
    installed: installed,
  );
}

Future<OpenLink> _openSshLink(
  SshConnector connector,
  Host host, {
  required Duration timeout,
  required bool chat,
  required SocketPaths? socketPaths,
  required SshPool? pool,
  required Map<String, OpenCodeSessions> openCodeSessions,
  required InstalledAgentsCache installed,
}) async {
  final lease = pool != null
      ? await pool.lease(host)
      : SshLease.owned(await connector.open(host));
  final ssh = lease.client;
  final installedAgents = sshInstalledAgentsCheck(
    ssh,
    timeout: timeout,
    cache: installed,
    herdrApp: host.herdrKind == HerdrKind.herdrApp,
  );
  /// What [connect] gives at the socket of [host]: set by hand
  /// ([byHand] of its path), kept in [socketPaths], or found by [lookup].
  Future<T> atSocket<P extends Object, T>(
    Future<P> Function() lookup,
    Future<T> Function(P socket) connect,
    P Function(String path) byHand,
  ) async {
    if (host.herdrSocket case final path?) return connect(byHand(path));
    if (socketPaths == null) return connect(await lookup());
    return socketPaths.connect(host, lookup, connect);
  }

  try {
    switch (host.herdrKind) {
      case HerdrKind.herdr:
        final link = await timed(
          '${host.label}: herdr connect',
          () => atSocket(
            () => herdrSocketLookup(
              ssh,
              session: host.herdrSession,
              timeout: timeout,
            ),
            (path) =>
                HerdrLink.connect(ssh, socketPath: path, timeout: timeout),
            (path) => path,
          ),
        );
        return OpenLink.herdr(
          link.client,
          screens: sshScreenOpener(ssh, link.socketPath, timeout: timeout),
          transcripts: sshTranscriptOpener(ssh, timeout: timeout),
          transcriptRanges: sshTranscriptRangeReader(ssh, timeout: timeout),
          transcriptTails: sshTranscriptTailReader(ssh, timeout: timeout),
          slashCommands: sshSlashCommandLookup(ssh, timeout: timeout),
          openCode: sshOpenCodeReader(ssh, timeout: timeout),
          installedAgents: installedAgents,
          done: ssh.done,
          close: ({broken = false}) => lease.release(broken: broken),
        );
      case HerdrKind.herdrApp:
        final (socket, client) = await timed(
          '${host.label}: herdr-core connect',
          () => atSocket(
            () => hcSocketLookup(
              ssh,
              session: host.herdrSession,
              timeout: timeout,
            ),
            (socket) async => (
              socket,
              await connectHc(ssh, socketPath: socket.path, timeout: timeout),
            ),
            (path) => (path: path, named: true),
          ),
        );
        return OpenLink.hc(
          client,
          transcripts: sshTranscriptOpener(ssh, timeout: timeout),
          transcriptRanges: sshTranscriptRangeReader(ssh, timeout: timeout),
          transcriptTails: sshTranscriptTailReader(ssh, timeout: timeout),
          slashCommands: sshSlashCommandLookup(ssh, timeout: timeout),
          openCode: sshOpenCodeReader(ssh, timeout: timeout),
          openCodeSessions: openCodeSessions.putIfAbsent(socket.path, () => {}),
          claudeSessions: chat
              ? sshClaudeSessionLookup(ssh, timeout: timeout)
              : null,
          codexSessions: chat
              ? sshCodexSessionLookup(ssh, timeout: timeout)
              : null,
          herdrApp: herdrAppDrives(host, socket) ? sshHerdrApp(ssh) : null,
          paused: connector.linksPaused,
          installedAgents: installedAgents,
          done: ssh.done,
          close: ({broken = false}) {
            // The connection can serve on: its channels go with the link,
            // and so does input that herdr-core still holds.
            unawaited(client.close().catchError((Object _) {}));
            lease.release(broken: broken);
          },
        );
    }
  } catch (_) {
    lease.release(broken: true);
    rethrow;
  }
}

/// Whether the Herdr app's window on the PC shows the hc session that
/// [host] links to at [socket]: it drives the default session, so another
/// session's spaces are not its own. A socket set by hand can be any
/// session, and so can one that `HC_SOCKET` named in the SSH shell, where
/// it is, even the default session's path: the window has its core from
/// the desktop's environment, not that shell's.
bool herdrAppDrives(Host host, HcSocket socket) =>
    host.herdrSocket == null &&
    hcSessionName(host.herdrSession) == 'default' &&
    !socket.named;

/// 1, 2, 4, 8, 16 s, then 30 s for each further failure in a row.
Duration linkBackoff(int failures) =>
    Duration(seconds: min(30, 1 << min(failures, 5)));

/// The link to one herdr server: opens it, keeps a [snapshot] of the session
/// current, and reconnects when the link drops. The [snapshot] survives a
/// lost link, for the lists to show it dimmed.
class HerdrConnection {
  HerdrConnection(
    this._open, {
    this.name = 'herdr',
    Listenable? wake,
    this.refreshEvery = HerdrCache.defaultRefreshEvery,
    this.backoff = linkBackoff,
    this.debounce = HerdrCache.defaultDebounce,
  }) : _linkWake = wake {
    _linkWake?.addListener(_onWake);
  }

  final LinkOpener _open;

  /// Tells when the network may be back, as when the app comes to the
  /// front or the network changed: a retry that waits starts at once.
  final Listenable? _linkWake;

  /// Names the link in the timing logs (see [logTiming]).
  final String name;

  /// See [HerdrCache.refreshEvery].
  final Duration refreshEvery;

  /// The wait before the next attempt, by the failures in a row so far.
  final Duration Function(int failures) backoff;

  /// See [HerdrCache.debounce].
  final Duration debounce;

  final state = ValueNotifier<LinkState>(const LinkOffline());

  /// The last state of the session; null until the first sync.
  final snapshot = ValueNotifier<HerdrSnapshot?>(null);

  /// A snapshot an earlier screen saved, for the lists to show, dimmed and
  /// read-only, until the first sync; null once [snapshot] is set. Nothing
  /// else reads it: it is no state of this link.
  final saved = ValueNotifier<SavedSnapshot?>(null);

  /// When [snapshot] was last known current: when it came, or later when
  /// the live link that kept it current ended. Null while there is none.
  DateTime? get snapshotAt => _snapshotAt;
  DateTime? _snapshotAt;

  /// The live link; null while there is none.
  OpenLink? _live;

  /// The pane requests of the live link, for the open screen; null while
  /// there is none.
  PaneApi? get api => _live?.api;

  /// Space and agent changes over the live link; null while there is
  /// none.
  SessionControl? get control => _live?.control;

  /// The screen streams of the live link, for the open screen; null while
  /// there is none, or where the server has none.
  ScreenOpener? get screens => _live?.screens;

  /// The transcript reads of the live link, for the open screen; null while
  /// there is none, or where the server has none.
  TranscriptOpener? get transcripts => _live?.transcripts;

  /// The transcript range reads of the live link, for the open screen;
  /// null while there is none, or where it has none.
  TranscriptRangeReader? get transcriptRanges => _live?.transcriptRanges;

  /// The transcript tail reads of the live link; null while there is none,
  /// or where it has none.
  TranscriptTailReader? get transcriptTails => _live?.transcriptTails;

  /// The slash command lookup of the live link, for the open screen; null
  /// while there is none.
  SlashCommandLookup? get slashCommands => _live?.slashCommands;

  /// The OpenCode reads of the live link, for the open screen; null while
  /// there is none.
  OpenCodeReader? get openCode => _live?.openCode;

  /// Which agents the PC can start, over the live link; null while there
  /// is none, or where it cannot tell.
  InstalledAgentsCheck? get installedAgents => _live?.installedAgents;

  /// Identifies the current run of [_run]. An older run sees that it is
  /// over and stops without touching the state.
  var _runId = 0;
  Completer<void>? _wake;
  Completer<Object>? _stop;

  /// Starts connecting. While a retry waits, it tries at once. It does
  /// nothing during an attempt or when live.
  void connect() {
    switch (state.value) {
      case LinkOffline() || LinkNoServer() || LinkFailed():
        unawaited(_run(++_runId));
      case LinkReconnecting():
        _endWait();
      case LinkConnecting() || LinkSyncing() || LinkLive():
        break;
    }
  }

  /// Drops the link and stays offline, keeping the [snapshot].
  void close() {
    if (state.value is LinkLive) _snapshotAt = DateTime.now();
    _runId++;
    _live = null;
    _endWait();
    if (_stop case final stop? when !stop.isCompleted) stop.complete('closed');
    state.value = const LinkOffline();
  }

  void _onWake() {
    switch (state.value) {
      case LinkReconnecting() when _wake != null:
        _endWait();
      // An attempt runs, maybe on the old network: when it fails, the
      // retry starts without a wait.
      case LinkConnecting() || LinkSyncing() || LinkReconnecting():
        _wokeDuringAttempt = true;
      case LinkOffline() || LinkLive() || LinkNoServer() || LinkFailed():
        break;
    }
  }

  /// A wake came during the attempt that runs.
  var _wokeDuringAttempt = false;

  void dispose() {
    _linkWake?.removeListener(_onWake);
    close();
    state.dispose();
    snapshot.dispose();
    saved.dispose();
  }

  void _endWait() {
    _wake?.complete();
    _wake = null;
  }

  Future<void> _run(int id) async {
    bool current() => id == _runId;
    var failures = 0;
    state.value = const LinkConnecting();
    while (current()) {
      _wokeDuringAttempt = false;
      final stop = _stop = Completer<Object>();
      OpenLink? link;
      SnapshotCache? cache;
      Object cause;
      final watch = Stopwatch()..start();
      try {
        link = await _open();
        if (!current()) return;
        logTiming('$name: link open', watch);
        state.value = const LinkSyncing();
        cache = link.cache(
          (s) {
            if (!current()) return;
            _snapshotAt = DateTime.now();
            snapshot.value = s;
            saved.value = null;
          },
          debounce: debounce,
          refreshEvery: refreshEvery,
        );
        await cache.start();
        if (!current()) return;
        logTiming('$name: link live', watch);
        failures = 0;
        _live = link;
        state.value = const LinkLive();
        // The first of these to complete is the reason the link ended.
        cause = await Future.any([
          stop.future,
          cache.lost,
          link.done.then<Object>(
            (_) => const HerdrConnectionClosedException('link'),
            onError: (Object e) => e,
          ),
        ]);
      } catch (e) {
        if (current()) logTiming('$name: link attempt', watch, failed: true);
        cause = e;
      } finally {
        if (identical(_live, link)) {
          _live = null;
          if (current()) _snapshotAt = DateTime.now();
        }
        await cache?.close();
        // Still current: the link failed or was lost, not closed.
        link?.close(broken: current());
      }
      if (!current()) return;
      final finalState = _finalState(cause);
      if (finalState != null) {
        state.value = finalState;
        return;
      }
      await _waitToRetry(cause, failures++);
      if (!current()) return;
      state.value = LinkReconnecting(cause);
    }
  }

  /// The state to stop in when a link fails with [error]; null to retry.
  static LinkState? _finalState(Object error) => switch (error) {
    SshHostKeyChanged() ||
    SshHostKeyRejected() ||
    SshAuthFailed() ||
    SshSecretsUnreadable() ||
    SshSecretsMissing() ||
    SshKnownHostsError() ||
    SshTailscaleCheckNeeded() => LinkFailed(error),
    HerdrProtocolException() => LinkFailed(error),
    // A session name that the server cannot have.
    ArgumentError() => LinkFailed(error),
    HerdrConnectException(cause: SSHChannelOpenError()) => LinkNoServer(error),
    _ => null,
  };

  Future<void> _waitToRetry(Object cause, int failures) async {
    if (_wokeDuringAttempt) return;
    final delay = backoff(failures);
    final wake = _wake = Completer<void>();
    final timer = Timer(delay, () {
      if (identical(_wake, wake)) _endWait();
    });
    state.value = LinkReconnecting(cause, retryAt: DateTime.now().add(delay));
    await wake.future;
    timer.cancel();
  }
}
