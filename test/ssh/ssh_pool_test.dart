import 'dart:async';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/ssh_pool.dart';
import 'package:shellherd/terminal/mosh_shell_session.dart';
import 'package:xterm/xterm.dart';

/// An SSH connection that only knows whether it was closed.
class _Client implements SSHClient {
  _Client(this.n);
  final int n;
  final _done = Completer<void>();
  var closes = 0;
  bool get closed => closes > 0;

  /// Closed, or ended by itself.
  bool get ended => _done.isCompleted;

  /// The connection ends by itself, as when its liveness check ends it.
  void die() {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    closes++;
    die();
  }

  /// What the next ping does: fail with this, or wait for [pingHold].
  Object? pingError;
  Completer<void>? pingHold;
  var pings = 0;

  @override
  Future<void> ping() async {
    pings++;
    await pingHold?.future;
    if (pingError case final e?) throw e;
  }

  /// Every exec fails, as on a connection that died.
  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) async => throw SSHChannelOpenError(2, 'gone');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String toString() => 'client $n';
}

/// Opens [_Client]s, and remembers how each open was asked for.
class _Opener {
  final clients = <_Client>[];
  final unattended = <bool>[];

  /// The next open waits for this, then fails if it completes with an
  /// error.
  Completer<void>? hold;
  Object? fail;

  Future<SSHClient> call(Host host, {required bool unattended}) async {
    this.unattended.add(unattended);
    final held = hold;
    hold = null;
    if (held != null) await held.future;
    if (fail case final error?) {
      fail = null;
      throw error;
    }
    final client = _Client(clients.length);
    clients.add(client);
    return client;
  }
}

Host _host({
  String id = 'h1',
  String address = 'pc.example',
  int port = 22,
  String user = 'me',
  SshAuth auth = SshAuth.key,
  String? keyId = 'k1',
  String? passwordId,
  String label = 'box',
  bool mosh = false,
  HerdrKind kind = HerdrKind.herdr,
}) => Host(
  id: id,
  label: label,
  address: address,
  port: port,
  user: user,
  auth: auth,
  keyId: auth == SshAuth.key ? keyId : null,
  passwordId: passwordId,
  mosh: mosh,
  herdrKind: kind,
);

const _linger = Duration(seconds: 60);

void main() {
  late _Opener open;
  late SshPool pool;

  /// Runs [body] on a fake clock with a fresh pool.
  void clocked(void Function(FakeAsync async) body) => fakeAsync((async) {
    open = _Opener();
    pool = SshPool(open.call, linger: _linger);
    body(async);
  });

  /// The value of [future] once the microtasks ran; throws its error.
  T result<T>(FakeAsync async, Future<T> future) {
    T? value;
    Object? error;
    var done = false;
    future.then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e) {
        error = e;
        done = true;
      },
    );
    async.flushMicrotasks();
    expect(done, isTrue, reason: 'the future did not complete');
    if (error case final e?) throw e;
    return value as T;
  }

  SshLease lease(FakeAsync async, Host host, {bool unattended = false}) =>
      result(async, pool.lease(host, unattended: unattended));

  group('SshPool', () {
    test('a second lease shares the connection', () {
      clocked((async) {
        final a = lease(async, _host());
        final b = lease(async, _host());
        expect(b.client, same(a.client));
        expect(open.clients, hasLength(1));
        expect(open.unattended, [false]);
      });
    });

    test('it lingers after the last release, then closes', () {
      clocked((async) {
        final a = lease(async, _host());
        a.release();
        async.elapse(_linger - const Duration(seconds: 1));
        final b = lease(async, _host());
        expect(b.client, same(a.client), reason: 'reused within the linger');
        b.release();
        async.elapse(_linger - const Duration(seconds: 1));
        expect(open.clients[0].closed, isFalse, reason: 'a new linger');
        async.elapse(const Duration(seconds: 2));
        expect(open.clients[0].closed, isTrue);
        expect(pool.size, 0);
        final c = lease(async, _host());
        expect(c.client, isNot(same(a.client)));
        expect(open.clients, hasLength(2));
      });
    });

    test('a held connection never closes by linger', () {
      clocked((async) {
        final a = lease(async, _host());
        final b = lease(async, _host());
        a.release();
        async.elapse(_linger * 3);
        expect(open.clients[0].closed, isFalse);
        b.release();
        async.elapse(_linger);
        expect(open.clients[0].closed, isTrue);
      });
    });

    test('two leases at once share the login once it comes', () {
      clocked((async) {
        final held = open.hold = Completer();
        final a = pool.lease(_host());
        final b = pool.lease(_host());
        async.flushMicrotasks();
        expect(open.unattended, hasLength(1), reason: 'one login under way');
        held.complete();
        final la = result(async, a);
        final lb = result(async, b);
        expect(lb.client, same(la.client));
        expect(open.unattended, [false]);
      });
    });

    test('a failed login reaches every waiter and is not kept', () {
      clocked((async) {
        final held = open.hold = Completer();
        open.fail = StateError('refused');
        Future<Object?> error(Future<SshLease> lease) =>
            lease.then((_) => null, onError: (Object e) => e);
        final a = error(pool.lease(_host()));
        final b = error(pool.lease(_host()));
        async.flushMicrotasks();
        held.complete();
        expect(result(async, a), isStateError);
        expect(result(async, b), isStateError);
        expect(pool.size, 0);
        final c = lease(async, _host());
        expect(open.unattended, hasLength(2));
        c.release();
        async.elapse(_linger * 2);
        expect(c.client, isA<_Client>().having((x) => x.closed, 'closed', true));
      });
    });

    test('a connection that ended is not handed out', () {
      clocked((async) {
        final a = lease(async, _host());
        open.clients[0].die();
        async.flushMicrotasks();
        expect(pool.size, 0);
        final b = lease(async, _host());
        expect(b.client, isNot(same(a.client)));
      });
    });

    test('broken: no more reuse, closed when its last holder lets go', () {
      clocked((async) {
        final a = lease(async, _host());
        final b = lease(async, _host());
        a.release(broken: true);
        async.flushMicrotasks();
        expect(open.clients[0].closed, isFalse, reason: 'b still holds it');
        final c = lease(async, _host());
        expect(c.client, isNot(same(a.client)));
        b.release();
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue, reason: 'no linger');
        expect(open.clients[1].closed, isFalse);
      });
    });

    test('broken with no other holder closes at once', () {
      clocked((async) {
        lease(async, _host()).release(broken: true);
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue);
        expect(pool.size, 0);
      });
    });

    test('a second release does nothing', () {
      clocked((async) {
        final a = lease(async, _host());
        final b = lease(async, _host());
        a.release();
        a.release();
        a.release(broken: true);
        async.elapse(_linger * 2);
        expect(open.clients[0].closed, isFalse, reason: 'b still holds it');
        expect(pool.size, 1);
        b.release();
        async.elapse(_linger);
        expect(open.clients[0].closed, isTrue);
      });
    });

    test('each login setting of the host is in the key', () {
      clocked((async) {
        final first = lease(async, _host()).client;
        final changed = [
          _host(id: 'h2'),
          _host(address: 'other.example'),
          _host(port: 2222),
          _host(user: 'you'),
          _host(keyId: 'k2'),
          _host(auth: SshAuth.tailscale),
          _host(auth: SshAuth.password),
          _host(auth: SshAuth.password, passwordId: 'slot2'),
        ];
        for (final (i, host) in changed.indexed) {
          final client = lease(async, host).client;
          expect(client, isNot(same(first)), reason: 'change $i');
          expect(open.clients, hasLength(i + 2), reason: 'change $i');
        }
      });
    });

    test('settings that do not log in share the connection', () {
      clocked((async) {
        final first = lease(async, _host()).client;
        for (final host in [
          _host(label: 'renamed'),
          _host(mosh: true),
          _host(kind: HerdrKind.herdrApp),
        ]) {
          expect(lease(async, host).client, same(first));
        }
        expect(open.clients, hasLength(1));
      });
    });

    test('evictHost closes an idle connection at once', () {
      clocked((async) {
        lease(async, _host()).release();
        final other = lease(async, _host(id: 'h2'));
        pool.evictHost('h1');
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue);
        expect(open.clients[1].closed, isFalse, reason: 'another host');
        expect(lease(async, _host(id: 'h2')).client, same(other.client));
        expect(lease(async, _host()).client, isNot(same(open.clients[0])));
      });
    });

    test('evictHost leaves a held connection to its holder', () {
      clocked((async) {
        final a = lease(async, _host());
        pool.evictHost('h1');
        async.flushMicrotasks();
        expect(open.clients[0].closed, isFalse);
        final b = lease(async, _host());
        expect(b.client, isNot(same(a.client)));
        a.release();
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue, reason: 'no linger');
      });
    });

    test('evictHost during the login gives the waiter its connection, '
        'and closes it on release', () {
      clocked((async) {
        final held = open.hold = Completer();
        final a = pool.lease(_host());
        async.flushMicrotasks();
        pool.evictHost('h1');
        held.complete();
        final la = result(async, a);
        expect(open.clients[0].closed, isFalse);
        expect(pool.size, 0);
        la.release();
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue);
      });
    });

    test('evictServer takes every host of that server, and no other', () {
      clocked((async) {
        lease(async, _host(id: 'a')).release();
        lease(async, _host(id: 'b', address: 'PC.example', user: 'x'))
            .release();
        lease(async, _host(id: 'c', port: 2222)).release();
        lease(async, _host(id: 'd', address: 'other.example')).release();
        pool.evictServer('pc.example', 22);
        async.flushMicrotasks();
        expect([for (final c in open.clients) c.closed], [
          true,
          true,
          false,
          false,
        ]);
        expect(pool.size, 2);
      });
    });

    test('an unattended lease with none shared opens its own, not kept', () {
      clocked((async) {
        final a = lease(async, _host(), unattended: true);
        expect(open.unattended, [true]);
        expect(pool.size, 0);
        a.release();
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue);
        final b = lease(async, _host());
        expect(b.client, isNot(same(a.client)));
        expect(open.unattended, [true, false]);
      });
    });

    test('an unattended lease shares an open connection', () {
      clocked((async) {
        final a = lease(async, _host());
        final b = lease(async, _host(), unattended: true);
        expect(b.client, same(a.client));
        expect(open.unattended, [false]);
      });
    });

    test('an unattended lease does not wait for a login under way, which '
        'may be asking', () {
      clocked((async) {
        final held = open.hold = Completer();
        final a = pool.lease(_host());
        final b = result(async, pool.lease(_host(), unattended: true));
        expect(open.unattended, [false, true]);
        held.complete();
        expect(b.client, isNot(same(result(async, a).client)));
        b.release();
        async.flushMicrotasks();
        expect((b.client as _Client).closed, isTrue, reason: 'its own, closed');
        expect(pool.size, 1);
      });
    });

    group('after a wake', () {
      test('an idle connection answers a ping, then is shared', () {
        clocked((async) {
          final a = lease(async, _host());
          a.release();
          pool.wake();
          final b = lease(async, _host());
          expect(b.client, same(a.client));
          expect(open.clients[0].pings, 1);
          b.release();
          expect(lease(async, _host()).client, same(a.client));
          expect(open.clients[0].pings, 1, reason: 'once per wake');
        });
      });

      test('one that fails the ping is closed, and a new one opens', () {
        clocked((async) {
          lease(async, _host()).release();
          open.clients[0].pingError = StateError('dead');
          pool.wake();
          final b = lease(async, _host());
          expect(open.clients[0].closed, isTrue);
          expect(b.client, same(open.clients[1]));
          expect(pool.size, 1);
        });
      });

      test('one that does not answer in time is closed, and a new one '
          'opens', () {
        clocked((async) {
          final p = SshPool(open.call, pingDeadline: const Duration(seconds: 5));
          result(async, p.lease(_host())).release();
          open.clients[0].pingHold = Completer();
          p.wake();
          SshLease? b;
          p.lease(_host()).then((l) => b = l);
          async.elapse(const Duration(seconds: 4));
          expect(b, isNull, reason: 'waits for the ping');
          async.elapse(const Duration(seconds: 2));
          expect(b?.client, same(open.clients[1]));
          expect(open.clients[0].closed, isTrue);
        });
      });

      test('two leases share one ping', () {
        clocked((async) {
          lease(async, _host()).release();
          final hold = open.clients[0].pingHold = Completer();
          pool.wake();
          final a = pool.lease(_host());
          final b = pool.lease(_host());
          async.flushMicrotasks();
          hold.complete();
          expect(result(async, a).client, same(result(async, b).client));
          expect(open.clients[0].pings, 1);
          expect(open.clients, hasLength(1));
        });
      });

      test('a held connection is its holder\'s to judge: no ping', () {
        clocked((async) {
          final a = lease(async, _host());
          pool.wake();
          a.release();
          expect(lease(async, _host()).client, same(a.client));
          expect(open.clients[0].pings, 0);
        });
      });
    });

    test('a mosh start whose exec fails releases the connection as broken',
        () {
      clocked((async) {
        final host = _host(mosh: true);
        final held = lease(async, host);
        final start = MoshShellSession.start(
          ssh: () => pool.lease(host),
          quietSsh: () => pool.lease(host, unattended: true),
          host: host,
          terminal: Terminal(),
        ).then<Object?>((_) => null, onError: (Object e) => e);
        expect(result(async, start), isA<SSHChannelOpenError>());
        expect(pool.size, 0, reason: 'not handed out again');
        expect(open.clients[0].closed, isFalse, reason: 'still held');
        held.release();
        async.flushMicrotasks();
        expect(open.clients[0].closed, isTrue);
      });
    });

    test('an owned lease closes its connection once', () {
      final client = _Client(0);
      final lease = SshLease.owned(client);
      lease.release();
      lease.release(broken: true);
      expect(client.closes, 1);
    });

    // A model of what the pool hands out, checked against it over random
    // runs: a held connection is never closed, one that no one holds is
    // closed unless it lingers, and a lease reuses a connection exactly
    // when the model has one for its key.
    test('random runs keep to the model', () {
      for (var seed = 0; seed < 300; seed++) {
        clocked((async) {
          final random = Random(seed);
          final hosts = [
            _host(id: 'a'),
            _host(id: 'a', user: 'other'),
            _host(id: 'b'),
            _host(id: 'c', port: 2222),
          ];
          final usable = <String, SSHClient>{};
          final holders = <SSHClient, int>{};
          final leases = <SshLease>[];
          final log = <String>[];
          for (var step = 0; step < 40; step++) {
            switch (random.nextInt(7)) {
              case 6:
                // Every ping answers: a wake changes nothing in the model.
                log.add('wake');
                pool.wake();
              case 0 || 1:
                final host = hosts[random.nextInt(hosts.length)];
                final unattended = random.nextInt(4) == 0;
                final key = SshPool.keyOf(host);
                final opens = open.clients.length;
                final l = lease(async, host, unattended: unattended);
                log.add('lease ${host.id}/${host.user} unattended=$unattended');
                if (usable[key] case final shared?) {
                  expect(l.client, same(shared), reason: '$seed: $log');
                  expect(open.clients.length, opens, reason: '$seed: $log');
                } else {
                  expect(open.clients.length, opens + 1, reason: '$seed: $log');
                  if (!unattended) usable[key] = l.client;
                }
                holders[l.client] = (holders[l.client] ?? 0) + 1;
                leases.add(l);
              case 2 when leases.isNotEmpty:
                final l = leases.removeAt(random.nextInt(leases.length));
                final broken = random.nextBool();
                log.add('release ${l.client} broken=$broken');
                l.release(broken: broken);
                holders[l.client] = holders[l.client]! - 1;
                if (broken) usable.removeWhere((_, c) => c == l.client);
              case 3:
                final id = ['a', 'b', 'c'][random.nextInt(3)];
                log.add('evictHost $id');
                pool.evictHost(id);
                usable.removeWhere((k, _) => k.startsWith('["$id"'));
              case 4 when open.clients.isNotEmpty:
                final c = open.clients[random.nextInt(open.clients.length)];
                log.add('die $c');
                c.die();
                usable.removeWhere((_, x) => x == c);
              case 5:
                final d = Duration(seconds: random.nextInt(90));
                log.add('elapse $d');
                async.elapse(d);
                // What lingered past its time is gone.
                usable.removeWhere(
                  (_, c) => (holders[c] ?? 0) == 0 && (c as _Client).ended,
                );
            }
            async.flushMicrotasks();
            for (final c in open.clients) {
              final held = (holders[c] ?? 0) > 0;
              final lingering = usable.containsValue(c);
              if (held) {
                expect(c.closes, 0, reason: '$seed: held $c closed: $log');
              } else if (!lingering) {
                expect(c.ended, isTrue, reason: '$seed: $c left open: $log');
              }
            }
            expect(pool.size, usable.length, reason: '$seed: $log');
          }
        });
      }
    });
  });
}
