import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/ui/link_status.dart';

import '../support/memory_secret_store.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('shellherd-'));
  tearDown(() => dir.delete(recursive: true));

  File knownHostsFile() => File('${dir.path}/known_hosts.json');

  SshConnector connector({MemorySecretStore? secrets}) => SshConnector(
    knownHosts: KnownHosts(JsonFile(knownHostsFile())),
    keys: KeyStore(secrets ?? MemorySecretStore()),
    askTrust: (_, _) async => fail('nothing asks before the network'),
  );

  Host host(SshAuth auth) => Host(
    id: 'h1',
    label: 'workbox',
    address: 'workbox',
    user: 'dev',
    auth: auth,
    keyId: auth == SshAuth.key ? 'k1' : null,
  );

  /// What [SshConnector.open] throws for [host].
  Future<SshConnectException> failure(
    Host host, {
    MemorySecretStore? secrets,
  }) async {
    try {
      await connector(secrets: secrets).open(host);
    } on SshConnectException catch (e) {
      return e;
    }
    fail('opened');
  }

  test('linksPaused follows pauseLinks and resumeLinks', () {
    final c = connector();
    final seen = <bool>[];
    c.linksPaused.addListener(() => seen.add(c.linksPaused.value));
    expect(c.linksPaused.value, isFalse);
    c.pauseLinks();
    c.resumeLinks();
    expect(seen, [true, false]);
    expect(c.unattended.linksPaused.value, isFalse);
  });

  test('a server that closes at once fails each login as a network error, '
      'with nothing left unhandled', () async {
    // The race between the server's EOF and a failed write of the key
    // exchange shows in a few logins of a hundred.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((s) => s.destroy());
    final keys = KeyStore(MemorySecretStore());
    final knownHosts = KnownHosts(JsonFile(knownHostsFile()));
    await knownHosts.trust(
      '127.0.0.1',
      server.port,
      const HostKey('ssh-ed25519', 'SHA256:none'),
    );
    final c = SshConnector(
      knownHosts: knownHosts,
      keys: keys,
      askTrust: (_, _) async => fail('the key is trusted'),
    );
    final target = Host(
      id: 'h1',
      label: 'closer',
      address: '127.0.0.1',
      port: server.port,
      user: 'dev',
      keyId: await keys.generate(),
    );
    for (var i = 0; i < 2000; i++) {
      await expectLater(c.open(target), throwsA(isA<SshNetworkException>()));
    }
  });

  group('SshConnector before the network', () {
    for (final (what, content) in [
      ('is no JSON', 'x'),
      (
        'has an entry without a fingerprint',
        '{"workbox:22": {"type": "ssh-ed25519"}}',
      ),
      // Not a first use: a pin that does not read is no missing pin.
      ('has an entry that is no object', '{"workbox:22": "x"}'),
      ('has an empty entry', '{"workbox:22": null}'),
    ]) {
      test(
        'a known hosts file that $what fails as SshKnownHostsError',
        () async {
          await knownHostsFile().writeAsString(content);
          final error = await failure(host(SshAuth.key));
          expect(error, isA<SshKnownHostsError>());
          final banner = sshFailureBanner(error, ('Retry', () {}));
          expect(
            banner.message,
            'The phone could not read or save its trusted host keys.',
          );
        },
      );
    }

    for (final (auth, what) in [
      (SshAuth.key, 'key'),
      (SshAuth.password, 'password'),
    ]) {
      test('a ${auth.name} host whose $what is gone fails as '
          'SshSecretsMissing, not as a refused login', () async {
        await KnownHosts(JsonFile(knownHostsFile()))
            .trust('workbox', 22, const HostKey('ssh-ed25519', 'SHA256:x'));
        final error = await failure(host(auth));
        expect(error, isA<SshSecretsMissing>());
        final banner = sshFailureBanner(error, ('Retry', () {}));
        expect(
          banner.message,
          'The saved $what for dev@workbox is missing or does not '
          'read on this phone. Edit the host.',
        );
        expect(banner.action, isNull, reason: 'trying again cannot help');
      });
    }

    test('a password host reads the password of its own slot', () async {
      await KnownHosts(JsonFile(knownHostsFile()))
          .trust('workbox', 22, const HostKey('ssh-ed25519', 'SHA256:x'));
      final secrets = MemorySecretStore()
        ..values['ssh-password.h1'] = 'the password under the host id';
      final error = await failure(
        Host(
          id: 'h1',
          label: 'workbox',
          address: 'workbox',
          user: 'dev',
          auth: SshAuth.password,
          passwordId: 's1',
        ),
        secrets: secrets,
      );
      expect(error, isA<SshSecretsMissing>());
    });

    test('a host with no trusted key and no saved key fails before it asks '
        'or reaches the network', () async {
      // connector() fails a trust prompt, and the login fails first.
      final error = await failure(host(SshAuth.key));
      expect(error, isA<SshSecretsMissing>());
    });

    test('a saved key that does not parse shows none of it', () async {
      await KnownHosts(JsonFile(knownHostsFile()))
          .trust('workbox', 22, const HostKey('ssh-ed25519', 'SHA256:x'));
      const secret = 'b3BlbnNzaC1rZXktdjEAAAAABG5vbmU';
      final secrets = MemorySecretStore()
        ..values['ssh-key.k1'] =
            '-----BEGIN OPENSSH PRIVATE KEY-----\n'
            '$secret!!\n'
            '-----END OPENSSH PRIVATE KEY-----\n';
      final error = await failure(host(SshAuth.key), secrets: secrets);
      expect(error, isA<SshSecretsMissing>());
      final banner = sshFailureBanner(error, ('Retry', () {}));
      for (final text in [banner.message, banner.detail ?? '', '$error']) {
        expect(text, isNot(contains(secret.substring(0, 12))));
      }
      expect(
        banner.message,
        'The saved key for dev@workbox is missing or does not read '
        'on this phone. Edit the host.',
      );
    });
  });
}
