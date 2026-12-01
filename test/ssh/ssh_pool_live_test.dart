/// [SshPool] over a real SSH connection to a throwaway sshd, through a
/// [NetProxy] that counts the logins: the herdr screen's link, a mosh
/// start and its kill share one, a new link within the linger reuses it,
/// and a drop or an eviction ends it. herdr-core runs in a throwaway
/// session. Skipped when a program is missing.
@Tags(['sshd', 'hc'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/ssh/ssh_pool.dart';
import 'package:shellherd/terminal/mosh_shell_session.dart';
import 'package:xterm/xterm.dart';

import '../support/hc_test_session.dart';
import '../support/memory_secret_store.dart';
import '../support/mosh_servers.dart';
import '../support/net_proxy.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

Future<void> main() async {
  final skip = TestSshd.binary == null
      ? 'no sshd'
      : await HcTestSession.available()
      ? null
      : 'hc is not on PATH';
  final hasMosh =
      (await Process.run('sh', ['-c', 'command -v mosh-server'])).exitCode == 0;

  group('SshPool', skip: skip ?? false, () {
    late Directory dir;
    late HcTestSession core;
    late TestSshd sshd;
    late NetProxy proxy;
    late SshConnector connector;
    late Host host;
    late SshPool pool;
    final links = <HerdrConnection>[];

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('shellherd-pool-');
      core = await HcTestSession.start();
      sshd = await TestSshd.start();
      proxy = await NetProxy.start(sshd.port);
      final keys = KeyStore(MemorySecretStore());
      final keyId = await keys.generate();
      await sshd.authorize(await keys.publicLine(keyId));
      final knownHosts = KnownHosts(
        JsonFile(File('${dir.path}/known_hosts.json')),
      );
      await knownHosts.trust('127.0.0.1', proxy.port, sshd.hostKey);
      connector = SshConnector(
        knownHosts: knownHosts,
        keys: keys,
        askTrust: (_, _) async => false,
        timeout: const Duration(seconds: 5),
      );
      host = Host(
        id: 'h1',
        label: 'poolbox',
        address: '127.0.0.1',
        port: proxy.port,
        user: Platform.environment['USER']!,
        keyId: keyId,
        herdrKind: HerdrKind.herdrApp,
        herdrSession: core.name,
        mosh: true,
      );
      pool = SshPool.of(connector, linger: const Duration(seconds: 2));
    });
    tearDown(() async {
      for (final link in links) {
        link.dispose();
      }
      links.clear();
      pool.evictHost(host.id);
      await proxy.close();
      await sshd.stop();
      await core.stop();
      await dir.delete(recursive: true);
    });

    /// A herdr screen's link of [host] over [pool], live.
    Future<HerdrConnection> live() async {
      final link = HerdrConnection(
        sshLinkOpener(connector, host, pool: pool),
        name: 'poolbox',
        backoff: (_) => const Duration(milliseconds: 10),
      );
      links.add(link);
      link.connect();
      await until(() => link.state.value is LinkLive, 'live');
      return link;
    }

    /// Closes [link], as when its screen closes.
    void drop(HerdrConnection link) {
      links.remove(link);
      link.dispose();
    }

    test('a new link within the linger needs no login; after it, one', () async {
      drop(await live());
      drop(await live());
      expect(proxy.accepted, 1);
      await until(() => proxy.connections == 0, 'the linger to end');
      expect(pool.size, 0);
      await live();
      expect(proxy.accepted, 2);
    });

    test('a dropped link logs in again on a new connection', () async {
      final link = await live();
      proxy.reset();
      await until(
        () => proxy.accepted == 2 && link.state.value is LinkLive,
        'live again',
      );
      expect(proxy.connections, 1);
      expect(pool.size, 1);
    });

    test('a link that finds no server leaves no connection', () async {
      host = Host(
        id: host.id,
        label: host.label,
        address: host.address,
        port: host.port,
        user: host.user,
        keyId: host.keyId,
        herdrKind: HerdrKind.herdrApp,
        herdrSession: 'shellherd-pool-none',
      );
      final link = HerdrConnection(sshLinkOpener(connector, host, pool: pool));
      links.add(link);
      link.connect();
      await until(() => link.state.value is LinkNoServer, 'no server');
      expect(pool.size, 0, reason: 'released as broken');
      await until(() => proxy.connections == 0, 'the connection to close');
    });

    test('a closed link ends its herdr-core channels; the connection '
        'lingers', () async {
      // The core's end of each open channel: a connected socket at its
      // path.
      int coreChannels() => (Process.runSync('ss', ['-xH']).stdout as String)
          .split('\n')
          .where((l) => l.contains(' ESTAB ') && l.contains(core.socketPath))
          .length;
      // Long enough that only the link's close can end the channels.
      pool = SshPool.of(connector, linger: const Duration(minutes: 1));
      final link = await live();
      expect(coreChannels(), greaterThan(0));
      drop(link);
      await until(() => coreChannels() == 0, 'no channel to the core');
      expect(proxy.connections, 1, reason: 'the connection lingers');
    });

    test('evictHost closes the idle connection at once', () async {
      drop(await live());
      expect(proxy.connections, 1, reason: 'it lingers');
      pool.evictHost(host.id);
      await until(() => proxy.connections == 0, 'the connection to close');
    });

    test(
      'mosh starts and ends its server over the link\'s connection',
      skip: hasMosh ? false : 'mosh-server is not installed',
      () async {
        final before = moshServers(sshd.port);
        addTearDown(() => killMoshServersSince(before, sshd.port));
        await live();
        final terminal = Terminal()..resize(80, 24);
        final session = await MoshShellSession.start(
          ssh: () => pool.lease(host),
          quietSsh: () => pool.lease(host, unattended: true),
          host: host,
          terminal: terminal,
          timeout: const Duration(seconds: 5),
        );
        terminal.textInput("printf 'pool%s\\n' ed\r");
        await until(
          () => terminal.buffer.getText().contains('pooled'),
          'the shell to answer',
        );
        expect(moshServers(sshd.port).difference(before), hasLength(1));
        session.close();
        await until(
          () => moshServers(sshd.port).difference(before).isEmpty,
          'the server to end',
        );
        expect(proxy.accepted, 1, reason: 'one login for all three');
        expect(pool.size, 1, reason: 'a kill that worked breaks nothing');
      },
    );
  });
}
