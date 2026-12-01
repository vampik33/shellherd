/// A herdr or herdr-core link over a real SSH connection to a throwaway
/// sshd, through a [NetProxy] that stalls it the way a dead mobile network
/// does: the connection's own liveness (see [LinkLiveness]) ends it long
/// before the link's refresh or heartbeat would notice, and the link comes
/// back once the network does. herdr and herdr-core run in throwaway
/// sessions. Skipped when a program is missing.
@Tags(['sshd', 'herdr', 'hc'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/link_wake.dart';
import 'package:shellherd/ssh/ssh_connector.dart';

import '../support/hc_test_session.dart';
import '../support/herdr_test_session.dart';
import '../support/memory_secret_store.dart';
import '../support/net_proxy.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

Future<void> main() async {
  final noSshd = TestSshd.binary == null ? 'no sshd' : null;
  final herdrSkip =
      noSshd ??
      (await HerdrTestSession.herdrAvailable() ? null : 'herdr is not on PATH');
  final hcSkip =
      noSshd ?? (await HcTestSession.available() ? null : 'hc is not on PATH');

  late Directory dir;
  late TestSshd sshd;
  late NetProxy proxy;
  late SshConnector connector;
  late String keyId;
  late LinkWake wake;
  HerdrConnection? link;

  Future<void> startSshd() async {
    dir = await Directory.systemTemp.createTemp('shellherd-slow-');
    sshd = await TestSshd.start();
    proxy = await NetProxy.start(sshd.port);
    final keys = KeyStore(MemorySecretStore());
    keyId = await keys.generate();
    await sshd.authorize(await keys.publicLine(keyId));
    final knownHosts = KnownHosts(
      JsonFile(File('${dir.path}/known_hosts.json')),
    );
    await knownHosts.trust('127.0.0.1', proxy.port, sshd.hostKey);
    connector = SshConnector(
      knownHosts: knownHosts,
      keys: keys,
      askTrust: (_, _) async => false,
      timeout: const Duration(seconds: 2),
      liveIdle: const Duration(milliseconds: 300),
      liveDeadline: const Duration(milliseconds: 600),
    );
    wake = LinkWake()..addListener(connector.checkLinks);
  }

  Future<void> stopSshd() async {
    link?.dispose();
    link = null;
    wake.dispose();
    await proxy.close();
    await sshd.stop();
    await dir.delete(recursive: true);
  }

  Host host(HerdrKind kind, String session) => Host(
    id: 'h1',
    label: 'slowbox',
    address: '127.0.0.1',
    port: proxy.port,
    user: Platform.environment['USER']!,
    keyId: keyId,
    herdrKind: kind,
    herdrSession: session,
  );

  /// A link whose own checks would take a minute to see a stall, and whose
  /// retries wait a minute unless woken.
  HerdrConnection connect(Host host) => link = HerdrConnection(
    sshLinkOpener(connector, host, timeout: const Duration(seconds: 2)),
    wake: wake,
    refreshEvery: const Duration(minutes: 1),
    backoff: (_) => const Duration(minutes: 1),
  )..connect();

  Future<void> live() => until(
    () => link!.state.value is LinkLive,
    'live',
    within: const Duration(seconds: 15),
  );

  /// A stall shows within the liveness' idle and deadline, far below the
  /// link's own minute; a wake after the network is back reconnects at
  /// once, without the minute's backoff.
  Future<void> stallAndRecover() async {
    await live();
    proxy.stall();
    final watch = Stopwatch()..start();
    await until(
      () => link!.state.value is LinkReconnecting,
      'the stall to show',
      within: const Duration(seconds: 5),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    // The stalled connection is dead to the client: drop it, as a network
    // switch does, and let new ones through.
    proxy.reset();
    proxy.resume();
    await until(
      () => switch (link!.state.value) {
        LinkReconnecting(retryAt: _?) => true,
        _ => false,
      },
      'the wait',
    );
    wake.wake();
    await live();
  }

  group('herdr', skip: herdrSkip ?? false, () {
    late HerdrTestSession herdr;

    setUp(() async {
      herdr = await HerdrTestSession.start();
      await startSshd();
    });
    tearDown(() async {
      await stopSshd();
      await herdr.stop();
    });

    test('a stall ends the link fast, and a wake brings it back', () async {
      connect(host(HerdrKind.herdr, herdr.name));
      await stallAndRecover();
    });
  });

  group('herdr-core', skip: hcSkip ?? false, () {
    late HcTestSession core;

    setUp(() async {
      core = await HcTestSession.start();
      await startSshd();
    });
    tearDown(() async {
      await stopSshd();
      await core.stop();
    });

    test('a stall ends the link fast, and a wake brings it back', () async {
      connect(host(HerdrKind.herdrApp, core.name));
      await stallAndRecover();
    });

    test('a wake while live keeps a link that answers', () async {
      connect(host(HerdrKind.herdrApp, core.name));
      await live();
      proxy.latency = const Duration(milliseconds: 100);
      wake.wake();
      await until(() => connector.livePings >= 1, 'the check');
      // Past the deadline: still the same live link.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(link!.state.value, isA<LinkLive>());
    });
  });
}
