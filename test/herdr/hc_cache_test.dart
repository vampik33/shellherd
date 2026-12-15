import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_cache.dart';
import 'package:shellherd/herdr/transcript/claude_sessions.dart';

import '../support/fake_hc.dart';
import '../support/poll.dart';

const _settle = Duration(milliseconds: 40);

void main() {
  late FakeHc hc;
  late HcClient client;
  late HcCache cache;
  late List<HerdrSnapshot> published;

  Future<HcCache> start({
    Duration stallAfter = const Duration(minutes: 1),
    ValueListenable<bool>? paused,
  }) async {
    cache = HcCache(
      client,
      onSnapshot: published.add,
      debounce: const Duration(milliseconds: 5),
      stallAfter: stallAfter,
      paused: paused,
    );
    await cache.start();
    return cache;
  }

  setUp(() async {
    hc = FakeHc();
    client = await hc.connect();
    published = [];
  });
  tearDown(() async {
    await cache.close();
    await client.close();
  });

  test('subscribes first, then publishes the first snapshot', () async {
    await start();
    expect(hc.methods.take(2), ['hello', 'events.subscribe']);
    expect(hc.methods.skip(2).toSet(), {'terminal.list', 'doc.get'});
    expect(published.single.panes.single.id, 't1');
  });

  test('a burst of events gives one new snapshot', () async {
    await start();
    hc.terminals = [...hc.terminals, hcTerminal('t2')];
    hc.note('event');
    hc.note('event');
    hc.note('event');
    await until(() => published.length == 2, 'a second snapshot');
    await Future<void>.delayed(_settle);
    expect(published, hasLength(2));
    expect(hc.count('terminal.list'), 2);
  });

  test('a fell-behind notice reads again; a heartbeat does not', () async {
    await start();
    hc.note('heartbeat');
    await Future<void>.delayed(_settle);
    expect(published, hasLength(1));
    hc.note('missed');
    await until(() => published.length == 2, 'a second snapshot');
  });

  test('an event during a read brings another read', () async {
    await start();
    final hold = hc.holdLists = Completer<void>();
    hc.note('event');
    await until(() => hc.count('terminal.list') == 2, 'the second read');
    hc.note('event');
    hc.holdLists = null;
    hold.complete();
    await until(() => published.length == 3, 'a third snapshot');
  });

  test('silence past stallAfter loses the link', () async {
    await start(stallAfter: const Duration(milliseconds: 60));
    expect(await cache.lost, isA<HerdrTimeoutException>());
  });

  test('heartbeats keep the link', () async {
    // Past the deadline in all, with 800 ms to spare for each beat.
    await start(stallAfter: const Duration(seconds: 1));
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      hc.note('heartbeat');
    }
    expect(lost, isFalse);
  });

  test('silence while paused loses nothing', () async {
    final paused = ValueNotifier(true);
    await start(stallAfter: const Duration(milliseconds: 60), paused: paused);
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    hc.note('heartbeat');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(lost, isFalse);
  });

  test('a pause stops the deadline; a resume starts it again', () async {
    final paused = ValueNotifier(false);
    await start(stallAfter: const Duration(seconds: 1), paused: paused);
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    paused.value = true;
    // Past the deadline set before the pause.
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(lost, isFalse, reason: 'silence while paused');
    paused.value = false;
    expect(await cache.lost, isA<HerdrTimeoutException>());
  });

  test(
    'a paused first read cannot complete startup without a snapshot',
    () async {
      await client.close();
      client = await hc.connect(timeout: const Duration(milliseconds: 100));
      hc.silent.add('terminal.list');
      await expectLater(
        start(paused: ValueNotifier(true)),
        throwsA(isA<HerdrTimeoutException>()),
      );
      expect(hc.count('terminal.list'), 1);
      expect(published, isEmpty);
    },
  );

  test('a read that times out loses the link', () async {
    await client.close();
    client = await hc.connect(timeout: const Duration(milliseconds: 100));
    await start();
    hc.holdLists = Completer<void>();
    hc.note('event');
    expect(await cache.lost, isA<HerdrTimeoutException>());
  });

  test('a read that times out across a pause is read again once it '
      'ends', () async {
    await client.close();
    client = await hc.connect(timeout: const Duration(milliseconds: 100));
    final paused = ValueNotifier(false);
    await start(paused: paused);
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    final hold = hc.holdLists = Completer<void>();
    hc.note('event');
    await until(() => hc.count('terminal.list') == 2, 'the read');
    paused.value = true;
    // Past the read's deadline, as on a thaw.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(lost, isFalse);
    expect(hc.count('terminal.list'), 2, reason: 'no read while paused');
    hc.holdLists = null;
    hold.complete();
    paused.value = false;
    await until(() => published.length == 2, 'the read again');
    expect(hc.count('terminal.list'), 3);
    expect(lost, isFalse);
  });

  test('a read that times out after a pause that ended during it is read '
      'again', () async {
    await client.close();
    client = await hc.connect(timeout: const Duration(seconds: 1));
    final paused = ValueNotifier(false);
    await start(paused: paused);
    final hold = hc.holdLists = Completer<void>();
    hc.note('event');
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    await until(() => hc.count('terminal.list') == 2, 'the read');
    // Only that read is held.
    hc.holdLists = null;
    paused
      ..value = true
      ..value = false;
    // Past its deadline, and well before that of the read again, which
    // waits behind it on the channel.
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    hold.complete();
    await until(() => published.length == 2, 'the read again');
    expect(lost, isFalse);
  });

  test('a close lets go of the pause', () async {
    final paused = _Paused();
    await start(paused: paused);
    expect(paused.listened, isTrue);
    await cache.close();
    expect(paused.listened, isFalse);
  });

  test('the end of the subscription loses the link', () async {
    await start();
    hc.subscriptions.single.end();
    expect(await cache.lost, isA<HerdrConnectionClosedException>());
  });

  test('the end of the request channel loses the link', () async {
    await start();
    hc.dialer.channels.first.end();
    expect(await cache.lost, isA<HerdrConnectionClosedException>());
  });

  test('a failed read loses the link', () async {
    await start();
    hc.errors['doc.get'] = ['unavailable'];
    hc.note('event');
    expect(await cache.lost, isA<HerdrApiException>());
  });

  test('a failed first read fails start', () async {
    hc.errors['terminal.list'] = ['unavailable'];
    await expectLater(start(), throwsA(isA<HerdrApiException>()));
  });

  test('after close nothing is published', () async {
    await start();
    await cache.close();
    hc.note('event');
    await Future<void>.delayed(_settle);
    expect(published, hasLength(1));
  });

  group('Claude Code sessions', () {
    const id1 = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
    const id2 = '142989e8-15e1-4adb-9046-7d45cb8b3666';
    late List<List<int>> lookups;
    late Map<int, String> files;

    Future<Map<int, String>> lookup(List<int> pids) async {
      lookups.add(pids);
      return {for (final p in pids) p: ?files[p]};
    }

    String? sessionOf(String pane) => published.last.panes
        .singleWhere((p) => p.id == pane)
        .agentSession
        ?.transcript
        ?.id;

    setUp(() {
      lookups = [];
      files = {7: id1};
      hc.terminals = [
        hcTerminal(
          't1',
          labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
          status: {'state': 'idle', 'app': 'claude-code'},
          pid: 7,
        ),
        hcTerminal(
          't2',
          labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
          pid: 8,
        ),
      ];
      hc.layout = {
        'spaces': [
          hcSpace('s1', [
            hcTab('b1', ['t1', 't2']),
          ]),
        ],
      };
    });

    test(
      'a found session comes in a new snapshot; /clear in a later one',
      () async {
        cache = HcCache(
          client,
          onSnapshot: published.add,
          debounce: const Duration(milliseconds: 5),
          claudeSessions: lookup,
          sessionRefresh: const Duration(milliseconds: 50),
        );
        await cache.start();
        await until(() => sessionOf('t1') == id1, 'the session');
        expect(lookups.first, [7], reason: 'only the Claude Code pane');
        expect(sessionOf('t2'), isNull);
        files[7] = id2;
        await until(() => sessionOf('t1') == id2, 'the new session');
      },
    );

    test('a Claude Code pane without a usable pid does not stop the lookup '
        'of the others', () async {
      hc.terminals = [
        ...hc.terminals,
        for (final (address, pid) in [('t3', 0), ('t4', -1)])
          hcTerminal(
            address,
            labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
            status: {'state': 'idle', 'app': 'claude-code'},
            pid: pid,
          ),
      ];
      cache = HcCache(
        client,
        onSnapshot: published.add,
        debounce: const Duration(milliseconds: 5),
        // As the SSH lookup does: its command refuses a pid that is not
        // one.
        claudeSessions: (pids) async {
          claudeSessionsCommand(pids);
          return lookup(pids);
        },
        sessionRefresh: const Duration(milliseconds: 50),
      );
      await cache.start();
      await until(() => sessionOf('t1') == id1, 'the session');
      expect(lookups.first, [7]);
      expect(sessionOf('t3'), isNull);
      expect(sessionOf('t4'), isNull);
    });

    test('a Codex pane gets its session from the Codex lookup', () async {
      const codexId = '01a22ba5-ff88-7fe3-8ab3-c1e081b3acde';
      hc.terminals = [
        ...hc.terminals,
        hcTerminal(
          't3',
          labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
          status: {'state': 'idle', 'app': 'codex'},
          pid: 9,
        ),
      ];
      final codexLookups = <List<int>>[];
      cache = HcCache(
        client,
        onSnapshot: published.add,
        debounce: const Duration(milliseconds: 5),
        claudeSessions: lookup,
        codexSessions: (pids) async {
          codexLookups.add(pids);
          return {for (final p in pids) p: codexId};
        },
        sessionRefresh: const Duration(minutes: 1),
      );
      await cache.start();
      await until(
        () => sessionOf('t1') == id1 && sessionOf('t3') == codexId,
        'both sessions',
      );
      expect(lookups, [
        [7],
      ], reason: 'only the Claude Code pane');
      expect(codexLookups, [
        [9],
      ], reason: 'only the Codex pane');
      final t3 = published.last.panes.singleWhere((p) => p.id == 't3');
      expect(t3.agentSession?.transcript?.kind, AgentKind.codex);
      expect(sessionOf('t2'), isNull);
    });

    test('without a lookup no pane has a session', () async {
      await start();
      await Future<void>.delayed(_settle);
      final panes = published.last.panes;
      expect(panes.map((p) => p.id), ['t1', 't2']);
      expect(panes.map((p) => p.agentSession), everyElement(isNull));
    });
  });
}

class _Paused extends ValueNotifier<bool> {
  _Paused() : super(false);

  bool get listened => hasListeners;
}
