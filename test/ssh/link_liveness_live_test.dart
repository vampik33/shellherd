/// The liveness of [SshConnector]'s connections (see [LinkLiveness]) over a
/// real SSH connection to a throwaway sshd, through a [NetProxy] that
/// stalls, slows and resets the link. Skipped when sshd is missing.
@Tags(['sshd'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/ssh/ssh_exec.dart';

import '../support/memory_secret_store.dart';
import '../support/net_proxy.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

void main() {
  final skip = TestSshd.binary == null ? 'sshd is not installed' : null;

  late Directory dir;
  late TestSshd sshd;
  late NetProxy proxy;
  late KeyStore keys;
  late KnownHosts knownHosts;
  late Host host;
  final open = <SSHClient>[];

  setUp(() async {
    if (skip != null) return;
    dir = await Directory.systemTemp.createTemp('shellherd-live-');
    sshd = await TestSshd.start();
    proxy = await NetProxy.start(sshd.port);
    keys = KeyStore(MemorySecretStore());
    final keyId = await keys.generate();
    await sshd.authorize(await keys.publicLine(keyId));
    knownHosts = KnownHosts(JsonFile(File('${dir.path}/known_hosts.json')));
    await knownHosts.trust('127.0.0.1', proxy.port, sshd.hostKey);
    host = Host(
      id: 'h1',
      label: 'test',
      address: '127.0.0.1',
      port: proxy.port,
      user: Platform.environment['USER']!,
      keyId: keyId,
    );
  });
  tearDown(() async {
    if (skip != null) return;
    for (final c in open) {
      c.close();
    }
    open.clear();
    await proxy.close();
    await sshd.stop();
    await dir.delete(recursive: true);
  });

  SshConnector connector({
    Duration idle = const Duration(milliseconds: 300),
    Duration deadline = const Duration(milliseconds: 600),
  }) => SshConnector(
    knownHosts: knownHosts,
    keys: keys,
    askTrust: (_, _) async => false,
    timeout: const Duration(seconds: 5),
    liveIdle: idle,
    liveDeadline: deadline,
  );

  Future<SSHClient> connect(SshConnector c) async {
    final client = await c.open(host);
    open.add(client);
    return client;
  }

  group('liveness', skip: skip ?? false, () {
    test('a stalled link ends within idle and deadline', () async {
      final client = await connect(connector());
      proxy.stall();
      final watch = Stopwatch()..start();
      await client.done.timeout(const Duration(seconds: 5));
      expect(client.isClosed, isTrue);
      // Idle, deadline and the time the stall began after the last byte.
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 2500)));
    });

    test('a slow link that answers stays open', () async {
      final c = connector();
      final client = await connect(c);
      // A round trip of 400 ms: slower than the idle time, within the
      // deadline.
      proxy.latency = const Duration(milliseconds: 200);
      await until(
        () => c.livePings >= 4,
        'four pings',
        within: const Duration(seconds: 15),
      );
      expect(client.isClosed, isFalse);
      expect(await sshExec(client, 'echo ok', const Duration(seconds: 5)), (
        'ok\n',
        0,
      ));
    });

    test('checkLinks ends a stalled link without waiting for idle', () async {
      final c = connector(idle: const Duration(minutes: 5));
      final client = await connect(c);
      proxy.stall();
      final watch = Stopwatch()..start();
      c.checkLinks();
      await client.done.timeout(const Duration(seconds: 5));
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
    });

    test('checkLinks keeps a link that answers', () async {
      final c = connector(idle: const Duration(minutes: 5));
      final client = await connect(c);
      c.checkLinks();
      expect(c.livePings, 1);
      // The server answers in order: once this reply is here, so is the
      // ping's.
      await sshExec(client, 'true', const Duration(seconds: 5));
      c.checkLinks();
      // Answered: the second check pings again.
      expect(c.livePings, 2);
      // Past the deadline, the link is still open.
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(client.isClosed, isFalse);
    });

    test('a paused link survives a stall, and resume ends it', () async {
      final c = connector();
      final client = await connect(c);
      c.pauseLinks();
      proxy.stall();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(client.isClosed, isFalse);
      c.resumeLinks();
      await client.done.timeout(const Duration(seconds: 3));
    });

    test('a link opened while paused starts paused', () async {
      final c = connector();
      c.pauseLinks();
      final client = await connect(c);
      proxy.stall();
      // Pings still go while paused, to keep the NAT mapping, but no
      // silence ends the link.
      await until(() => c.livePings >= 2, 'keepalive pings while paused');
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(client.isClosed, isFalse);
      final before = c.livePings;
      c.resumeLinks();
      expect(c.livePings, before + 1);
      await client.done.timeout(const Duration(seconds: 3));
    });

    test('a paused link that answers stays open after resume', () async {
      final c = connector();
      final client = await connect(c);
      c.pauseLinks();
      c.resumeLinks();
      expect(c.livePings, 1);
      await sshExec(client, 'true', const Duration(seconds: 5));
      expect(client.isClosed, isFalse);
    });

    test('a closed connection is no longer checked', () async {
      final c = connector(idle: const Duration(minutes: 5));
      final client = await connect(c);
      c.checkLinks();
      expect(c.livePings, 1);
      client.close();
      await client.done;
      await until(() => c.livePings == 0, 'forgotten');
    });
  });

  group('sshExecBytes over a slow link', skip: skip ?? false, () {
    test('a read slower than the timeout that keeps coming finishes', () async {
      final client = await connect(connector(idle: const Duration(minutes: 5)));
      proxy.bytesPerSecond = 100 * 1024;
      final watch = Stopwatch()..start();
      final (out, code) = await sshExecBytes(
        client,
        'head -c 300000 /dev/zero',
        const Duration(seconds: 1),
        readTimeout: const Duration(seconds: 20),
      );
      expect(out.length, 300000);
      expect(code, 0);
      // Longer than the timeout: only silence ends the read now.
      expect(watch.elapsed, greaterThan(const Duration(seconds: 2)));
    });

    test('output that keeps trickling ends at the cap', () async {
      final client = await connect(connector(idle: const Duration(minutes: 5)));
      final watch = Stopwatch()..start();
      await expectLater(
        sshExecBytes(
          client,
          'while :; do printf x; sleep 0.2; done',
          const Duration(seconds: 1),
          readTimeout: const Duration(seconds: 2),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('silence in the middle of a read ends it', () async {
      final client = await connect(connector(idle: const Duration(minutes: 5)));
      await expectLater(
        sshExecBytes(
          client,
          'printf start; sleep 30; printf end',
          const Duration(seconds: 1),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });
  });
}
