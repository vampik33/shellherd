import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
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
