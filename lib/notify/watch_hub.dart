import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../herdr/herdr_connection.dart';
import '../ssh/host.dart';
import '../ssh/ssh_connector.dart';
import 'agent_watcher.dart';
import 'notifier.dart';
import 'one_at_a_time.dart';

/// One [AgentWatcher] for each saved host that is [Host.watched].
class WatchHub {
  WatchHub({
    required this.loadHosts,
    required this.connect,
    required this.notifier,
  });

  /// Watches the hosts of [hosts], each over its own SSH connection. A
  /// retry that waits starts at once on [wake].
  factory WatchHub.ssh(
    HostStore hosts,
    SshConnector connector,
    Notifier notifier, {
    Listenable? wake,
  }) => WatchHub(
    loadHosts: hosts.list,
    connect: (host) => HerdrConnection(
      sshLinkOpener(connector, host, chat: false),
      name: 'watch ${host.label}',
      wake: wake,
      refreshEvery: refreshEvery,
    ),
    notifier: notifier,
  );

  /// The lists read a snapshot every 15 s; a watcher, which may run all
  /// day, less often. Events still bring each status change at once.
  static const refreshEvery = Duration(seconds: 60);

  final Future<List<Host>> Function() loadHosts;

  /// A new connection to [Host]; the watcher owns it.
  final HerdrConnection Function(Host) connect;
  final Notifier notifier;

  /// One line per watched host, for the permanent notification.
  final summary = ValueNotifier<String>('');

  final _watchers = <String, AgentWatcher>{};

  /// The take-backs of hosts no longer watched that still run: [close]
  /// waits for them too.
  final _takingBack = <Future<void>>{};
  PaneTarget? _shown;
  final _reloads = OneAtATime();
  var _disposed = false;

  /// The hosts that are watched now.
  int get count => _watchers.length;

  /// Reads the saved hosts again and starts, stops or restarts watchers to
  /// match. A host whose settings changed gets a new watcher; a kept one
  /// that stopped, for example on a server key trusted only since, tries
  /// again. Calls run one after another; a failed one does not stop the
  /// next.
  Future<void> reload() => _reloads.run(_apply);

  Future<void> _apply() async {
    final hosts = [
      for (final h in await loadHosts())
        if (h.watched) h,
    ];
    if (_disposed) return;
    final wanted = {for (final h in hosts) h.id: h};
    final alerted = <String, Set<String>>{};
    for (final MapEntry(key: id, value: watcher) in _watchers.entries.toList()) {
      final host = wanted[id];
      if (host != null && _settings(host) == _settings(watcher.host)) {
        watcher.connection.connect();
      } else {
        // A changed host gets a new watcher, which takes its alerts over
        // if it watches the same agents; one that points elsewhere could
        // find other agents under the same pane ids.
        if (host != null && _sameAgents(host, watcher.host)) {
          alerted[id] = watcher.alerted;
        } else {
          // A host still watched has a new watcher, which may show an alert
          // before a sweep of all its alerts ends.
          _takeBack(watcher, all: host == null);
        }
        _stop(id);
      }
    }
    for (final host in hosts) {
      if (_watchers.containsKey(host.id)) continue;
      final watcher = _watchers[host.id] = AgentWatcher(
        host,
        connect(host),
        notifier: notifier,
        alerted: alerted[host.id] ?? const {},
      );
      watcher.connection.state.addListener(_summarize);
      watcher.start();
      watcher.shownPane = _paneOf(host.id);
    }
    _summarize();
  }

  void _takeBack(AgentWatcher watcher, {required bool all}) {
    late final Future<void> done;
    done = watcher
        .cancelAlerts(all: all)
        .whenComplete(() => _takingBack.remove(done));
    _takingBack.add(done);
  }

  static String _settings(Host host) => jsonEncode(host.toJson());

  /// Whether [a] and [b] reach the same herdr or herdr-core.
  static bool _sameAgents(Host a, Host b) =>
      a.address == b.address &&
      a.port == b.port &&
      a.user == b.user &&
      a.herdrKind == b.herdrKind &&
      a.herdrSession == b.herdrSession &&
      a.herdrSocket == b.herdrSocket;

  void _stop(String id) {
    final watcher = _watchers.remove(id)!;
    watcher.connection.state.removeListener(_summarize);
    watcher.dispose();
  }

  /// The pane that the user has on the screen, or null.
  set shown(PaneTarget? target) {
    _shown = target;
    for (final watcher in _watchers.values) {
      watcher.shownPane = _paneOf(watcher.host.id);
    }
  }

  String? _paneOf(String hostId) =>
      _shown?.hostId == hostId ? _shown!.paneId : null;

  void _summarize() {
    summary.value = [
      for (final w in _watchers.values)
        '${w.host.label}: ${_stateText(w.connection.state.value, w.host)}',
    ].join('\n');
  }

  static String _stateText(LinkState state, Host host) => switch (state) {
    LinkLive() => 'watching',
    LinkOffline() || LinkConnecting() || LinkSyncing() => 'connecting',
    LinkReconnecting() => 'no link, retrying',
    LinkNoServer() => '${host.herdrKind.label} is not running',
    LinkFailed() => 'stopped, open the host in the app',
  };

  /// Stops watching and takes back the alerts of the hosts no longer
  /// watched, as [reload] would: the app stops the background service
  /// itself when the last watched host goes. It stops first, so that no
  /// snapshot or reload brings an alert after its cancels. The service's
  /// isolate ends once this completes, so it waits for the cancels.
  Future<void> close() async {
    final watchers = Map.of(_watchers);
    dispose();
    final watched = {
      for (final h in await loadHosts())
        if (h.watched) h.id,
    };
    await Future.wait([
      for (final MapEntry(key: id, value: watcher) in watchers.entries)
        if (!watched.contains(id)) watcher.cancelAlerts(all: true),
      ..._takingBack,
    ]);
  }

  void dispose() {
    _disposed = true;
    for (final id in _watchers.keys.toList()) {
      _stop(id);
    }
    summary.dispose();
  }
}
