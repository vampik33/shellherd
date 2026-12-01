import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/notify/watch_hub.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/link_wake.dart';
import 'package:shellherd/ssh/ssh_connector.dart';

import '../support/memory_secret_store.dart';
import '../support/poll.dart';
import '../support/recording_notifier.dart';

/// A [LinkWake] that tells whether anyone listens.
class _CountingWake extends LinkWake {
  bool get listening => hasListeners;
}

void main() {
  test('WatchHub.ssh gives each watcher\'s link the wake', () async {
    final dir = await Directory.systemTemp.createTemp('shellherd-wake-');
    addTearDown(() => dir.delete(recursive: true));
    final hosts = HostStore(JsonFile(File('${dir.path}/hosts.json')));
    await hosts.save(
      Host(
        id: 'a',
        label: 'box-a',
        address: '127.0.0.1',
        port: 1,
        user: 'me',
        keyId: 'missing',
        notify: true,
      ),
    );
    final wake = _CountingWake();
    addTearDown(wake.dispose);
    final hub = WatchHub.ssh(
      hosts,
      SshConnector(
        knownHosts: KnownHosts(JsonFile(File('${dir.path}/known_hosts.json'))),
        keys: KeyStore(MemorySecretStore()),
        askTrust: (_, _) async => false,
      ),
      RecordingNotifier(),
      wake: wake,
    );
    await hub.reload();
    await until(() => hub.count == 1, 'the watcher');
    expect(wake.listening, isTrue);
    hub.dispose();
    expect(wake.listening, isFalse);
  });
}
