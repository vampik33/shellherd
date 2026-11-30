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

  SshConnector connector() => SshConnector(
    knownHosts: KnownHosts(JsonFile(knownHostsFile())),
    keys: KeyStore(MemorySecretStore()),
    askTrust: (_, _) async => fail('nothing asks before the network'),
  );

  Host host(SshAuth auth) => Host(
    id: 'h1',
    label: 'workbox',
    address: 'workbox.invalid',
    user: 'dev',
    auth: auth,
    keyId: auth == SshAuth.key ? 'k1' : null,
  );

  /// What [SshConnector.open] throws for [host].
  Future<SshConnectException> failure(Host host) async {
    try {
      await connector().open(host);
    } on SshConnectException catch (e) {
      return e;
    }
    fail('opened');
  }

  group('SshConnector before the network', () {
    for (final (what, content) in [
      ('is no JSON', 'x'),
      (
        'has an entry without a fingerprint',
        '{"workbox.invalid:22": {"type": "ssh-ed25519"}}',
      ),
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
        await KnownHosts(JsonFile(knownHostsFile())).trust(
          'workbox.invalid',
          22,
          const HostKey('ssh-ed25519', 'SHA256:x'),
        );
        final error = await failure(host(auth));
        expect(error, isA<SshSecretsMissing>());
        final banner = sshFailureBanner(error, ('Retry', () {}));
        expect(
          banner.message,
          'The saved $what for dev@workbox.invalid is missing on this '
          'phone. Edit the host.',
        );
        expect(banner.action, isNull, reason: 'trying again cannot help');
      });
    }
  });
}
