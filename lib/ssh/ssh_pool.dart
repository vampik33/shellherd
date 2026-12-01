import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import 'host.dart';
import 'known_hosts.dart';
import 'ssh_connector.dart';

/// Opens an SSH connection to [host]; [unattended] asks the user nothing.
typedef SshOpener =
    Future<SSHClient> Function(Host host, {required bool unattended});

/// One user's hold on a connection of an [SshPool] (or one it owns, see
/// [SshLease.owned]). Its user does not close [client]: it calls
/// [release], once its channels are done.
class SshLease {
  SshLease._(this.client, this._release);

  /// A lease that owns [client]: [release] closes it. For callers with no
  /// pool, such as the watchers and the tests.
  SshLease.owned(SSHClient client)
    : this._(client, ({required broken}) => _close(client));

  final SSHClient client;
  final void Function({required bool broken}) _release;
  var _released = false;

  /// Gives the connection back. With [broken], as after a failed attempt
  /// on it, the pool hands it out no more, and closes it once no one holds
  /// it. A second call does nothing.
  void release({bool broken = false}) {
    if (_released) return;
    _released = true;
    _release(broken: broken);
  }
}

/// Shares one SSH connection per host among the herdr screen and the mosh
/// start and kill of the UI isolate, and keeps it for [linger] after the
/// last one lets it go: a notification tap, which opens a new herdr
/// screen, or the terminal opened from it, then needs no new login.
///
/// The terminal's own SSH shell and the watchers never share one: a shell
/// pauses its connection's liveness while the app is away, and a busy
/// shell would hold up the herdr screen's reads on a slow link.
///
/// sshd limits each connection to MaxSessions (10 by default) exec and
/// shell channels at once; the herdr screen holds at most about three (a
/// transcript, a pane stream, a short exec), and mosh one for a few
/// seconds. Another long-lived user would need its own connection.
///
/// A connection is handed out again only while its host's login settings
/// are the same ([keyOf]), it has not ended, and no user released it as
/// broken. [evictHost] and [evictServer] stop handing out a host's
/// connections, as on Disconnect, removal, an edit or a forgotten server
/// key; those that no one holds close at once.
class SshPool {
  SshPool(
    this._open, {
    this.linger = const Duration(seconds: 60),
    this.pingDeadline = const Duration(seconds: 5),
  });

  /// A pool of [connector]'s connections. An unattended lease that finds
  /// none opens one through [SshConnector.unattended], which is not kept.
  SshPool.of(SshConnector connector, {Duration linger = const Duration(seconds: 60)})
    : this(
        (host, {required unattended}) =>
            (unattended ? connector.unattended : connector).open(host),
        linger: linger,
      );

  final SshOpener _open;
  final Duration linger;

  /// How long a connection that lingered through a [wake] has to answer a
  /// ping before it is handed out; one that does not is closed, and a new
  /// one opens.
  final Duration pingDeadline;

  final _entries = <String, _Entry>{};

  /// What a shared connection of [host] depends on: a change of any of
  /// these needs a new one.
  static String keyOf(Host host) => jsonEncode([
    host.id,
    host.address,
    host.port,
    host.user,
    host.auth.name,
    host.keyId,
    host.passwordSlot,
  ]);

  /// The connections that can be handed out now, for tests.
  int get size => _entries.length;

  /// A connection to [host]: the shared one, or a new one that others can
  /// share. Two leases at once wait for one login; a failed login is not
  /// kept, and each of them gets its error. With [unattended] it starts no
  /// login that may ask the user, and waits on none: with no shared
  /// connection whose login is done it opens its own, which
  /// [SshLease.release] closes. After a [wake], a connection that no one
  /// held answers a ping first. Throws what [SshConnector.open] throws.
  Future<SshLease> lease(Host host, {bool unattended = false}) async {
    final key = keyOf(host);
    final shared = _entries[key];
    if (shared != null && shared.suspect) {
      shared.check ??= _check(shared);
      await shared.check;
      // Shared now, or forgotten: look again.
      return lease(host, unattended: unattended);
    }
    // An unattended lease never waits on a login that may be asking.
    if (unattended && !(shared?.ready ?? false)) {
      return SshLease.owned(await _open(host, unattended: true));
    }
    final entry = shared ?? (_entries[key] = _Entry(key));
    if (shared == null) entry.client = _connect(entry, host);
    entry.holders++;
    entry.linger?.cancel();
    entry.linger = null;
    final SSHClient client;
    try {
      client = await entry.client;
    } catch (_) {
      entry.holders--;
      rethrow;
    }
    return SshLease._(client, ({required broken}) => _release(entry, broken));
  }

  Future<SSHClient> _connect(_Entry entry, Host host) async {
    final SSHClient client;
    try {
      client = await _open(host, unattended: false);
    } catch (_) {
      _forget(entry);
      rethrow;
    }
    entry.ready = true;
    unawaited(
      client.done.whenComplete(() => _forget(entry)).catchError((Object _) {}),
    );
    return client;
  }

  /// The network may have changed, or the app was away: each connection
  /// that no one holds answers a ping before it is handed out again. One
  /// that a screen holds is that screen's to judge (see [LinkLiveness]).
  void wake() {
    for (final entry in _entries.values) {
      if (entry.holders == 0 && entry.ready) entry.suspect = true;
    }
  }

  /// Pings the connection of [entry] within [pingDeadline]; one that does
  /// not answer is handed out no more, and closes unless someone holds it.
  Future<void> _check(_Entry entry) async {
    try {
      await (await entry.client).ping().timeout(pingDeadline);
      entry.suspect = false;
    } catch (_) {
      _forget(entry);
      if (entry.holders == 0) unawaited(_closeWhenOpen(entry));
    } finally {
      entry.check = null;
    }
  }

  void _release(_Entry entry, bool broken) {
    entry.holders--;
    if (broken) _forget(entry);
    if (entry.holders > 0) return;
    if (!identical(_entries[entry.key], entry)) {
      unawaited(_closeWhenOpen(entry));
    } else {
      entry.linger = Timer(linger, () {
        _forget(entry);
        unawaited(_closeWhenOpen(entry));
      });
    }
  }

  /// Hands out no more connections of [hostId]; those that no one holds
  /// close now, the others when their last user releases them.
  void evictHost(String hostId) =>
      _evict((key) => (jsonDecode(key) as List)[0] == hostId);

  /// Hands out no more connections to the server at [address] and [port],
  /// as when its trusted key is forgotten.
  void evictServer(String address, int port) {
    final entry = KnownHosts.entryOf(address, port);
    _evict((key) {
      final k = jsonDecode(key) as List;
      return KnownHosts.entryOf(k[1] as String, k[2] as int) == entry;
    });
  }

  void _evict(bool Function(String key) which) {
    for (final entry in [..._entries.values]) {
      if (!which(entry.key)) continue;
      _forget(entry);
      if (entry.holders == 0) unawaited(_closeWhenOpen(entry));
    }
  }

  /// Hands [entry] out no more.
  void _forget(_Entry entry) {
    if (identical(_entries[entry.key], entry)) _entries.remove(entry.key);
    entry.linger?.cancel();
    entry.linger = null;
  }

  /// Closes the connection of [entry], once its login is done; a failed
  /// login left nothing to close.
  Future<void> _closeWhenOpen(_Entry entry) async {
    try {
      _close(await entry.client);
    } catch (_) {}
  }
}

/// A stalled socket may fail its close: no one waits for it.
void _close(SSHClient client) =>
    unawaited(client.close().catchError((Object _) {}));

class _Entry {
  _Entry(this.key);

  final String key;
  late final Future<SSHClient> client;
  var holders = 0;
  Timer? linger;

  /// The login is done.
  var ready = false;

  /// Lingered through a [SshPool.wake]: it answers a ping before it is
  /// handed out; [check] is that ping.
  var suspect = false;
  Future<void>? check;
}
