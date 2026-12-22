import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/notify/notify_control.dart';
import 'package:shellherd/notify/watch_hub.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';

import '../support/fake_herdr.dart';
import '../support/fake_snapshots.dart';
import '../support/poll.dart';
import '../support/recording_notifier.dart';

const _key = HostKey('ssh-ed25519', 'SHA256:x');

Host _host(
  String id, {
  bool notify = true,
  bool disconnected = false,
  String? label,
  HerdrKind kind = HerdrKind.herdr,
}) => Host(
  id: id,
  label: label ?? 'box-$id',
  address: 'box',
  user: 'me',
  keyId: 'k',
  notify: notify,
  disconnected: disconnected,
  herdrKind: kind,
);

/// A session with one workspace "api" and one agent per pane id.
Map<String, Object?> _session(Map<String, String> statuses) => fakeSnapshot(
  workspaces: [fakeWorkspace('w1', 1, 'api', 'idle')],
  tabs: [fakeTab('w1', 'main', 'idle')],
  panes: [
    for (final MapEntry(:key, :value) in statuses.entries)
      fakePane(key, 'w1', value, {'agent': 'claude'}),
  ],
  agents: [
    for (final MapEntry(:key, :value) in statuses.entries)
      fakeAgent(key, 'w1', value, {'agent': 'claude'}),
  ],
);

HerdrSnapshot _snap(Map<String, String> statuses) =>
    HerdrSnapshot.fromJson(_session(statuses));

/// A connection whose links come from [links], in order; each new link
/// serves the session of [session] at the time it opens.
class _Links {
  _Links(this.session);

  Map<String, String> session;
  final opened = <FakeLink>[];
  Object? failWith;

  /// The links asked for, opened or not.
  var attempts = 0;

  HerdrConnection connection() => HerdrConnection(
    () async {
      attempts++;
      if (failWith case final error?) throw error;
      final link = FakeLink(_session(session));
      opened.add(link);
      return link.open;
    },
    backoff: (_) => const Duration(milliseconds: 1),
    debounce: const Duration(milliseconds: 1),
    refreshEvery: const Duration(minutes: 1),
  );

  /// Changes the session on the open link and tells the watcher.
  void change(Map<String, String> statuses) {
    session = statuses;
    final herdr = opened.last.herdr;
    herdr.snapshotJson = _session(statuses);
    herdr.push('pane_agent_status_changed');
  }
}

/// A [Notifier] whose every call fails, as on a desktop with no
/// notification server.
class _FailingNotifier implements Notifier {
  var shows = 0;
  var cancels = 0;

  @override
  Future<void> show(Host host, AgentAlert alert) async {
    shows++;
    throw StateError('no notification server');
  }

  @override
  Future<void> cancel(String hostId, String paneId) async {
    cancels++;
    throw StateError('no notification server');
  }

  @override
  Future<void> cancelStale(
    String hostId, {
    required Set<String>? Function() keep,
  }) async {
    cancels++;
    throw StateError('no notification server');
  }
}

/// A [RecordingNotifier] whose cancels end only once [gate] completes.
class _HeldCancels extends RecordingNotifier {
  final gate = Completer<void>();

  @override
  Future<void> cancel(String hostId, String paneId) async {
    await super.cancel(hostId, paneId);
    await gate.future;
  }
}

/// What [n] showed, as (host id, pane id, status).
List<(String, String, AgentStatus)> _shown(RecordingNotifier n) => [
  for (final (host, alert) in n.shown) (host.id, alert.paneId, alert.status),
];

void main() {
  group('agentChanges', () {
    test('alerts on a change into blocked or done, with names', () {
      final c = agentChanges(
        {'w1:p1': AgentStatus.working, 'w1:p2': AgentStatus.idle},
        _snap({'w1:p1': 'blocked', 'w1:p2': 'done'}),
      );
      expect(c.cancel, isEmpty);
      expect(
        [for (final a in c.show) (a.paneId, a.status, a.agent, a.where)],
        [
          ('w1:p1', AgentStatus.blocked, 'claude', 'api › main'),
          ('w1:p2', AgentStatus.done, 'claude', 'api › main'),
        ],
      );
    });

    test('two spaces with one tab id each: an alert names its own tab', () {
      final c = agentChanges(
        {'w2:p1': AgentStatus.working},
        HerdrSnapshot.fromJson(
          fakeSnapshot(
            workspaces: [
              fakeWorkspace('w1', 1, 'api', 'idle'),
              fakeWorkspace('w2', 2, 'web', 'blocked'),
            ],
            tabs: [
              {...fakeTab('w1', 'main', 'idle'), 'tab_id': 'b1'},
              {...fakeTab('w2', 'docs', 'blocked'), 'tab_id': 'b1'},
            ],
            agents: [
              {
                ...fakeAgent('w2:p1', 'w2', 'blocked', {'agent': 'claude'}),
                'tab_id': 'b1',
              },
            ],
          ),
        ),
      );
      expect(c.show.single.where, 'web › docs');
    });

    test('an alert carries what a blocked agent waits for and its message; '
        'another kind while still blocked does not alert again', () {
      HerdrSnapshot snap(String status, String? kind) => HerdrSnapshot.fromJson(
        fakeSnapshot(
          workspaces: [fakeWorkspace('w1', 1, 'api', 'idle')],
          tabs: [fakeTab('w1', 'main', 'idle')],
          agents: [
            fakeAgent('w1:p1', 'w1', status, {
              'agent': 'claude',
              'title': 'Apply?',
              'blocked_kind': ?kind,
            }),
          ],
        ),
      );
      final blocked = agentChanges({
        'w1:p1': AgentStatus.working,
      }, snap('blocked', 'permission')).show.single;
      expect(
        (blocked.kind, blocked.message),
        (BlockedKind.permission, 'Apply?'),
      );
      final still = agentChanges({
        'w1:p1': AgentStatus.blocked,
      }, snap('blocked', 'question'));
      expect(still.show, isEmpty);
      expect(still.stay.single.kind, BlockedKind.question);
      final done = agentChanges({
        'w1:p1': AgentStatus.working,
      }, snap('done', 'permission')).show.single;
      expect((done.kind, done.message), (null, 'Apply?'));
    });

    test('a sub-agent never alerts, and counts as gone', () {
      final s = _snap({'w1:p1': 'blocked', 'w1:p2': 'done'});
      final now = HerdrSnapshot(
        version: s.version,
        protocol: s.protocol,
        workspaces: s.workspaces,
        tabs: s.tabs,
        panes: s.panes,
        agents: [
          for (final a in s.agents)
            Agent(
              paneId: a.paneId,
              workspaceId: a.workspaceId,
              tabId: a.tabId,
              status: a.status,
              agent: a.agent,
              subAgent: a.paneId == 'w1:p2',
            ),
        ],
      );
      final c = agentChanges({
        'w1:p1': AgentStatus.working,
        'w1:p2': AgentStatus.blocked,
      }, now);
      expect([for (final a in c.show) a.paneId], ['w1:p1']);
      expect(c.cancel, ['w1:p2']);
    });

    test('does not alert again for the same status', () {
      final c = agentChanges({
        'w1:p1': AgentStatus.blocked,
      }, _snap({'w1:p1': 'blocked'}));
      expect(c.show, isEmpty);
      expect(c.cancel, isEmpty);
    });

    test('alerts on blocked to done, which replaces the notification', () {
      final c = agentChanges({
        'w1:p1': AgentStatus.blocked,
      }, _snap({'w1:p1': 'done'}));
      expect([for (final a in c.show) a.status], [AgentStatus.done]);
      expect(c.cancel, isEmpty);
    });

    test('takes the notification back when the agent moves on or goes', () {
      final c = agentChanges(
        {
          'w1:p1': AgentStatus.blocked,
          'w1:p2': AgentStatus.done,
          'w1:p3': AgentStatus.working,
        },
        _snap({'w1:p1': 'working'}),
      );
      expect(c.show, isEmpty);
      expect(c.cancel, unorderedEquals(['w1:p1', 'w1:p2']));
    });

    test('ignores idle, working and unknown', () {
      final c = agentChanges(
        {},
        _snap({'w1:p1': 'idle', 'w1:p2': 'working', 'w1:p3': 'unknown'}),
      );
      expect(c.show, isEmpty);
    });

    group('a finish reported as idle', () {
      ({
        List<AgentAlert> show,
        List<AgentAlert> stay,
        List<String> cancel,
        Set<String> idleAlerts,
      })
      change(
        Map<String, AgentStatus> before,
        Map<String, String> now, {
        Set<String> idleAlerts = const {},
      }) => agentChanges(
        before,
        _snap(now),
        idleAlerts: idleAlerts,
      );

      test('working to idle alerts as done', () {
        final c = change({'w1:p1': AgentStatus.working}, {'w1:p1': 'idle'});
        expect([for (final a in c.show) (a.paneId, a.status)], [
          ('w1:p1', AgentStatus.done),
        ]);
        expect(c.cancel, isEmpty);
        expect(c.idleAlerts, {'w1:p1'});
      });

      test('stays while the agent stays idle, and does not repeat', () {
        final c = change(
          {'w1:p1': AgentStatus.idle},
          {'w1:p1': 'idle'},
          idleAlerts: {'w1:p1'},
        );
        expect(c.show, isEmpty);
        expect(c.cancel, isEmpty);
        expect(c.idleAlerts, {'w1:p1'});
      });

      test('goes when the agent works again, or goes away', () {
        final c = change(
          {'w1:p1': AgentStatus.idle, 'w1:p2': AgentStatus.idle},
          {'w1:p1': 'working'},
          idleAlerts: {'w1:p1', 'w1:p2'},
        );
        expect(c.show, isEmpty);
        expect(c.cancel, unorderedEquals(['w1:p1', 'w1:p2']));
        expect(c.idleAlerts, isEmpty);
      });

      test('turning done does not alert again', () {
        final c = change(
          {'w1:p1': AgentStatus.idle},
          {'w1:p1': 'done'},
          idleAlerts: {'w1:p1'},
        );
        expect(c.show, isEmpty);
        expect(c.cancel, isEmpty);
        expect(c.idleAlerts, isEmpty);
      });

      test('a block replaces it', () {
        final c = change(
          {'w1:p1': AgentStatus.idle},
          {'w1:p1': 'blocked'},
          idleAlerts: {'w1:p1'},
        );
        expect([for (final a in c.show) a.status], [AgentStatus.blocked]);
        expect(c.cancel, isEmpty);
        expect(c.idleAlerts, isEmpty);
      });

      test('done to idle still means seen on the PC: it goes', () {
        final c = change({'w1:p1': AgentStatus.done}, {'w1:p1': 'idle'});
        expect(c.show, isEmpty);
        expect(c.cancel, ['w1:p1']);
      });

      test('blocked to idle does not alert', () {
        final c = change({'w1:p1': AgentStatus.blocked}, {'w1:p1': 'idle'});
        expect(c.show, isEmpty);
        expect(c.cancel, ['w1:p1']);
      });
    });

    test('a missing workspace or tab leaves only what is known', () {
      final s = HerdrSnapshot.fromJson(
        fakeSnapshot(
          agents: [
            fakeAgent('w9:p1', 'w9', 'blocked', {'name': 'reviewer'}),
          ],
        ),
      );
      final alert = agentChanges({}, s).show.single;
      expect(alert.agent, 'reviewer');
      expect(alert.where, '');
    });
  });

  group('AgentWatcher', () {
    late _Links links;
    late RecordingNotifier notifier;
    late AgentWatcher watcher;

    setUp(() {
      links = _Links({'w1:p1': 'working'});
      notifier = RecordingNotifier();
      watcher = AgentWatcher(
        _host('h'),
        links.connection(),
        notifier: notifier,
        noServerRetry: const Duration(milliseconds: 20),
      )..start();
    });
    tearDown(() => watcher.dispose());

    Future<void> live() => until(
      () => watcher.connection.state.value is LinkLive,
      'the watcher to go live',
    );

    /// Sends [event] and waits for the snapshot it brings, which the
    /// watcher, listening first, has seen by then.
    Future<void> nextSnapshot(void Function() event) async {
      var seen = false;
      void see() => seen = true;
      watcher.connection.snapshot.addListener(see);
      event();
      await until(() => seen, 'the next snapshot');
      watcher.connection.snapshot.removeListener(see);
    }

    void pushEvent() =>
        links.opened.last.herdr.push('pane_agent_status_changed');

    test('the first snapshot does not notify', () async {
      watcher.dispose();
      links = _Links({'w1:p1': 'blocked'});
      watcher = AgentWatcher(
        _host('h'),
        links.connection(),
        notifier: notifier,
      )..start();
      await live();
      expect(notifier.shown, isEmpty);
    });

    test('notifies once when an agent becomes blocked', () async {
      await live();
      links.change({'w1:p1': 'blocked'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      // Another event with the same status.
      await nextSnapshot(pushEvent);
      expect(_shown(notifier), [('h', 'w1:p1', AgentStatus.blocked)]);
    });

    test('a blocked agent that comes to ask something else updates its '
        'notification, without a new alert; the same words do nothing', () async {
      await live();
      links.change({'w1:p1': 'blocked'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      void says(String kind, String title) {
        links.opened.last.herdr
          ..snapshotJson = fakeSnapshot(
            workspaces: [fakeWorkspace('w1', 1, 'api', 'idle')],
            tabs: [fakeTab('w1', 'main', 'idle')],
            agents: [
              fakeAgent('w1:p1', 'w1', 'blocked', {
                'agent': 'claude',
                'title': title,
                'blocked_kind': kind,
              }),
            ],
          )
          ..push('pane_agent_status_changed');
      }

      await nextSnapshot(() => says('question', 'Which one?'));
      expect(notifier.shown, hasLength(2));
      final (_, update) = notifier.shown.last;
      expect(
        (update.update, update.kind, update.message),
        (true, BlockedKind.question, 'Which one?'),
      );
      expect(notifier.shown.first.$2.update, isFalse);
      await nextSnapshot(() => says('question', 'Which one?'));
      expect(notifier.shown, hasLength(2));
    });

    test('takes the notification back when the agent works again', () async {
      await live();
      // The first snapshot took back any alert of the working agent.
      notifier.cancelled.clear();
      links.change({'w1:p1': 'blocked'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      links.change({'w1:p1': 'working'});
      await until(() => notifier.cancelled.isNotEmpty, 'a cancel');
      expect(notifier.cancelled, [('h', 'w1:p1')]);
    });

    test('the pane on the screen does not notify, and its notification '
        'goes', () async {
      await live();
      // The first snapshot took back any alert of the working agent.
      notifier.cancelled.clear();
      watcher.shownPane = 'w1:p1';
      expect(notifier.cancelled, [('h', 'w1:p1')]);
      links.change({'w1:p1': 'blocked', 'w1:p2': 'done'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      await nextSnapshot(pushEvent);
      expect(_shown(notifier), [('h', 'w1:p2', AgentStatus.done)]);

      watcher.shownPane = null;
      links.change({'w1:p1': 'done', 'w1:p2': 'done'});
      await until(() => notifier.shown.length == 2, 'a second notification');
      expect(_shown(notifier).last, ('h', 'w1:p1', AgentStatus.done));
    });

    test('a change while the link was down notifies once it is back, and '
        'nothing repeats', () async {
      await live();
      links.change({'w1:p1': 'blocked'});
      await until(() => notifier.shown.length == 1, 'a notification');
      // The link drops; on the PC one agent finishes meanwhile.
      links.session = {'w1:p1': 'blocked', 'w1:p2': 'done'};
      links.opened.last.open.close();
      await until(() => links.opened.length == 2, 'a new link');
      await live();
      await until(() => notifier.shown.length == 2, 'the missed change');
      await nextSnapshot(pushEvent);
      expect(_shown(notifier), [
        ('h', 'w1:p1', AgentStatus.blocked),
        ('h', 'w1:p2', AgentStatus.done),
      ]);
    });

    test('herdr: an agent that finishes as idle notifies, and the '
        'notification goes when it works again', () async {
      await live();
      // The first snapshot took back any alert of the working agent.
      notifier.cancelled.clear();
      links.change({'w1:p1': 'idle'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      expect(_shown(notifier), [('h', 'w1:p1', AgentStatus.done)]);
      await nextSnapshot(pushEvent);
      expect(notifier.shown, hasLength(1));
      links.change({'w1:p1': 'working'});
      await until(() => notifier.cancelled.isNotEmpty, 'a cancel');
      expect(notifier.cancelled, [('h', 'w1:p1')]);
    });

    test('the Herdr app: an agent that finishes as idle notifies once, '
        'also when it turns done after', () async {
      watcher.dispose();
      links = _Links({'w1:p1': 'working'});
      watcher = AgentWatcher(
        _host('h', kind: HerdrKind.herdrApp),
        links.connection(),
        notifier: notifier,
      )..start();
      await live();
      // The first snapshot took back any alert of the working agent.
      notifier.cancelled.clear();
      links.change({'w1:p1': 'idle'});
      await until(() => notifier.shown.isNotEmpty, 'a notification');
      expect(_shown(notifier), [('h', 'w1:p1', AgentStatus.done)]);
      links.change({'w1:p1': 'done'});
      await until(
        () =>
            watcher.connection.snapshot.value?.agents.single.status ==
            AgentStatus.done,
        'the done snapshot',
      );
      expect(notifier.shown, hasLength(1));
      expect(notifier.cancelled, isEmpty);
    });

    test(
      'a notification that fails is logged, not an uncaught error',
      () async {
        final logs = <String?>[];
        final print = debugPrint;
        debugPrint = (message, {wrapWidth}) => logs.add(message);
        addTearDown(() => debugPrint = print);
        final errors = <Object>[];
        final done = Completer<void>();
        final failing = _FailingNotifier();
        runZonedGuarded(() async {
          watcher.dispose();
          links = _Links({'w1:p1': 'working'});
          watcher = AgentWatcher(
            _host('h'),
            links.connection(),
            notifier: failing,
          )..start();
          await live();
          links.change({'w1:p1': 'blocked'});
          await until(() => failing.shows == 1, 'the show');
          final cancels = failing.cancels;
          links.change({'w1:p1': 'working'});
          await until(() => failing.cancels > cancels, 'the cancel');
          watcher.shownPane = 'w1:p1';
          await pumpEventQueue();
          done.complete();
        }, (error, _) => errors.add(error));
        await until(() => done.isCompleted || errors.isNotEmpty, 'the end');
        expect(errors, isEmpty);
        expect(
          logs.where((m) => m!.contains('no notification server')),
          hasLength(failing.shows + failing.cancels),
        );
      },
    );

    test('a new watcher takes back the alerts an earlier one left for '
        'agents that moved on', () async {
      final fresh = RecordingNotifier();
      watcher.dispose();
      links = _Links({
        'w1:p1': 'working',
        'w1:p2': 'idle',
        'w1:p3': 'blocked',
        'w1:p4': 'idle',
      });
      watcher = AgentWatcher(_host('h'), links.connection(), notifier: fresh)
        ..start();
      await live();
      expect(fresh.cancelled, [('h', 'w1:p1')]);
      expect(fresh.shown, isEmpty);
      // An idle agent's done alert goes when it works again; one that
      // finishes alerts as before.
      links.change({
        'w1:p1': 'working',
        'w1:p2': 'working',
        'w1:p3': 'blocked',
        'w1:p4': 'done',
      });
      await until(() => fresh.cancelled.length == 2, 'the cancel');
      expect(fresh.cancelled.last, ('h', 'w1:p2'));
      expect(_shown(fresh), [('h', 'w1:p4', AgentStatus.done)]);
    });

    test('a new watcher takes back the alerts the system still shows of '
        'agents gone, as a run before this one can leave them', () async {
      final fresh = RecordingNotifier()
        ..up['h'] = {'w1:p1', 'w1:p3', 'w1:p9'}
        ..up['other'] = {'w1:p8'};
      watcher.dispose();
      links = _Links({'w1:p1': 'working', 'w1:p3': 'blocked'});
      watcher = AgentWatcher(_host('h'), links.connection(), notifier: fresh)
        ..start();
      await live();
      await until(
        () => fresh.cancelled.contains(('h', 'w1:p9')),
        "the gone agent's alert to go",
      );
      expect(
        fresh.cancelled,
        unorderedEquals([('h', 'w1:p1'), ('h', 'w1:p9')]),
      );
    });

    test('an alert shown while the system lists its notifications '
        'stays', () async {
      final fresh = RecordingNotifier()..listed = Completer<void>();
      watcher.dispose();
      links = _Links({'w1:p1': 'working'});
      watcher = AgentWatcher(_host('h'), links.connection(), notifier: fresh)
        ..start();
      await live();
      // The first snapshot took back any alert of the working agent.
      expect(fresh.cancelled, [('h', 'w1:p1')]);
      // An agent that was not there yet comes, and needs the user.
      links.change({'w1:p1': 'working', 'w1:p2': 'blocked'});
      await until(() => fresh.shown.isNotEmpty, 'a notification');
      fresh.up['h'] = {'w1:p2'};
      fresh.listed!.complete();
      await pumpEventQueue();
      expect(fresh.cancelled, [('h', 'w1:p1')], reason: 'its alert stays');
    });

    test('a watcher replaced while the system lists its notifications takes '
        'none back: it may not know the new alerts', () async {
      final fresh = RecordingNotifier()..listed = Completer<void>();
      watcher.dispose();
      links = _Links({'w1:p1': 'working'});
      watcher = AgentWatcher(_host('h'), links.connection(), notifier: fresh)
        ..start();
      await live();
      expect(fresh.cancelled, [('h', 'w1:p1')]);
      watcher.dispose();
      // For tearDown, which disposes it.
      watcher = AgentWatcher(
        _host('h'),
        _Links({}).connection(),
        notifier: RecordingNotifier(),
      );
      // Its replacement showed an alert for a pane this one never saw.
      fresh.up['h'] = {'w1:p2'};
      fresh.listed!.complete();
      await pumpEventQueue();
      expect(fresh.cancelled, [('h', 'w1:p1')]);
    });

    test('looks again for a herdr server that was not running', () async {
      await live();
      links.failWith = HerdrConnectException(
        'ping',
        SSHChannelOpenError(2, 'x'),
      );
      links.opened.last.open.close();
      await until(
        () => watcher.connection.state.value is LinkNoServer,
        'no server',
      );
      links.failWith = null;
      await live();
      expect(links.opened, hasLength(2));
    });
  });

  group('WatchHub', () {
    late List<Host> hosts;
    late RecordingNotifier notifier;
    late List<HerdrConnection> connections;
    late Map<String, _Links> links;
    late WatchHub hub;
    late Object? loadError;

    setUp(() {
      hosts = [_host('a'), _host('b', notify: false)];
      notifier = RecordingNotifier();
      connections = [];
      links = {};
      loadError = null;
      hub = WatchHub(
        loadHosts: () async {
          if (loadError case final e?) throw e;
          return hosts;
        },
        connect: (host) {
          final c = (links[host.id] = _Links({
            'w1:p1': 'working',
          })).connection();
          connections.add(c);
          return c;
        },
        notifier: notifier,
      );
    });
    tearDown(() => hub.dispose());

    /// Starts watching [ids], each with an agent blocked.
    Future<void> alerted(List<String> ids) async {
      hosts = [for (final id in ids) _host(id)];
      await hub.reload();
      await until(
        () => connections.every((c) => c.state.value is LinkLive),
        'the watchers to go live',
      );
      for (final id in ids) {
        links[id]!.change({'w1:p1': 'blocked'});
      }
      await until(() => notifier.shown.length == ids.length, 'the alerts');
      notifier.cancelled.clear();
    }

    test('takes back the alerts of a host removed or no longer watched, '
        'which no watcher would take back', () async {
      await alerted(['a', 'b', 'c', 'd']);
      hosts = [
        _host('b', notify: false),
        _host('c', disconnected: true),
        _host('d'),
      ];
      await hub.reload();
      expect(
        notifier.cancelled,
        unorderedEquals([('a', 'w1:p1'), ('b', 'w1:p1'), ('c', 'w1:p1')]),
      );
    });

    test('a host no longer watched loses every alert the system shows for '
        'it, also while its watcher was still listing them', () async {
      notifier
        ..listed = Completer<void>()
        ..up['a'] = {'w1:p9'};
      hosts = [_host('a')];
      await hub.reload();
      await until(
        () => connections.single.state.value is LinkLive,
        'the watcher to go live',
      );
      hosts = [];
      await hub.reload();
      notifier.listed!.complete();
      await pumpEventQueue();
      expect(notifier.cancelled, contains(('a', 'w1:p9')));
    });

    test('close waits for the take-back of a host a reload stopped', () async {
      notifier
        ..listed = Completer<void>()
        ..up['a'] = {'w1:p9'};
      hosts = [_host('a')];
      await hub.reload();
      hosts = [];
      await hub.reload();
      var closed = false;
      unawaited(hub.close().then((_) => closed = true));
      await pumpEventQueue();
      expect(closed, isFalse);
      notifier.listed!.complete();
      await until(() => closed, 'close to end');
      expect(notifier.cancelled, contains(('a', 'w1:p9')));
      // For the tearDown, which disposes it.
      hub = WatchHub(
        loadHosts: () async => [],
        connect: (_) => throw StateError('not used'),
        notifier: notifier,
      );
    });

    test('close takes every alert the system shows of a host no longer '
        'watched', () async {
      notifier.up['b'] = {'w1:p9'};
      hosts = [_host('a'), _host('b')];
      await hub.reload();
      hosts = [_host('a')];
      await hub.close();
      expect(notifier.cancelled, contains(('b', 'w1:p9')));
      // For the tearDown, which disposes it.
      hub = WatchHub(
        loadHosts: () async => [],
        connect: (_) => throw StateError('not used'),
        notifier: notifier,
      );
    });

    test('takes back the done alert of an agent that finished as idle on a '
        'host no longer watched', () async {
      hosts = [_host('a')];
      await hub.reload();
      await until(
        () => connections.single.state.value is LinkLive,
        'the watcher to go live',
      );
      links['a']!.change({'w1:p1': 'idle'});
      await until(() => notifier.shown.isNotEmpty, 'the alert');
      notifier.cancelled.clear();
      hosts = [];
      await hub.reload();
      expect(notifier.cancelled, [('a', 'w1:p1')]);
    });

    test('close takes back the alerts of the hosts no longer watched, and '
        'stops every watcher', () async {
      await alerted(['a', 'b']);
      hosts = [_host('a'), _host('b', notify: false)];
      await hub.close();
      expect(notifier.cancelled, [('b', 'w1:p1')]);
      for (final c in connections) {
        expect(() => c.state.addListener(() {}), throwsFlutterError);
      }
      // For the tearDown, which disposes it.
      hub = WatchHub(
        loadHosts: () async => [],
        connect: (_) => throw StateError('not used'),
        notifier: notifier,
      );
    });

    test("a changed host's new watcher takes back the alert of an agent "
        'gone meanwhile', () async {
      var session = {'w1:p1': 'working'};
      final opened = <_Links>[];
      hub.dispose();
      hub = WatchHub(
        loadHosts: () async => hosts,
        connect: (host) {
          final l = _Links(session);
          opened.add(l);
          return l.connection();
        },
        notifier: notifier,
      );
      hosts = [_host('a')];
      await hub.reload();
      await until(() => hub.summary.value == 'box-a: watching', 'live');
      opened.last.change({'w1:p1': 'blocked'});
      await until(() => notifier.shown.isNotEmpty, 'the alert');
      notifier.cancelled.clear();
      session = {'w1:p2': 'working'};
      hosts = [_host('a', label: 'renamed')];
      await hub.reload();
      await until(
        () => notifier.cancelled.contains(('a', 'w1:p1')),
        'the cancel of the gone agent',
      );
    });

    test(
      'a host edited to other agents takes its alerts back at once',
      () async {
        var session = {'w1:p1': 'working'};
        final opened = <_Links>[];
        hub.dispose();
        hub = WatchHub(
          loadHosts: () async => hosts,
          connect: (host) {
            final l = _Links(session);
            opened.add(l);
            return l.connection();
          },
          notifier: notifier,
        );
        hosts = [_host('a')];
        await hub.reload();
        await until(() => hub.summary.value == 'box-a: watching', 'live');
        opened.last.change({'w1:p1': 'blocked'});
        await until(() => notifier.shown.isNotEmpty, 'the alert');
        notifier.cancelled.clear();
        // Another computer, with an unrelated agent in a pane of that id.
        session = {'w1:p1': 'blocked'};
        final h = _host('a');
        hosts = [
          Host(
            id: h.id,
            label: h.label,
            address: 'other',
            user: h.user,
            keyId: h.keyId,
            notify: true,
          ),
        ];
        await hub.reload();
        expect(notifier.cancelled, [('a', 'w1:p1')]);
      },
    );

    // The background service's isolate ends once close completes.
    test('close ends once the notifier has taken the alerts back', () async {
      final held = _HeldCancels();
      late HerdrConnection connection;
      hub.dispose();
      hub = WatchHub(
        loadHosts: () async => hosts,
        connect: (host) =>
            connection = _Links({'w1:p1': 'blocked'}).connection(),
        notifier: held,
      );
      hosts = [_host('a')];
      await hub.reload();
      await until(() => hub.summary.value == 'box-a: watching', 'live');
      hosts = [];
      var closed = false;
      final closing = hub.close().then((_) => closed = true);
      await until(() => held.cancelled.isNotEmpty, 'the cancel');
      await pumpEventQueue();
      expect(closed, isFalse);
      // No snapshot can bring a new alert after the cancels went out.
      expect(() => connection.state.addListener(() {}), throwsFlutterError);
      held.gate.complete();
      await closing;
      hub = WatchHub(
        loadHosts: () async => [],
        connect: (_) => throw StateError('not used'),
        notifier: notifier,
      );
    });

    test('watches only the hosts with notify on', () async {
      await hub.reload();
      expect(hub.count, 1);
      expect(connections, hasLength(1));
    });

    test('keeps a watcher whose host did not change, restarts a changed '
        'one, and stops a removed one', () async {
      await hub.reload();
      final first = connections.single;
      await hub.reload();
      expect(connections, [first]);

      hosts = [_host('a', label: 'renamed'), _host('b')];
      await hub.reload();
      expect(hub.count, 2);
      expect(connections, hasLength(3));
      // The old connection is disposed.
      expect(() => first.state.addListener(() {}), throwsFlutterError);

      hosts = [];
      await hub.reload();
      expect(hub.count, 0);
    });

    test('a disconnected host is not watched until it connects again', () async {
      hosts = [_host('a', disconnected: true), _host('b', notify: false)];
      await hub.reload();
      expect(hub.count, 0);
      expect(connections, isEmpty, reason: 'no connection attempt');

      hosts = [_host('a'), _host('b', notify: false)];
      await hub.reload();
      expect(hub.count, 1);
      final watching = connections.single;

      hosts = [_host('a', disconnected: true), _host('b', notify: false)];
      await hub.reload();
      expect(hub.count, 0);
      expect(connections, [watching], reason: 'no new connection');
      // The running one is disposed, so it stops trying.
      expect(() => watching.state.addListener(() {}), throwsFlutterError);
    });

    test('a kept watcher that stopped tries again on reload', () async {
      var refuse = true;
      hub = WatchHub(
        loadHosts: () async => hosts,
        connect: (host) {
          final links = _Links({'w1:p1': 'working'});
          final c = HerdrConnection(
            () async {
              if (refuse) throw SshHostKeyRejected(host, _key);
              final link = FakeLink(_session(links.session));
              return link.open;
            },
            backoff: (_) => const Duration(milliseconds: 1),
            debounce: const Duration(milliseconds: 1),
          );
          connections.add(c);
          return c;
        },
        notifier: notifier,
      );
      await hub.reload();
      final c = connections.single;
      await until(() => c.state.value is LinkFailed, 'the stop');
      refuse = false;
      await hub.reload();
      expect(connections, [c], reason: 'the same watcher');
      await until(() => c.state.value is LinkLive, 'live again');
    });

    test('a failed read of the hosts does not stop the next reload', () async {
      loadError = StateError('broken file');
      await expectLater(hub.reload(), throwsStateError);
      loadError = null;
      await hub.reload();
      expect(hub.count, 1);
    });

    test('says how each host is', () async {
      await hub.reload();
      await until(
        () => hub.summary.value == 'box-a: watching',
        'the summary to say watching',
      );
    });

    test('passes the pane on the screen to its host, also to a watcher that '
        'starts later', () async {
      hub.shown = const PaneTarget('b', 'w1:p1');
      hosts = [_host('a'), _host('b')];
      await hub.reload();
      expect(notifier.cancelled, [('b', 'w1:p1')]);
    });
  });

  group('nextShown', () {
    const a = PaneTarget('h', 'w1:p1');
    const b = PaneTarget('h', 'w1:p2');

    test('a pane that comes is shown', () {
      expect(nextShown(null, a, true), a);
      expect(nextShown(a, b, true), b);
    });

    test('a pane that goes clears only itself', () {
      expect(nextShown(a, a, false), isNull);
      // The old screen goes after the new one came.
      expect(nextShown(b, a, false), b);
    });
  });

  group('notifications', () {
    test('a blocked agent says what it waits for; its message comes after '
        'the place', () {
      final host = _host('h', label: 'workbox');
      AgentAlert alert(BlockedKind? kind, {String? message, AgentStatus? status}) =>
          AgentAlert(
            paneId: 'w1:p1',
            status: status ?? AgentStatus.blocked,
            agent: 'claude',
            where: 'api › main',
            kind: kind,
            message: message,
          );
      expect(
        [for (final k in BlockedKind.values) alertText(host, alert(k)).title],
        [
          'claude asks for permission',
          'claude has a question',
          'claude needs you to sign in',
        ],
      );
      expect(alertText(host, alert(null, message: 'Apply these changes?')), (
        title: 'claude needs you',
        body: 'workbox · api › main · Apply these changes?',
      ));
      expect(alertText(host, alert(null, message: '  ')).body, 'workbox · api › main');
      expect(
        alertText(host, alert(null, message: 'x' * 500)).body,
        'workbox · api › main · ${'x' * (maxAlertMessage - 1)}…',
      );
      expect(
        alertText(host, alert(BlockedKind.question, status: AgentStatus.done)).title,
        'claude is done',
      );
    });

    test('ids are fixed, 31 bits, and differ by host and pane', () {
      final id = notificationId('h', 'w1:p1');
      expect(id, notificationId('h', 'w1:p1'));
      expect(id, isNot(notificationId('h', 'w1:p2')));
      expect(id, isNot(notificationId('g', 'w1:p1')));
      expect(id, inInclusiveRange(0, 0x7fffffff));
      // FNV-1a of "h/w1:p1", so that it cannot change between releases.
      expect(id, 0x7382172d);
    });

    test('a target goes through the payload and back', () {
      const target = PaneTarget('0a1b', 'w1:p2');
      expect(PaneTarget.decode(target.encode()), target);
      expect(PaneTarget.decode(null), isNull);
      expect(PaneTarget.decode('not json'), isNull);
      expect(PaneTarget.decode('[1, 2]'), isNull);
    });

    test('the text names the agent, the host and the place', () {
      const alert = AgentAlert(
        paneId: 'w1:p1',
        status: AgentStatus.blocked,
        agent: 'claude',
        where: 'api › main',
      );
      expect(alertText(_host('h', label: 'workbox'), alert), (
        title: 'claude needs you',
        body: 'workbox · api › main',
      ));
      final done = AgentAlert(
        paneId: 'w1:p1',
        status: AgentStatus.done,
        agent: 'codex',
        where: '',
      );
      expect(alertText(_host('h', label: 'workbox'), done), (
        title: 'codex is done',
        body: 'workbox',
      ));
    });
  });

  test('the wait for a server doubles up to 16 minutes', () {
    fakeAsync((async) {
      final links = _Links({})
        ..failWith = HerdrConnectException('ping', SSHChannelOpenError(2, 'x'));
      final watcher = AgentWatcher(
        _host('h'),
        links.connection(),
        notifier: RecordingNotifier(),
      )..start();
      async.flushMicrotasks();
      expect(links.attempts, 1);
      // Each look comes at the end of its wait, not before.
      for (final m in [1, 2, 4, 8, 16, 16]) {
        final before = links.attempts;
        async.elapse(Duration(minutes: m) - const Duration(seconds: 1));
        expect(links.attempts, before, reason: 'within $m min');
        async.elapse(const Duration(seconds: 1));
        expect(links.attempts, before + 1, reason: 'after $m min');
      }
      watcher.dispose();
    });
  });

  test('the wait for a server starts over once the link is live', () async {
    final noServer = HerdrConnectException('ping', SSHChannelOpenError(2, 'x'));
    final links = _Links({})..failWith = noServer;
    final watcher = AgentWatcher(
      _host('h'),
      links.connection(),
      notifier: RecordingNotifier(),
      noServerRetry: const Duration(milliseconds: 20),
    )..start();
    addTearDown(watcher.dispose);
    // Waits of 20, 40, 80 and 160 ms: the next would be 320.
    await until(() => links.attempts == 5, 'five looks');
    links.failWith = null;
    await until(
      () => watcher.connection.state.value is LinkLive,
      'the server found',
    );
    links.failWith = noServer;
    links.opened.last.open.close();
    await until(
      () => watcher.connection.state.value is LinkNoServer,
      'no server again',
    );
    final looks = links.attempts;
    final wait = Stopwatch()..start();
    await until(() => links.attempts > looks, 'the next look');
    expect(wait.elapsed, lessThan(const Duration(milliseconds: 200)));
  });

  test('a stale timer does not survive dispose', () async {
    final links = _Links({})
      ..failWith = HerdrConnectException('ping', SSHChannelOpenError(2, 'x'));
    final watcher = AgentWatcher(
      _host('h'),
      links.connection(),
      notifier: RecordingNotifier(),
      noServerRetry: const Duration(milliseconds: 10),
    )..start();
    await until(
      () => watcher.connection.state.value is LinkNoServer,
      'no server',
    );
    watcher.dispose();
    // A retry after dispose would throw on the disposed connection. A
    // watcher with the same retry, started after, retries after it would.
    final later = _Links({})
      ..failWith = HerdrConnectException('ping', SSHChannelOpenError(2, 'x'));
    final witness = AgentWatcher(
      _host('g'),
      later.connection(),
      notifier: RecordingNotifier(),
      noServerRetry: const Duration(milliseconds: 10),
    )..start();
    addTearDown(witness.dispose);
    await until(() => later.attempts == 2, 'the retry of a later watcher');
  });
}
