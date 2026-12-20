import 'dart:async';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_link.dart';
import 'package:shellherd/herdr/socket_paths.dart';
import 'package:shellherd/ssh/host.dart';

Host _host({
  String address = 'pc',
  int port = 22,
  String user = 'me',
  HerdrKind kind = HerdrKind.herdrApp,
  String? session,
}) => Host(
  id: 'h1',
  label: 'pc',
  address: address,
  port: port,
  user: user,
  auth: SshAuth.tailscale,
  herdrKind: kind,
  herdrSession: session,
);

void main() {
  late SocketPaths paths;
  late List<String> lookups;
  late List<String> connects;

  /// Where a server listens; a connect elsewhere finds no socket.
  late String listening;
  late String found;

  setUp(() {
    paths = SocketPaths();
    lookups = [];
    connects = [];
    listening = '/run/a.sock';
    found = '/run/a.sock';
  });

  Future<String> lookup() async {
    lookups.add(found);
    return found;
  }

  Future<String> connect(String path) async {
    connects.add(path);
    if (path != listening) {
      throw HerdrNoSocketException(path, 'hello', SSHChannelOpenError(2, 'x'));
    }
    return 'client at $path';
  }

  test('the first link looks the path up and keeps it; the next one goes '
      'there without a lookup', () async {
    final host = _host();
    expect(await paths.connect(host, lookup, connect), 'client at /run/a.sock');
    expect(lookups, hasLength(1));
    expect(paths[host], '/run/a.sock');
    expect(await paths.connect(host, lookup, connect), 'client at /run/a.sock');
    expect(lookups, hasLength(1));
    expect(connects, ['/run/a.sock', '/run/a.sock']);
  });

  test('a kept path where no server listens is looked up once again, and '
      'the new path kept', () async {
    final host = _host();
    paths[host] = '/run/old.sock';
    expect(await paths.connect(host, lookup, connect), 'client at /run/a.sock');
    expect(connects, ['/run/old.sock', '/run/a.sock']);
    expect(lookups, hasLength(1));
    expect(paths[host], '/run/a.sock');
  });

  test('a lookup that finds the same dead path again throws the first '
      'error, without a second connect, and keeps nothing', () async {
    final host = _host();
    paths[host] = '/run/a.sock';
    listening = '/run/elsewhere.sock';
    await expectLater(
      paths.connect(host, lookup, connect),
      throwsA(isA<HerdrNoSocketException>()),
    );
    expect(connects, ['/run/a.sock']);
    expect(lookups, hasLength(1));
    expect(paths[host], isNull);
  });

  test('a fresh path where no server listens either throws, and keeps '
      'nothing', () async {
    final host = _host();
    paths[host] = '/run/old.sock';
    listening = '/run/elsewhere.sock';
    await expectLater(
      paths.connect(host, lookup, connect),
      throwsA(
        isA<HerdrNoSocketException>().having(
          (e) => e.socketPath,
          'socketPath',
          '/run/a.sock',
        ),
      ),
    );
    expect(connects, ['/run/old.sock', '/run/a.sock']);
    expect(paths[host], isNull);
  });

  test('another failure at a kept path keeps it and looks nothing up: the '
      'server may only be slow', () async {
    final host = _host();
    paths[host] = '/run/a.sock';
    await expectLater(
      paths.connect(
        host,
        lookup,
        (_) async => throw const HerdrTimeoutException('hello', Duration.zero),
      ),
      throwsA(isA<HerdrTimeoutException>()),
    );
    expect(lookups, isEmpty);
    expect(paths[host], '/run/a.sock');
  });

  test('a failed lookup or connect keeps nothing', () async {
    final host = _host();
    await expectLater(
      paths.connect(
        host,
        () async => throw const HerdrConnectException('lookup', 'gone'),
        connect,
      ),
      throwsA(isA<HerdrConnectException>()),
    );
    expect(paths[host], isNull);
    listening = '/run/elsewhere.sock';
    await expectLater(
      paths.connect(host, lookup, connect),
      throwsA(isA<HerdrNoSocketException>()),
    );
    expect(paths[host], isNull);
  });

  test('a host edited in anything the lookup depends on looks it up '
      'again', () async {
    await paths.connect(_host(), lookup, connect);
    for (final other in [
      _host(address: 'pc2'),
      _host(port: 2222),
      _host(user: 'you'),
      _host(kind: HerdrKind.herdr),
      _host(session: 'work'),
    ]) {
      expect(paths[other], isNull, reason: SocketPaths.keyOf(other));
      await paths.connect(other, lookup, connect);
    }
    expect(lookups, hasLength(6));
  });

  test('a kept herdr-core socket keeps whether HC_SOCKET named it', () async {
    final host = _host();
    const named = (path: '/run/a.sock', named: true);
    final got = <HcSocket>[];
    Future<HcSocket> hcLookup() async {
      lookups.add(named.path);
      return named;
    }

    Future<String> hcConnect(HcSocket socket) async {
      got.add(socket);
      return connect(socket.path);
    }

    await paths.connect(host, hcLookup, hcConnect);
    await paths.connect(host, hcLookup, hcConnect);
    expect(lookups, hasLength(1));
    expect(got, [named, named]);
  });

  group('of links that look the path up at once', () {
    /// Starts a link to [host] whose lookup and connect end when the test
    /// completes them; its connect is the second completer.
    (Completer<String>, Completer<String>, Future<String>) start(Host host) {
      final found = Completer<String>(), dialed = Completer<String>();
      final link = paths.connect(host, () => found.future, (path) {
        connects.add(path);
        return dialed.future;
      });
      return (found, dialed, link);
    }

    for (final olderLast in [false, true]) {
      test('the path of the later lookup is kept, whichever connect ends '
          '${olderLast ? 'last' : 'first'}', () async {
        final host = _host();
        final (oldFound, oldDialed, oldLink) = start(host);
        final (newFound, newDialed, newLink) = start(host);
        newFound.complete('/run/new.sock');
        oldFound.complete('/run/old.sock');
        await pumpEventQueue();
        expect(connects, ['/run/new.sock', '/run/old.sock']);
        final dials = [(newDialed, newLink), (oldDialed, oldLink)];
        for (final (dialed, link) in olderLast ? dials : dials.reversed) {
          dialed.complete('client');
          await link;
        }
        expect(paths[host], '/run/new.sock');
      });
    }

    test('an older one that connects after the later one failed keeps '
        'nothing', () async {
      final host = _host();
      final (oldFound, oldDialed, oldLink) = start(host);
      final (newFound, newDialed, newLink) = start(host);
      newFound.complete('/run/new.sock');
      oldFound.complete('/run/old.sock');
      await pumpEventQueue();
      newDialed.completeError(
        const HerdrTimeoutException('hello', Duration.zero),
      );
      await expectLater(newLink, throwsA(isA<HerdrTimeoutException>()));
      oldDialed.complete('client');
      expect(await oldLink, 'client');
      expect(paths[host], isNull);
    });

    test('in any order of their steps, the path kept is one whose connect '
        'ended before a later lookup started, and that of the latest lookup '
        'once it connects', () async {
      for (var seed = 0; seed < 500; seed++) {
        final random = Random(seed);
        final host = _host();
        final paths = SocketPaths();
        final n = 1 + random.nextInt(4);
        var started = 0;
        final settled = <Future<void>>[];
        // In the order they started; each link's finds /run/<link>.sock.
        final lookups = <int>[];
        final found = <int, Completer<String>>{};
        final dials = <(String, Completer<String>)>[];
        // Of each lookup whose path connected: whether a later one started.
        final overtaken = <int, bool>{};
        while (true) {
          final steps = <void Function()>[
            if (started < n)
              () {
                final i = started++;
                final link = paths.connect(
                  host,
                  () {
                    lookups.add(i);
                    return (found[i] = Completer()).future;
                  },
                  (path) {
                    final dialed = Completer<String>();
                    dials.add((path, dialed));
                    return dialed.future;
                  },
                );
                settled.add(link.then((_) {}, onError: (_) {}));
              },
            for (final MapEntry(key: i, value: f) in found.entries)
              if (!f.isCompleted) () => f.complete('/run/$i.sock'),
            for (final (path, dialed) in dials)
              if (!dialed.isCompleted)
                () => switch (random.nextInt(3)) {
                  0 => dialed.completeError(
                    HerdrNoSocketException(
                      path,
                      'hello',
                      SSHChannelOpenError(2, 'x'),
                    ),
                  ),
                  1 => dialed.completeError(
                    const HerdrTimeoutException('hello', Duration.zero),
                  ),
                  _ => () {
                    final i = int.parse(RegExp(r'\d+').firstMatch(path)![0]!);
                    // A dial of a kept path does not count: it looked
                    // nothing up.
                    if (found[i]?.isCompleted ?? false) {
                      overtaken.putIfAbsent(i, () => lookups.last != i);
                    }
                    dialed.complete('client');
                  }(),
                },
          ];
          if (steps.isEmpty) break;
          steps[random.nextInt(steps.length)]();
          await Future<void>.delayed(Duration.zero);
        }
        await Future.wait(settled);
        final kept = paths[host] as String?;
        final reason = 'seed $seed: lookups $lookups, connected $overtaken';
        if (lookups.isNotEmpty && overtaken.containsKey(lookups.last)) {
          expect(kept, '/run/${lookups.last}.sock', reason: reason);
        }
        if (kept != null) {
          final i = int.parse(RegExp(r'\d+').firstMatch(kept)![0]!);
          expect(overtaken[i], isFalse, reason: reason);
        }
      }
    });
  });

  test('a host with another id but the same server and session shares the '
      'path', () async {
    await paths.connect(_host(), lookup, connect);
    final twin = Host(
      id: 'h2',
      label: 'twin',
      address: 'pc',
      user: 'me',
      auth: SshAuth.tailscale,
      herdrKind: HerdrKind.herdrApp,
    );
    expect(paths[twin], '/run/a.sock');
  });
}
