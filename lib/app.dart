import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';

import 'herdr/snapshot_store.dart';
import 'herdr/socket_paths.dart';
import 'herdr/ui/chat_details.dart';
import 'notify/notifier.dart';
import 'notify/notify_control.dart';
import 'ssh/json_file.dart';
import 'ssh/host.dart';
import 'ssh/key_store.dart';
import 'ssh/known_hosts.dart';
import 'ssh/link_wake.dart';
import 'ssh/port_probe.dart';
import 'ssh/secret_store.dart';
import 'ssh/ssh_connector.dart';
import 'ssh/ssh_pool.dart';
import 'ui/host_key_dialog.dart';
import 'ui/host_list_screen.dart';
import 'ui/palette.dart';
import 'ui/tailscale_check_dialog.dart';

/// The stores and the connector that the screens share.
class AppServices {
  /// [hosts] replaces the store on hosts.json and [processRunning] how
  /// [KeyStore] tells a running process, for tests.
  AppServices({
    required Directory dataDir,
    required SecretStore secrets,
    HostStore? hosts,
    bool Function(int pid)? processRunning,
  }) : hosts = hosts ?? HostStore(JsonFile(File('${dataDir.path}/hosts.json'))),
       snapshots = SnapshotStore(Directory('${dataDir.path}/snapshots')),
       keys = KeyStore(
         secrets,
         left: JsonFile(File('${dataDir.path}/left-secrets.json')),
         running: processRunning,
       ),
       knownHosts = KnownHosts(
         JsonFile(File('${dataDir.path}/known_hosts.json')),
       ),
       chatDetails = ChatDetails(
         JsonFile(File('${dataDir.path}/settings.json')),
       );

  final HostStore hosts;
  final KeyStore keys;
  final KnownHosts knownHosts;

  /// Whether chats show thinking and tool calls; main loads it.
  final ChatDetails chatDetails;

  /// The socket paths that the screens' links found, for the next link to
  /// the same host and session.
  final socketPaths = SocketPaths();

  /// The lists of each host's last herdr screen, to show at once the next
  /// time. The watchers never read them.
  final SnapshotStore snapshots;

  /// main sets the one of the platform before the first screen, and may
  /// replace it later, when notifications come to work. A new one learns
  /// the pane on the screen.
  NotifyControl get notify => _notify;
  set notify(NotifyControl control) {
    _notify = control;
    if (_shownPane case final pane?) control.paneShown(pane, true);
  }

  NotifyControl _notify = const NoNotify();
  PaneTarget? _shownPane;

  /// [pane] came on the screen, or went from it; kept for a later
  /// [notify] too.
  void paneShown(PaneTarget pane, bool shown) {
    _shownPane = nextShown(_shownPane, pane, shown);
    _notify.paneShown(pane, shown);
  }

  /// Tells the host list when it is in view again.
  final routes = RouteObserver<ModalRoute<void>>();

  /// How the host list checks that a host is online.
  HostProbe probeHost = sshPortOpen;

  /// How often the host list checks while it is in view.
  Duration probeEvery = const Duration(seconds: 30);

  /// The first-use prompt comes from the connector, not from a screen.
  final navigatorKey = GlobalKey<NavigatorState>();

  late final connector = SshConnector(
    knownHosts: knownHosts,
    keys: keys,
    askTrust: (host, key) =>
        showHostKeyDialog(navigatorKey.currentContext!, host, key),
    // A watcher that stopped on this key can go on now.
    onTrusted: (_) => unawaited(syncNotify()),
    onTailscaleCheck: (check) {
      final context = navigatorKey.currentContext;
      if (context == null) return check.cancel();
      showTailscaleCheck(context, check);
      // A watcher that stopped on this check can go on now: Tailscale
      // remembers an approval for a while.
      unawaited(
        check.result.then((passed) {
          if (passed) unawaited(syncNotify());
        }),
      );
    },
  );

  /// The connection that the herdr screens and mosh share per host; the
  /// terminal's SSH shell and the watchers keep their own.
  late SshPool sshPool = SshPool.of(connector);

  /// [NotifyControl.sync] for callers that cannot show a failure.
  Future<void> syncNotify() async {
    try {
      await notify.sync();
    } catch (e) {
      debugPrint('shellherd: cannot update the watchers: $e');
    }
  }

  /// Saves whether the user disconnected [hostId], and updates the
  /// watchers if that changed. A failure shows on the screen open then.
  /// A disconnect also deletes the host's saved lists, and saves none
  /// until the host is opened again, and closes its shared connection
  /// once no screen holds it.
  Future<void> setDisconnected(String hostId, bool value) async {
    if (value) {
      sshPool.evictHost(hostId);
      // Not awaited: the disconnect is saved at once. No save of the lists
      // starts after forget, which marks the host before it returns.
      unawaited(cleanUp([], 'the saved lists', () => snapshots.forget(hostId)));
    } else {
      snapshots.remember(hostId);
    }
    try {
      if (await hosts.setDisconnected(hostId, value)) await syncNotify();
    } catch (e) {
      debugPrint('shellherd: cannot save the disconnect: $e');
      final context = navigatorKey.currentContext;
      if (context == null || !context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            'Cannot save the ${value ? 'disconnect' : 'reconnect'}: $e',
          ),
        ),
      );
    }
  }

  /// For the watchers, which run with no one to ask: it trusts no new key.
  late final watchConnector = SshConnector(
    knownHosts: knownHosts,
    keys: keys,
    askTrust: (_, _) async => false,
  );

  /// Wakes the links of this isolate when the network may have changed.
  late final linkWake = LinkWake()
    ..addListener(() {
      connector.checkLinks();
      watchConnector.checkLinks();
      sshPool.wake();
    });

  /// Wakes [linkWake] when the app comes back to the front, and on
  /// [android] when the network changes. Elsewhere a desktop's network
  /// rarely changes, and the plugin asks NetworkManager over D-Bus.
  ///
  /// The screens' connections are not judged while the app is in the
  /// background (see [SshConnector.pauseLinks]); the watchers' are.
  void watchNetwork({required bool android}) {
    AppLifecycleListener(
      onPause: connector.pauseLinks,
      onResume: () {
        connector.resumeLinks();
        linkWake.wake();
      },
    );
    if (android) followNetworkChanges();
  }

  /// Wakes [linkWake] when the device's network changes; Android only, as
  /// the watch service also does. The plugin sends only changes of the
  /// kind of network, not a move from one Wi-Fi network to another: the
  /// links' own pings notice that.
  StreamSubscription<Object> followNetworkChanges() =>
      Connectivity().onConnectivityChanged.listen(
        (_) => linkWake.wake(),
        onError: (Object e) =>
            debugPrint('shellherd: cannot follow the network: $e'),
      );

  /// Opens the pane of a tapped notification, over the screens open now.
  Future<void> openPane(PaneTarget target) async {
    final host = await hosts.get(target.hostId);
    final navigator = navigatorKey.currentState;
    if (host == null || navigator == null) return;
    navigator.popUntil((route) => route.isFirst);
    unawaited(navigator.push(herdrRoute(this, host, openPane: target.paneId)));
  }

  /// Removes [host] and what only it uses: its key or password, and the
  /// trusted server key unless another host connects to the same server.
  /// Throws only if the host stays. Once it is gone, each of the others is
  /// tried even if one before failed; returns what could not be deleted.
  /// Throws [HostChangedException] if the saved host is no longer [host].
  Future<List<String>> removeHost(Host host) async {
    // On the keystore's list first: a crash before the deletes leaves them
    // to the next start.
    await keys.mayBeUnused(keyId: host.keyId, passwordSlot: host.passwordSlot);
    await hosts.remove(host.id, expected: host);
    sshPool.evictHost(host.id);
    final left = <String>[];
    if (host.keyId case final keyId?) {
      await cleanUp(left, 'its private key', () => keys.delete(keyId));
    }
    if (host.passwordSlot case final slot?) {
      await cleanUp(left, 'its password', () => keys.deletePassword(slot));
    }
    await cleanUp(left, 'its saved lists', () => snapshots.forget(host.id));
    await cleanUp(
      left,
      'the trusted server key',
      () => forgetUnusedServerKey(host.address, host.port),
    );
    return left;
  }

  /// The keys and passwords that a run before this one may have left
  /// (see [KeyStore]), with the saved hosts, read now: main reads them
  /// before the first screen, so that nothing this run stores is among
  /// them. Null when they cannot be read; that is only logged.
  Future<LeftSecrets?> leftSecrets() async {
    try {
      return (names: await keys.leftNames(), hosts: await hosts.list());
    } catch (e) {
      debugPrint('shellherd: cannot read the keys left before: $e');
      return null;
    }
  }

  /// Deletes those of [left] that no saved host uses. A failure is only
  /// logged.
  Future<void> deleteLeft(LeftSecrets? left) async {
    if (left == null) return;
    try {
      await keys.deleteLeft(left.names, left.hosts);
    } catch (e) {
      debugPrint('shellherd: cannot delete the keys left before: $e');
    }
  }

  /// Forgets the trusted key of [address] and [port] unless a saved host
  /// still connects to that server.
  Future<void> forgetUnusedServerKey(String address, int port) async {
    final entry = KnownHosts.entryOf(address, port);
    final shared = (await hosts.list()).any(
      (h) => KnownHosts.entryOf(h.address, h.port) == entry,
    );
    if (!shared) await knownHosts.forget(address, port);
  }
}

/// What [AppServices.deleteLeft] works on.
typedef LeftSecrets = ({Map<String, int> names, List<Host> hosts});

/// Runs one cleanup [step] after a change that is done already. A failure
/// is logged and adds [what] to [left], and the next step still runs.
Future<void> cleanUp(
  List<String> left,
  String what,
  Future<void> Function() step,
) async {
  try {
    await step();
  } catch (e) {
    debugPrint('shellherd: cannot delete $what: $e');
    left.add(what);
  }
}

class ShellherdApp extends StatelessWidget {
  const ShellherdApp(this.services, {super.key});

  final AppServices services;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'shellherd',
    navigatorKey: services.navigatorKey,
    navigatorObservers: [services.routes],
    theme: _theme,
    home: HostListScreen(services),
  );
}

final _theme = ThemeData(
  fontFamily: uiFont,
  dividerColor: Graphite.border,
  colorScheme: const ColorScheme.dark(
    primary: Graphite.accent,
    onPrimary: Graphite.background,
    secondary: Graphite.cyan,
    onSecondary: Graphite.background,
    // The navigation bar's pill: neutral, as Herdr app marks a selection.
    secondaryContainer: Graphite.raised,
    onSecondaryContainer: Graphite.foreground,
    surface: Graphite.background,
    onSurface: Graphite.foreground,
    onSurfaceVariant: Graphite.muted,
    surfaceContainerLowest: Graphite.chrome,
    surfaceContainerLow: Graphite.canvas,
    surfaceContainer: Graphite.chrome,
    surfaceContainerHigh: Graphite.popover,
    surfaceContainerHighest: Graphite.raised,
    outline: Graphite.dim,
    outlineVariant: Graphite.border,
    error: Graphite.blocked,
    onError: Graphite.background,
    errorContainer: Graphite.errorContainer,
    onErrorContainer: Graphite.brightRed,
  ),
);
