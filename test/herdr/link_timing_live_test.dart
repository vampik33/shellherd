/// The timing logs of a link (lib/timing.dart) over a real SSH connection
/// to a throwaway sshd, through a [NetProxy] that adds latency: each step
/// is named, in order, and the delay shows in them. herdr and herdr-core
/// run in throwaway sessions. Skipped when a program is missing.
@Tags(['sshd', 'herdr', 'hc'])
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/socket_paths.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/timing.dart';

import '../support/hc_test_session.dart';
import '../support/herdr_test_session.dart';
import '../support/memory_secret_store.dart';
import '../support/net_proxy.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

/// One way: a round trip through the proxy takes twice this.
/// Long enough that a login on 127.0.0.1 alone, about 150 ms with Dart's
/// crypto, cannot pass for four round trips.
const latency = Duration(milliseconds: 100);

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
  late List<String> logs;
  HerdrConnection? link;

  Future<void> startSshd() async {
    dir = await Directory.systemTemp.createTemp('shellherd-timing-');
    sshd = await TestSshd.start();
    proxy = await NetProxy.start(sshd.port);
    proxy.latency = latency;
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
      timeout: const Duration(seconds: 5),
    );
    logs = [];
    timingLogs = true;
    addTearDown(() => timingLogs = false);
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null && message.startsWith('shellherd: timing ')) {
        logs.add(message.substring('shellherd: timing '.length));
      }
    };
    addTearDown(() => debugPrint = print);
  }

  Future<void> stopSshd() async {
    link?.dispose();
    link = null;
    await proxy.close();
    await sshd.stop();
    await dir.delete(recursive: true);
  }

  Host host(HerdrKind kind, String session, {String? socket}) => Host(
    id: 'h1',
    label: 'slowbox',
    address: '127.0.0.1',
    port: proxy.port,
    user: Platform.environment['USER']!,
    keyId: keyId,
    herdrKind: kind,
    herdrSession: session,
    herdrSocket: socket,
  );

  /// Opens a link to [target] with [paths] until it is live, closes it, and
  /// gives the logs it made.
  Future<List<String>> linkOnce(Host target, SocketPaths paths) async {
    final from = logs.length;
    final once = HerdrConnection(
      sshLinkOpener(connector, target, socketPaths: paths),
      name: 'slowbox',
    )..connect();
    try {
      await until(() => once.state.value is LinkLive, 'live');
    } finally {
      once.dispose();
    }
    return logs.sublist(from);
  }

  bool looksUp(List<String> logs, String lookup) =>
      logs.any((l) => l.startsWith('$lookup: '));

  /// The milliseconds of the first log that starts with [step].
  int ms(String step) {
    final line = logs.firstWhere((l) => l.startsWith('$step: '));
    return int.parse(RegExp(r': (\d+) ms$').firstMatch(line)![1]!);
  }

  /// Each of [steps] logged once, without failing, in this order.
  void expectSteps(List<String> steps) {
    final at = [
      for (final step in steps) logs.indexWhere((l) => l.startsWith('$step: ')),
    ];
    expect(at, isNot(contains(-1)), reason: 'logs: $logs');
    expect(at, orderedEquals([...at]..sort()), reason: 'logs: $logs');
    expect(logs.where((l) => l.endsWith('(failed)')), isEmpty);
  }

  /// A login takes several round trips: key exchange and authentication.
  void expectLatencyShows() {
    expect(ms('slowbox: tcp connect'), lessThan(ms('slowbox: ssh login')));
    expect(
      ms('slowbox: ssh login'),
      greaterThanOrEqualTo(4 * latency.inMilliseconds),
    );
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

    test('each step of a link is logged, in order', () async {
      link = HerdrConnection(
        sshLinkOpener(connector, host(HerdrKind.herdr, herdr.name)),
        name: 'slowbox',
      )..connect();
      await until(() => link!.state.value is LinkLive, 'live');
      expectSteps([
        'slowbox: tcp connect',
        'slowbox: ssh login',
        'config dir lookup',
        'slowbox: herdr connect',
        'slowbox: link open',
        'slowbox: link live',
      ]);
      expectLatencyShows();
    });

    test('a second link to the same session skips the lookup', () async {
      final paths = SocketPaths();
      final target = host(HerdrKind.herdr, herdr.name);
      expect(looksUp(await linkOnce(target, paths), 'config dir lookup'), isTrue);
      expect(paths[target], isNotNull);
      expect(looksUp(await linkOnce(target, paths), 'config dir lookup'), isFalse);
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

    test('each step of a link is logged, in order', () async {
      link = HerdrConnection(
        sshLinkOpener(connector, host(HerdrKind.herdrApp, core.name)),
        name: 'slowbox',
      )..connect();
      await until(() => link!.state.value is LinkLive, 'live');
      expectSteps([
        'slowbox: tcp connect',
        'slowbox: ssh login',
        'socket dir lookup',
        'slowbox: herdr-core connect',
        'slowbox: link open',
        'slowbox: link live',
      ]);
      expectLatencyShows();
    });

    test('a second link to the same session skips the lookup', () async {
      final paths = SocketPaths();
      final target = host(HerdrKind.herdrApp, core.name);
      expect(looksUp(await linkOnce(target, paths), 'socket dir lookup'), isTrue);
      expect(paths[target], (path: core.socketPath, named: false));
      expect(looksUp(await linkOnce(target, paths), 'socket dir lookup'), isFalse);
    });

    test('a kept path where no core listens is looked up again, in the same '
        'attempt', () async {
      final paths = SocketPaths();
      final target = host(HerdrKind.herdrApp, core.name);
      paths[target] = (path: '${dir.path}/moved.sock', named: false);
      final made = await linkOnce(target, paths);
      expect(looksUp(made, 'socket dir lookup'), isTrue);
      expect(made.where((l) => l.startsWith('slowbox: link attempt')), isEmpty);
      expect(paths[target], (path: core.socketPath, named: false));
    });

    test('a socket set by hand is not kept', () async {
      final paths = SocketPaths();
      final target = host(
        HerdrKind.herdrApp,
        core.name,
        socket: core.socketPath,
      );
      expect(looksUp(await linkOnce(target, paths), 'socket dir lookup'), isFalse);
      expect(paths[target], isNull);
    });

    test('a failed attempt is logged as failed', () async {
      proxy.refuse = true;
      link = HerdrConnection(
        sshLinkOpener(connector, host(HerdrKind.herdrApp, core.name)),
        name: 'slowbox',
        backoff: (_) => const Duration(minutes: 1),
      )..connect();
      await until(() => link!.state.value is LinkReconnecting, 'the failure');
      expect(
        logs.last,
        allOf(startsWith('slowbox: link attempt: '), endsWith('(failed)')),
      );
    });
  });
}
