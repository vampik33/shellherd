import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'support/net_proxy.dart';
import 'support/poll.dart';

/// An echo server on 127.0.0.1: it sends back what it gets, and closes its
/// side when the client closes its own.
Future<ServerSocket> echoServer() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((s) => s.listen(s.add, onDone: s.close, onError: (_) {}));
  return server;
}

/// A client of [proxy] that collects what it gets.
class Client {
  Client._(this.socket) {
    socket.listen(received.addAll, onDone: _end, onError: (Object _) => _end());
  }

  static Future<Client> connect(NetProxy proxy) async =>
      Client._(await Socket.connect(InternetAddress.loopbackIPv4, proxy.port));

  final Socket socket;
  final received = <int>[];
  final done = Completer<void>();

  void _end() {
    if (!done.isCompleted) done.complete();
  }
}

void main() {
  late ServerSocket echo;
  late NetProxy proxy;

  setUp(() async {
    echo = await echoServer();
    proxy = await NetProxy.start(echo.port);
  });

  tearDown(() async {
    await proxy.close();
    await echo.close();
  });

  test('carries data both ways, in order', () async {
    final client = await Client.connect(proxy);
    final sent = Uint8List.fromList([for (var i = 0; i < 300000; i++) i % 251]);
    client.socket.add(sent);
    await until(() => client.received.length == sent.length, 'all echoed');
    expect(client.received, sent);
    expect(proxy.connections, 1);
  });

  test('counts the bytes delivered to the client only', () async {
    final client = await Client.connect(proxy);
    client.socket.add(Uint8List(1000));
    await until(() => client.received.length == 1000, 'all echoed');
    // The echo's way back, not the way out.
    expect(proxy.downloaded, 1000);
  });

  test('a close on one side reaches the other, and ends the link', () async {
    final client = await Client.connect(proxy);
    client.socket.add([1, 2, 3]);
    await client.socket.close();
    await client.done.future.timeout(const Duration(seconds: 5));
    expect(client.received, [1, 2, 3]);
    await until(() => proxy.connections == 0, 'link gone');
  });

  test('latency delays each direction', () async {
    proxy.latency = const Duration(milliseconds: 150);
    final client = await Client.connect(proxy);
    final watch = Stopwatch()..start();
    client.socket.add([7]);
    await until(() => client.received.isNotEmpty, 'echo');
    // One way out and one back.
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 300)),
    );
  });

  test('a rate cap slows a large transfer', () async {
    proxy.bytesPerSecond = 200 * 1024;
    final client = await Client.connect(proxy);
    final watch = Stopwatch()..start();
    client.socket.add(Uint8List(100 * 1024));
    await until(
      () => client.received.length == 100 * 1024,
      'all echoed',
      within: const Duration(seconds: 10),
    );
    // Each direction carries it at the cap: half a second at least.
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 450)),
    );
  });

  test('a stall holds data without closing, and resume delivers it', () async {
    final client = await Client.connect(proxy);
    client.socket.add([1]);
    await until(() => client.received.length == 1, 'first echo');
    proxy.stall();
    client.socket.add([2, 3]);
    await until(() => proxy.held == 2, 'bytes held');
    expect(client.received, [1]);
    expect(client.done.isCompleted, isFalse);
    expect(proxy.connections, 1);
    proxy.resume();
    await until(() => client.received.length == 3, 'held data delivered');
    expect(client.received, [1, 2, 3]);
  });

  test('reset drops every open connection', () async {
    final a = await Client.connect(proxy);
    final b = await Client.connect(proxy);
    await until(() => proxy.connections == 2, 'both linked');
    proxy.reset();
    await a.done.future.timeout(const Duration(seconds: 5));
    await b.done.future.timeout(const Duration(seconds: 5));
    expect(proxy.connections, 0);
    // A new connection works again.
    final c = await Client.connect(proxy);
    c.socket.add([9]);
    await until(() => c.received.length == 1, 'echo after reset');
  });

  test('reset during a stall drops the held data too', () async {
    final client = await Client.connect(proxy);
    await until(() => proxy.connections == 1, 'linked');
    proxy.stall();
    client.socket.add([1, 2]);
    await until(() => proxy.held == 2, 'bytes held');
    proxy.reset();
    await client.done.future.timeout(const Duration(seconds: 5));
    proxy.resume();
    expect(client.received, isEmpty);
  });

  test('refuse closes new connections at once', () async {
    proxy.refuse = true;
    final client = await Client.connect(proxy);
    await client.done.future.timeout(const Duration(seconds: 5));
    expect(proxy.accepted, 1);
    expect(proxy.connections, 0);
  });
}
