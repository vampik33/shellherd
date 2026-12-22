/// SnapshotStore and SnapshotSaver: the lists of a host's last herdr
/// screen, saved to disk and shown until the link is live.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/snapshot_store.dart';
import 'package:shellherd/ssh/host.dart';

import '../support/fake_herdr.dart';
import '../support/fake_snapshots.dart';
import '../support/poll.dart';

Host _host({
  String id = 'h1',
  String address = 'pc',
  int port = 22,
  String user = 'me',
  HerdrKind kind = HerdrKind.herdrApp,
  String? session,
  String? socket,
}) => Host(
  id: id,
  label: 'box',
  address: address,
  port: port,
  user: user,
  auth: SshAuth.tailscale,
  herdrKind: kind,
  herdrSession: session,
  herdrSocket: socket,
);

final _statuses = AgentStatus.values;

/// A random snapshot, with fields the store drops set too.
HerdrSnapshot _randomSnapshot(Random r) {
  String? maybe(String s) => r.nextBool() ? '$s${r.nextInt(1000)} ✓ "q"' : null;
  AgentStatus status() => _statuses[r.nextInt(_statuses.length)];
  final spaces = [
    for (var i = 0; i < r.nextInt(4); i++)
      Workspace(id: 'w$i', label: 'space $i', paneCount: r.nextInt(5), status: status()),
  ];
  final tabs = [
    for (var i = 0; i < r.nextInt(6); i++)
      Tab(id: 't$i', workspaceId: 'w${r.nextInt(4)}', label: 'tab $i', paneCount: r.nextInt(5), status: status()),
  ];
  final panes = [
    for (var i = 0; i < r.nextInt(8); i++)
      Pane(
        id: 'w1:p$i',
        workspaceId: 'w1',
        tabId: 't${r.nextInt(3)}',
        status: status(),
        agent: maybe('claude'),
        displayAgent: maybe('Claude Code'),
        title: maybe('title'),
        label: maybe('label'),
        cwd: maybe('/srv/'),
        terminalTitle: maybe('vim'),
        turn: r.nextBool() ? r.nextInt(9) : null,
        agentSession: r.nextBool()
            ? const AgentSession(agent: 'claude', kind: AgentSessionKind.id, value: 's1')
            : null,
      ),
  ];
  final agents = [
    for (var i = 0; i < r.nextInt(6); i++)
      Agent(
        paneId: 'w1:p$i',
        workspaceId: 'w1',
        tabId: 't0',
        status: status(),
        name: maybe('name'),
        agent: maybe('codex'),
        displayAgent: maybe('Codex CLI'),
        title: maybe('Allow?'),
        blockedKind: r.nextBool()
            ? BlockedKind.values[r.nextInt(BlockedKind.values.length)]
            : null,
        since: r.nextBool()
            ? DateTime.fromMillisecondsSinceEpoch(1 + r.nextInt(1 << 30))
            : null,
        pinned: r.nextBool(),
      ),
  ];
  return HerdrSnapshot(
    version: '0.${r.nextInt(20)}',
    protocol: r.nextInt(30),
    workspaces: spaces,
    tabs: tabs,
    panes: panes,
    agents: agents,
    paneSizes: {'w1:p0': const PaneSize(80, 24)},
  );
}

/// The fields of [s] the lists use, comparable: the models have no ==.
Object _lists(HerdrSnapshot s) => [
  s.version,
  s.protocol,
  [for (final w in s.workspaces) [w.id, w.label, w.paneCount, w.status]],
  [for (final t in s.tabs) [t.id, t.workspaceId, t.label, t.paneCount, t.status]],
  [
    for (final p in s.panes)
      [p.id, p.workspaceId, p.tabId, p.status, p.agent, p.displayAgent, p.title, p.label, p.cwd, p.terminalTitle],
  ],
  [
    for (final a in s.agents)
      [a.paneId, a.workspaceId, a.tabId, a.status, a.name, a.agent, a.displayAgent, a.title, a.blockedKind, a.since, a.pinned],
  ],
];

void main() {
  late Directory dir;
  late SnapshotStore store;
  late List<String> logs;
  late DebugPrintCallback print;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('shellherd-snapshots-');
    store = SnapshotStore(Directory('${dir.path}/snapshots'));
    logs = [];
    print = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
  });
  tearDown(() async {
    debugPrint = print;
    await dir.delete(recursive: true);
  });

  File fileOf(String id) => File('${dir.path}/snapshots/$id.json');
  final at = DateTime(2026, 12, 1, 12, 4);
  final snapshot = HerdrSnapshot.fromJson(fakeSnapshot(
    workspaces: [fakeWorkspace('w1', 1, 'api', 'blocked')],
    tabs: [fakeTab('w1', 'server', 'blocked')],
    panes: [fakePane('w1:p1', 'w1', 'blocked', {'agent': 'claude', 'cwd': '/srv/api'})],
    agents: [fakeAgent('w1:p1', 'w1', 'blocked', {'agent': 'claude', 'title': 'Allow edit?'})],
  ));

  group('the saved shape', () {
    test('property: what the lists show reads back the same; sessions, '
        'turns and sizes are not saved', () {
      for (var seed = 0; seed < 200; seed++) {
        final s = _randomSnapshot(Random(seed));
        final json = jsonEncode(savedSnapshotToJson(s));
        final back = HerdrSnapshot.fromJson(
          jsonDecode(json) as Map<String, Object?>,
        );
        expect(_lists(back), _lists(s), reason: 'seed $seed');
        expect(back.panes.map((p) => p.agentSession), everyElement(isNull));
        expect(back.panes.map((p) => p.turn), everyElement(isNull));
        expect(back.paneSizes, isEmpty);
        expect(json, isNot(contains('agent_session')));
      }
    });
  });

  group('SnapshotStore', () {
    test('saves and loads the lists and the time', () async {
      final host = _host();
      expect(await store.load(host), isNull);
      await store.save(host, snapshot, at);
      final saved = (await store.load(host))!;
      expect(saved.at, at);
      expect(_lists(saved.snapshot), _lists(snapshot));
      expect(logs, isEmpty);
    });

    test('a host edited in what its session depends on loads nothing, and '
        'its file goes, with no log', () async {
      for (final other in [
        _host(address: 'pc2'),
        _host(port: 2222),
        _host(user: 'you'),
        _host(kind: HerdrKind.herdr),
        _host(session: 'work'),
        _host(socket: '/run/x.sock'),
      ]) {
        await store.save(_host(), snapshot, at, always: true);
        expect(await store.load(other), isNull, reason: SnapshotStore.keyOf(other));
        expect(fileOf('h1').existsSync(), isFalse);
      }
      expect(logs, isEmpty);
    });

    test('lists dropped by a load are saved again, though the same', () async {
      await store.save(_host(), snapshot, at);
      final edited = _host(address: 'pc2');
      expect(await store.load(edited), isNull);
      expect(fileOf('h1').existsSync(), isFalse);
      await store.save(edited, snapshot, at);
      expect((await store.load(edited))!.at, at);

      fileOf('h1').writeAsStringSync('{');
      expect(await store.load(edited), isNull);
      await store.save(edited, snapshot, at);
      expect(fileOf('h1').existsSync(), isTrue);
    });

    test('another version loads nothing, and its file goes', () async {
      await store.save(_host(), snapshot, at);
      final file = fileOf('h1');
      final data = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      file.writeAsStringSync(jsonEncode({...data, 'v': SnapshotStore.version + 1}));
      expect(await store.load(_host()), isNull);
      expect(file.existsSync(), isFalse);
    });

    for (final (name, text) in [
      ('not JSON', '{"v":1,'),
      ('empty', ''),
      ('an array', '[]'),
      ('a snapshot that does not read', '{"v":1,"key":${jsonEncode(SnapshotStore.keyOf(_host()))},"at":0,"snapshot":{"version":1}}'),
      ('no time', '{"v":1,"key":${jsonEncode(SnapshotStore.keyOf(_host()))},"snapshot":{}}'),
    ]) {
      test('a file that is $name loads nothing, goes, and is logged once', () async {
        final file = fileOf('h1')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(text);
        expect(await store.load(_host()), isNull);
        expect(file.existsSync(), isFalse);
        expect(logs, hasLength(1));
        expect(logs.single, contains('cannot read the saved lists'));
      });
    }

    test('a file past the cap loads nothing', () async {
      final file = fileOf('h1')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(' ' * (SnapshotStore.maxBytes + 1));
      expect(await store.load(_host()), isNull);
      expect(file.existsSync(), isFalse);
    });

    test('a large file reads on another isolate', () async {
      final many = HerdrSnapshot(
        version: '1',
        protocol: 1,
        workspaces: const [],
        tabs: const [],
        panes: [
          for (var i = 0; i < 3000; i++)
            Pane(id: 'w1:p$i', workspaceId: 'w1', tabId: 't1', status: AgentStatus.idle, cwd: '/srv/${'x' * 60}'),
        ],
        agents: const [],
      );
      await store.save(_host(), many, at);
      expect(fileOf('h1').lengthSync(), greaterThan(SnapshotStore.offIsolateBytes));
      expect((await store.load(_host()))!.snapshot.panes, hasLength(3000));
    });

    test('the same lists are not written again unless always', () async {
      final host = _host();
      await store.save(host, snapshot, at);
      fileOf('h1').deleteSync();
      await store.save(host, snapshot, at.add(const Duration(minutes: 1)));
      expect(fileOf('h1').existsSync(), isFalse);
      await store.save(host, snapshot, at.add(const Duration(minutes: 2)), always: true);
      expect((await store.load(host))!.at, at.add(const Duration(minutes: 2)));
    });

    test('a failed save keeps the file before, and logs', () async {
      final host = _host();
      await store.save(host, snapshot, at);
      final folder = Directory('${dir.path}/snapshots');
      await Process.run('chmod', ['500', folder.path]);
      addTearDown(() => Process.run('chmod', ['700', folder.path]));
      final other = HerdrSnapshot.fromJson(fakeSnapshot(workspaces: [fakeWorkspace('w9', 9, 'other', 'idle')]));
      await store.save(host, other, at.add(const Duration(minutes: 1)));
      await Process.run('chmod', ['700', folder.path]);
      expect(logs.single, contains('cannot save the lists'));
      final saved = (await store.load(host))!;
      expect(saved.at, at);
      expect(folder.listSync().map((e) => e.path), [fileOf('h1').path]);
    });

    test('forget deletes after the saves before it, and nothing is saved '
        'until remember', () async {
      final host = _host();
      unawaited(store.save(host, snapshot, at));
      await store.forget('h1');
      expect(fileOf('h1').existsSync(), isFalse);
      await store.save(host, snapshot, at, always: true);
      expect(fileOf('h1').existsSync(), isFalse);
      store.remember('h1');
      await store.save(host, snapshot, at);
      expect(fileOf('h1').existsSync(), isTrue, reason: 'saved again');
    });

    test('a host id that names no file saves and loads nothing', () async {
      final host = _host(id: '../x');
      await store.save(host, snapshot, at);
      expect(await store.load(host), isNull);
      expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
    });
  });

  group('SnapshotSaver', () {
    late List<Completer<FakeLink>> opens;
    late HerdrConnection link;

    setUp(() {
      opens = [];
      link = HerdrConnection(
        () async {
          final next = Completer<FakeLink>();
          opens.add(next);
          return (await next.future).open;
        },
        backoff: (_) => const Duration(minutes: 1),
        debounce: const Duration(milliseconds: 1),
      );
    });

    Map<String, Object?> session(String label) => fakeSnapshot(
      workspaces: [fakeWorkspace('w1', 1, label, 'idle')],
    );

    test('shows the saved lists until the first live snapshot, which '
        'clears them', () async {
      await store.save(_host(), snapshot, at);
      final saver = SnapshotSaver(store, _host(), link, quiet: const Duration(days: 1));
      link.connect();
      await until(() => link.saved.value != null, 'the saved lists');
      expect(link.saved.value!.at, at);
      expect(link.snapshot.value, isNull, reason: 'no state of the link');
      await until(() => opens.isNotEmpty, 'the open');
      opens.single.complete(FakeLink(session('live')));
      await until(() => link.state.value is LinkLive, 'live');
      expect(link.saved.value, isNull);
      expect(link.snapshot.value!.workspaces.single.label, 'live');
      saver.dispose();
      link.dispose();
      // The save as the screen closes, before the folder goes.
      await store.load(_host());
    });

    test('a file read that ends after the link is live shows nothing', () async {
      final slow = _SlowStore(Directory('${dir.path}/snapshots'));
      await slow.save(_host(), snapshot, at);
      final saver = SnapshotSaver(slow, _host(), link, quiet: const Duration(days: 1));
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      opens.single.complete(FakeLink(session('live')));
      await until(() => link.state.value is LinkLive, 'live');
      slow.release.complete();
      await slow.loaded.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(link.saved.value, isNull);
      saver.dispose();
      link.dispose();
      await slow.load(_host());
    });

    test('saves the snapshot once it is quiet, and nothing when the link '
        'goes down', () async {
      final saver = SnapshotSaver(store, _host(), link, quiet: const Duration(milliseconds: 50));
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      final fake = FakeLink(session('first'));
      opens.single.complete(fake);
      await until(() => fileOf('h1').existsSync(), 'the save');
      final before = DateTime.now();
      expect((await store.load(_host()))!.snapshot.workspaces.single.label, 'first');
      fileOf('h1').deleteSync();
      fake.done.complete();
      await until(() => link.state.value is LinkReconnecting, 'down');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(fileOf('h1').existsSync(), isFalse);
      expect(link.snapshotAt, isNotNull);
      expect(link.snapshotAt!.isBefore(before), isFalse);
      saver.dispose();
      link.dispose();
    });

    test('lists that change more often than quiet are saved within the '
        'longest wait', () async {
      final saver = SnapshotSaver(
        store,
        _host(),
        link,
        quiet: const Duration(milliseconds: 200),
        longest: const Duration(milliseconds: 400),
      );
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      final fake = FakeLink(session('0'));
      opens.single.complete(fake);
      await until(() => link.state.value is LinkLive, 'live');
      // A change every 50 ms: the quiet save alone would never come.
      var n = 0;
      final changes = Timer.periodic(const Duration(milliseconds: 50), (_) {
        fake.herdr.snapshotJson = session('${++n}');
        fake.herdr.push();
      });
      addTearDown(changes.cancel);
      await until(() => link.snapshot.value!.workspaces.single.label != '0', 'a change');
      await until(() => fileOf('h1').existsSync(), 'the save within the longest wait');
      expect(changes.isActive, isTrue);
      changes.cancel();
      saver.dispose();
      link.dispose();
      await store.load(_host());
    });

    test('a screen that closes while live saves the lists as of then, '
        'though they did not change', () async {
      final saver = SnapshotSaver(store, _host(), link, quiet: const Duration(milliseconds: 10));
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      opens.single.complete(FakeLink(session('live')));
      await until(() => link.state.value is LinkLive, 'live');
      await until(() => fileOf('h1').existsSync(), 'the quiet save');
      final first = (await store.load(_host()))!.at;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final before = _ms(DateTime.now());
      expect(before.isAfter(first), isTrue);
      saver.dispose();
      link.dispose();
      await until(() => fileOf('h1').existsSync(), 'the save');
      final saved = (await store.load(_host()))!;
      expect(saved.snapshot.workspaces.single.label, 'live');
      expect(saved.at.isBefore(before), isFalse);
    });

    test('a quiet save after the link dropped is as of the drop', () async {
      final saver = SnapshotSaver(store, _host(), link, quiet: const Duration(milliseconds: 300));
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      final fake = FakeLink(session('live'));
      opens.single.complete(fake);
      await until(() => link.state.value is LinkLive, 'live');
      fake.done.complete();
      await until(() => link.state.value is LinkReconnecting, 'down');
      final dropped = _ms(DateTime.now());
      await until(() => fileOf('h1').existsSync(), 'the quiet save');
      expect((await store.load(_host()))!.at.isAfter(dropped), isFalse);
      saver.dispose();
      link.dispose();
    });

    test('a screen that closes while no link was ever live saves nothing', () async {
      final saver = SnapshotSaver(store, _host(), link, quiet: const Duration(milliseconds: 1));
      link.connect();
      await until(() => opens.isNotEmpty, 'the open');
      saver.dispose();
      link.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(fileOf('h1').existsSync(), isFalse);
    });
  });

  test('the connection notes when its snapshot came, and when a live link '
      'that kept it current was closed', () async {
    final fake = FakeLink(fakeSnapshot());
    final start = DateTime.now();
    final link = HerdrConnection(
      () async => fake.open,
      backoff: (_) => const Duration(minutes: 1),
      debounce: const Duration(milliseconds: 1),
    )..connect();
    addTearDown(link.dispose);
    expect(link.snapshotAt, isNull);
    await until(() => link.state.value is LinkLive, 'live');
    expect(link.snapshotAt!.isBefore(start), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final before = DateTime.now();
    link.close();
    expect(link.snapshotAt!.isBefore(before), isFalse);
  });
}

/// [time] to the millisecond, as saved.
DateTime _ms(DateTime time) =>
    DateTime.fromMillisecondsSinceEpoch(time.millisecondsSinceEpoch);

/// A store whose loads wait for [release].
class _SlowStore extends SnapshotStore {
  _SlowStore(super.dir);

  final release = Completer<void>();
  final loaded = Completer<void>();

  @override
  Future<SavedSnapshot?> load(Host host) async {
    await release.future;
    final saved = await super.load(host);
    if (!loaded.isCompleted) loaded.complete();
    return saved;
  }
}
