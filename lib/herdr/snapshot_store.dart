import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../ssh/host.dart';
import 'api/herdr_client.dart';
import 'api/json_fields.dart';
import 'herdr_connection.dart';

/// A snapshot of a host's session saved by an earlier herdr screen, and
/// the time its link was last known live with it.
typedef SavedSnapshot = ({HerdrSnapshot snapshot, DateTime at});

/// The last snapshot of each host's session, one file per host under
/// [dir], so that the herdr screen shows its lists at once, dimmed and
/// read-only, until its link is live (see [HerdrConnection.saved]).
///
/// Only the UI isolate's screens use it: the watchers never read it, so a
/// saved status can never raise an alert. It keeps what the lists show:
/// spaces, tabs, panes and agents, without the agents' sessions or turns.
///
/// It is a cache, not a store of record: a file that does not read, or
/// was saved by another version or for a host that changed since, is
/// deleted and counts as none. Calls for one host run in order.
class SnapshotStore {
  SnapshotStore(this.dir);

  final Directory dir;

  /// Bumped when what is saved changes: older files are dropped.
  static const version = 1;

  /// A larger file counts as none.
  static const maxBytes = 1024 * 1024;

  /// Files from this size on are decoded on another isolate.
  static const offIsolateBytes = 256 * 1024;

  final _queues = <String, Future<void>>{};

  /// The snapshot last saved for each host, as saved, so that one that did
  /// not change is not written again.
  final _written = <String, String>{};

  /// Hosts whose lists are deleted and saved no more, as after a
  /// disconnect, until [remember]: a screen that closes later must not
  /// save them again.
  final _forgotten = <String>{};

  /// What the snapshot of [host] depends on: a host edited in any of it
  /// shows another server's session, or another session.
  static String keyOf(Host host) => jsonEncode([
    host.address,
    host.port,
    host.user,
    host.herdrKind.name,
    host.herdrSession,
    host.herdrSocket,
  ]);

  /// The host ids that name a file; the app makes hex ones.
  static final _hostId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  File _file(String hostId) => File('${dir.path}/$hostId.json');

  /// Runs [op] after the calls for [hostId] before it.
  Future<T> _queued<T>(String hostId, Future<T> Function() op) {
    final result = (_queues[hostId] ?? Future.value()).then((_) => op());
    final done = result.then<void>((_) {}, onError: (Object _) {});
    _queues[hostId] = done;
    unawaited(
      done.whenComplete(() {
        if (identical(_queues[hostId], done)) _queues.remove(hostId);
      }),
    );
    return result;
  }

  /// The snapshot saved for [host]; null when there is none it can use.
  Future<SavedSnapshot?> load(Host host) => _queued(host.id, () async {
    if (!_hostId.hasMatch(host.id)) return null;
    final file = _file(host.id);
    try {
      if (!await file.exists()) return null;
      final size = await file.length();
      if (size > maxBytes) throw FormatException('$size bytes');
      final text = await file.readAsString();
      final key = keyOf(host);
      final saved = text.length < offIsolateBytes
          ? decodeSavedSnapshot(text, key)
          : await _decodeOffIsolate(text, key);
      if (saved == null) {
        _written.remove(host.id);
        await file.delete();
      }
      return saved;
    } catch (e) {
      debugPrint('shellherd: cannot read the saved lists of ${host.label}: $e');
      _written.remove(host.id);
      try {
        await file.delete();
      } catch (_) {}
      return null;
    }
  });

  /// Saves [snapshot] for [host], as live at [at]. With [always] false, a
  /// snapshot the same as the last one saved is not written again. A
  /// failure is only logged: the file before stays.
  Future<void> save(
    Host host,
    HerdrSnapshot snapshot,
    DateTime at, {
    bool always = false,
  }) => _queued(host.id, () async {
    if (!_hostId.hasMatch(host.id) || _forgotten.contains(host.id)) return;
    final lists = jsonEncode(savedSnapshotToJson(snapshot));
    if (!always && _written[host.id] == lists) return;
    final file = _file(host.id);
    final tmp = File('${file.path}.$pid.${_random.nextInt(1 << 32)}.tmp');
    try {
      await dir.create(recursive: true);
      await tmp.writeAsString(
        '{"v":$version,"key":${jsonEncode(keyOf(host))},'
        '"at":${at.millisecondsSinceEpoch},"snapshot":$lists}',
        flush: true,
      );
      await tmp.rename(file.path);
      _written[host.id] = lists;
    } catch (e) {
      debugPrint('shellherd: cannot save the lists of ${host.label}: $e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  });

  /// Deletes what is saved for [hostId], after the calls before it, and
  /// saves nothing more for it until [remember]. Throws when the file
  /// stays.
  Future<void> forget(String hostId) {
    _forgotten.add(hostId);
    return _delete(hostId);
  }

  /// Saves the lists of [hostId] again, as when the user opens it.
  void remember(String hostId) => _forgotten.remove(hostId);

  Future<void> _delete(String hostId) => _queued(hostId, () async {
    _written.remove(hostId);
    if (!_hostId.hasMatch(hostId)) return;
    final file = _file(hostId);
    if (await file.exists()) await file.delete();
  });

  static final _random = Random();
}

/// [decodeSavedSnapshot] on another isolate. Top level, so that the closure
/// holds only [text] and [key], not the store.
Future<SavedSnapshot?> _decodeOffIsolate(String text, String key) =>
    Isolate.run(() => decodeSavedSnapshot(text, key));

/// What a file of [SnapshotStore] in [text] holds; null when it was saved by
/// another version or for another [key]. Throws when it does not read.
SavedSnapshot? decodeSavedSnapshot(String text, String key) {
  final data = jsonDecode(text);
  if (data is! Map<String, Object?>) {
    throw const FormatException('not a JSON object');
  }
  if (data['v'] != SnapshotStore.version || data['key'] != key) return null;
  return (
    snapshot: HerdrSnapshot.fromJson(
      jsonField<Map<String, Object?>>(data, 'snapshot'),
    ),
    at: DateTime.fromMillisecondsSinceEpoch(jsonField<int>(data, 'at')),
  );
}

/// What [SnapshotStore] saves of [s], in herdr's own shape so that
/// [HerdrSnapshot.fromJson] reads it back: the lists' fields only, without
/// the panes' agent sessions, turns and sizes.
Map<String, Object?> savedSnapshotToJson(HerdrSnapshot s) => {
  'version': s.version,
  'protocol': s.protocol,
  'workspaces': [
    for (final w in s.workspaces)
      {
        'workspace_id': w.id,
        'label': w.label,
        'pane_count': w.paneCount,
        'agent_status': w.status.name,
      },
  ],
  'tabs': [
    for (final t in s.tabs)
      {
        'tab_id': t.id,
        'workspace_id': t.workspaceId,
        'label': t.label,
        'pane_count': t.paneCount,
        'agent_status': t.status.name,
      },
  ],
  'panes': [
    for (final p in s.panes)
      {
        'pane_id': p.id,
        'workspace_id': p.workspaceId,
        'tab_id': p.tabId,
        'agent_status': p.status.name,
        'agent': ?p.agent,
        'display_agent': ?p.displayAgent,
        'title': ?p.title,
        'label': ?p.label,
        'cwd': ?p.cwd,
        'terminal_title_stripped': ?p.terminalTitle,
      },
  ],
  'agents': [
    for (final a in s.agents)
      {
        'pane_id': a.paneId,
        'workspace_id': a.workspaceId,
        'tab_id': a.tabId,
        'agent_status': a.status.name,
        'name': ?a.name,
        'agent': ?a.agent,
        'display_agent': ?a.displayAgent,
        'title': ?a.title,
        Agent.blockedKindField: ?a.blockedKind?.name,
        Agent.statusMsField: ?a.since?.millisecondsSinceEpoch,
        if (a.pinned) 'pinned': true,
      },
  ],
};

/// Shows a saved snapshot on [connection] until its link is live, and
/// saves each snapshot of the link to [store], [quiet] after the last
/// change, but no later than [longest] after the first unsaved one, so
/// that busy agents cannot hold the save back; and once more as of then
/// when [dispose] comes while live.
class SnapshotSaver {
  SnapshotSaver(
    this._store,
    this._host,
    this._connection, {
    this.quiet = const Duration(seconds: 5),
    this.longest = const Duration(seconds: 30),
  }) {
    _connection.snapshot.addListener(_changed);
    unawaited(_load());
  }

  final SnapshotStore _store;
  final Host _host;
  final HerdrConnection _connection;
  final Duration quiet;
  final Duration longest;
  Timer? _timer;

  /// Set by the first change after a save; not restarted by later ones.
  Timer? _deadline;
  var _stopped = false;

  Future<void> _load() async {
    final saved = await _store.load(_host);
    // A late file read: the link may be live by now.
    if (_stopped || saved == null || _connection.snapshot.value != null) {
      return;
    }
    _connection.saved.value = saved;
  }

  void _changed() {
    if (_stopped || _connection.snapshot.value == null) return;
    _timer?.cancel();
    _timer = Timer(quiet, _saveDue);
    _deadline ??= Timer(longest, _saveDue);
  }

  void _saveDue() {
    _timer?.cancel();
    _timer = null;
    _deadline?.cancel();
    _deadline = null;
    _save(_asOf());
  }

  /// When the snapshot was last known current: now while the link is live.
  DateTime _asOf() => _connection.state.value is LinkLive
      ? DateTime.now()
      : _connection.snapshotAt ?? DateTime.now();

  void _save(DateTime at, {bool always = false}) {
    final snapshot = _connection.snapshot.value;
    if (snapshot == null) return;
    unawaited(_store.save(_host, snapshot, at, always: always));
  }

  void _stop() {
    if (_stopped) return;
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    _deadline?.cancel();
    _deadline = null;
    _connection.snapshot.removeListener(_changed);
  }

  /// Saves the snapshot once more if the link is live, or if a save waits,
  /// and stops. Call before the connection is disposed.
  void dispose() {
    if (_stopped) return;
    final waiting = _timer != null;
    final live = _connection.state.value is LinkLive;
    _stop();
    if (live) {
      _save(DateTime.now(), always: true);
    } else if (waiting) {
      _save(_asOf());
    }
  }
}
