import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_cache.dart';
import 'package:shellherd/herdr/transcript/claude_sessions.dart';
import 'package:shellherd/herdr/transcript/opencode_session.dart';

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
    OpenCodeSessions? openCodeSessions,
  }) async {
    cache = HcCache(
      client,
      onSnapshot: published.add,
      debounce: const Duration(milliseconds: 5),
      stallAfter: stallAfter,
      paused: paused,
      openCodeSessions: openCodeSessions,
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

  test('subscribes first, then reads the layout and publishes the '
      'terminals the subscription came with', () async {
    await start();
    expect(hc.methods, ['hello', 'events.subscribe', 'doc.get']);
    expect(published.single.panes.single.id, 't1');
  });

  test('a burst of events gives one new snapshot, and asks nothing', () async {
    await start();
    hc.terminals = [
      ...hc.terminals,
      hcTerminal('t2', labels: {'herdr.space': 's1', 'herdr.tab': 'b1'}),
    ];
    hc.publish();
    hc.event('title', terminal: 't1', data: {'title': 'vim'});
    hc.event('foreground', terminal: 't1', data: null);
    await until(() => published.length == 2, 'a second snapshot');
    expect(published.last.panes.map((p) => (p.id, p.title)), [
      ('t1', 'vim'),
      ('t2', null),
    ]);
    // An event after the burst: its snapshot is the next one.
    hc.event('title', terminal: 't2', data: {'title': 'top'});
    await until(() => published.last.pane('t2')?.title == 'top', 'the title');
    expect(published, hasLength(3));
    expect(hc.methods.skip(3), isEmpty, reason: 'no read');
  });

  test('an event changes the pane it names', () async {
    await start();
    hc.event(
      'status',
      terminal: 't1',
      data: {
        'status': {'state': 'blocked', 'app': 'claude-code'},
        'records': const <String, Object?>{},
        'reported': true,
        'status_ms': 5,
      },
    );
    await until(
      () => published.last.pane('t1')?.status == AgentStatus.blocked,
      'the blocked agent',
    );
    expect(published.last.agents.single.paneId, 't1');
    hc.event('status', terminal: 't1', data: {'status': null});
    hc.event(
      'finished',
      terminal: 't1',
      data: {
        'reason': 'exited',
        'exit_code': 0,
        'signal': null,
        'finished_ms': 9,
      },
    );
    await until(() => published.last.panes.isEmpty, 'the pane gone');
    expect(published.last.agents, isEmpty);
  });

  test('a change of the layout reads it again; another document, or one of '
      'another machine, does not', () async {
    await start();
    hc.docChanged(name: 'notes');
    hc.docChanged(machine: 'rohan');
    // An event after them: its snapshot comes once they are applied.
    hc.event('title', terminal: 't1', data: {'title': 'vim'});
    await until(() => published.length == 2, 'the title');
    expect(hc.count('doc.get'), 1);
    hc.layout = {
      'spaces': [
        hcSpace('s1', [
          hcTab('b1', ['t1'], name: 'build'),
        ]),
      ],
    };
    hc.docChanged();
    await until(() => published.length == 3, 'a third snapshot');
    expect(published.last.tabs.single.label, 'build');
    expect(hc.count('doc.get'), 2);
  });

  test('a fell-behind notice brings the terminals and reads the layout '
      'again; a heartbeat does neither', () async {
    await start();
    hc.terminals = [];
    hc.note('heartbeat');
    hc.event('title', terminal: 't1', data: {'title': 'vim'});
    await until(() => published.length == 2, 'the title');
    expect(published.last.panes.single.title, 'vim', reason: 't1 stays');
    expect(hc.count('doc.get'), 1);
    hc.note('missed');
    await until(() => published.length == 3, 'a third snapshot');
    expect(published.last.panes, isEmpty);
    expect(hc.count('doc.get'), 2);
    expect(hc.count('terminal.list'), 0);
  });

  test('an event during a read brings another read', () async {
    await start();
    final hold = hc.holdDocs = Completer<void>();
    hc.docChanged();
    await until(() => hc.count('doc.get') == 2, 'the second read');
    hc.docChanged();
    hc.holdDocs = null;
    hold.complete();
    await until(() => published.length == 3, 'a third snapshot');
    expect(hc.count('doc.get'), 3);
  });

  test('an event during a read is in the snapshot after it', () async {
    await start();
    final hold = hc.holdDocs = Completer<void>();
    hc.docChanged();
    await until(() => hc.count('doc.get') == 2, 'the second read');
    hc.event('title', terminal: 't1', data: {'title': 'vim'});
    hc.holdDocs = null;
    hold.complete();
    await until(
      () => published.last.pane('t1')?.title == 'vim',
      'the new title',
    );
  });

  test('an event that cannot be read loses the link', () async {
    await start();
    hc.event('title', terminal: 't1', data: 'vim');
    expect(await cache.lost, isA<HerdrProtocolException>());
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
      // The first sync reads the layout; the terminals come with the
      // subscription.
      hc.silent.add('doc.get');
      await expectLater(
        start(paused: ValueNotifier(true)),
        throwsA(isA<HerdrTimeoutException>()),
      );
      expect(hc.count('doc.get'), 1);
      expect(published, isEmpty);
    },
  );

  test('a read that times out loses the link', () async {
    await client.close();
    client = await hc.connect(timeout: const Duration(milliseconds: 100));
    await start();
    hc.holdDocs = Completer<void>();
    hc.docChanged();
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
    final hold = hc.holdDocs = Completer<void>();
    hc.docChanged();
    await until(() => hc.count('doc.get') == 2, 'the read');
    paused.value = true;
    // Past the read's deadline, as on a thaw.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(lost, isFalse);
    expect(hc.count('doc.get'), 2, reason: 'no read while paused');
    hc.holdDocs = null;
    hold.complete();
    paused.value = false;
    await until(() => published.length == 2, 'the read again');
    expect(hc.count('doc.get'), 3);
    expect(lost, isFalse);
  });

  test('a read that times out after a pause that ended during it is read '
      'again', () async {
    await client.close();
    client = await hc.connect(timeout: const Duration(seconds: 1));
    final paused = ValueNotifier(false);
    await start(paused: paused);
    final hold = hc.holdDocs = Completer<void>();
    hc.docChanged();
    var lost = false;
    unawaited(cache.lost.then((_) => lost = true));
    await until(() => hc.count('doc.get') == 2, 'the read');
    // Only that read is held.
    hc.holdDocs = null;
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
    hc.docChanged();
    expect(await cache.lost, isA<HerdrApiException>());
  });

  test('a failed first read fails start', () async {
    hc.errors['doc.get'] = ['unavailable'];
    await expectLater(start(), throwsA(isA<HerdrApiException>()));
  });

  test('after close nothing is published', () async {
    await start();
    await cache.close();
    hc.event('title', terminal: 't1', data: {'title': 'vim'});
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

    test('an agent that comes to the front gets its session', () async {
      files[9] = id2;
      cache = HcCache(
        client,
        onSnapshot: published.add,
        debounce: const Duration(milliseconds: 5),
        claudeSessions: lookup,
        sessionRefresh: const Duration(minutes: 1),
      );
      await cache.start();
      await until(() => sessionOf('t1') == id1, 'the first session');
      hc.event(
        'status',
        terminal: 't2',
        data: {
          'status': {'state': 'idle', 'app': 'claude-code'},
        },
      );
      hc.event(
        'foreground',
        terminal: 't2',
        data: {
          'pid': 9,
          'name': 'claude',
          'argv': ['claude'],
          'cwd': '/home/u/work',
        },
      );
      await until(() => sessionOf('t2') == id2, "the new agent's session");
      expect(hc.count('terminal.list'), 0);
    });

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

  group('OpenCode sessions', () {
    const a = 'ses_d77d410e9ffevESYx6uBN9QTaG';
    const b = 'ses_d77d32751ffeqdKWgIs7O75wZI';

    Map<String, Object?> opencode(String address, {int pid = 7, Map<String, Object?>? records}) => {
      ...hcTerminal(
        address,
        labels: {'herdr.space': 's1', 'herdr.tab': 'b1'},
        status: {'state': records == null ? 'idle' : 'working', 'app': 'opencode'},
        pid: pid,
      ),
      'records': ?records,
    };

    TranscriptSession? sessionOf(String pane) => published.last.panes
        .singleWhere((p) => p.id == pane)
        .agentSession
        ?.transcript;

    void status(String state, Map<String, Object?> records) => hc.event(
      'status',
      terminal: 't1',
      data: {
        'status': {'state': state, 'app': 'opencode'},
        'records': records,
      },
    );

    Map<String, Object?> record(String state) => {'app': 'opencode', 'state': state};

    setUp(() {
      hc.terminals = [
        opencode('t1', records: {a: record('working')}),
      ];
      hc.layout = {
        'spaces': [
          hcSpace('s1', [
            hcTab('b1', ['t1']),
          ]),
        ],
      };
    });

    test('a session its records name, kept while it is idle, and the next '
        'one it names', () async {
      await start();
      await until(() => sessionOf('t1')?.id == a, 'the session');
      expect(sessionOf('t1')?.kind, AgentKind.opencode);
      status('idle', {});
      await until(
        () => published.last.pane('t1')?.status == AgentStatus.idle,
        'the idle status',
      );
      expect(sessionOf('t1')?.id, a, reason: 'kept while idle');
      status('blocked', {b: record('blocked')});
      await until(() => sessionOf('t1')?.id == b, 'the next session');
    });

    test('an OpenCode started anew in the terminal has none until it runs', () async {
      await start();
      await until(() => sessionOf('t1')?.id == a, 'the session');
      status('idle', {});
      hc.event(
        'foreground',
        terminal: 't1',
        data: {
          'pid': 8,
          'name': 'opencode',
          'argv': ['opencode'],
          'cwd': '/home/u/work',
        },
      );
      await until(() => sessionOf('t1') == null, 'no session');
      status('working', {b: record('working')});
      await until(() => sessionOf('t1')?.id == b, 'its session');
    });

    test('a cache after a reconnect knows the session of an agent that is '
        'idle, but not of another one in its terminal', () async {
      final sessions = <String, ({int pid, String id})>{};
      await start(openCodeSessions: sessions);
      await until(() => sessionOf('t1')?.id == a, 'the session');
      await cache.close();
      await client.close();
      hc.terminals = [opencode('t1')];
      client = await hc.connect();
      published.clear();
      await start(openCodeSessions: sessions);
      await until(() => published.isNotEmpty, 'a snapshot');
      expect(sessionOf('t1')?.id, a);
      await cache.close();
      await client.close();
      hc.terminals = [opencode('t1', pid: 8)];
      client = await hc.connect();
      published.clear();
      await start(openCodeSessions: sessions);
      await until(() => published.isNotEmpty, 'a snapshot');
      expect(sessionOf('t1'), isNull, reason: 'another process');
    });

    test('one that never ran has none; nor does a terminal of another '
        'machine', () async {
      hc.terminals = [
        opencode('t1'),
        opencode('m1/t2', records: {a: record('working')}),
      ];
      hc.layout = {
        'spaces': [
          hcSpace('s1', [
            hcTab('b1', ['t1', 'm1/t2']),
          ]),
        ],
      };
      await start();
      await Future<void>.delayed(_settle);
      expect(published.last.panes.map((p) => p.id), ['t1', 'm1/t2']);
      expect(published.last.panes.map((p) => p.agentSession), everyElement(isNull));
    });
  });

}

class _Paused extends ValueNotifier<bool> {
  _Paused() : super(false);

  bool get listened => hasListeners;
}
