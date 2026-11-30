import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/ids.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/key_store.dart';
import 'package:shellherd/ssh/known_hosts.dart';

import '../support/memory_secret_store.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('shellherd-'));
  tearDown(() => dir.delete(recursive: true));

  File fileNamed(String name) => File('${dir.path}/$name');

  group('JsonFile', () {
    test('a missing file reads as an empty object', () async {
      expect(await JsonFile(fileNamed('a.json')).read(), isEmpty);
    });

    test('a corrupt file is an error, not an empty store', () async {
      fileNamed('a.json').writeAsStringSync('{"hosts": [');
      await expectLater(
        JsonFile(fileNamed('a.json')).read(),
        throwsFormatException,
      );
      fileNamed('b.json').writeAsStringSync('[1]');
      await expectLater(
        JsonFile(fileNamed('b.json')).read(),
        throwsFormatException,
      );
    });

    test('concurrent updates all land, and no temp file is left', () async {
      final f = JsonFile(fileNamed('sub/a.json'));
      await Future.wait([
        for (var i = 0; i < 20; i++) f.update((d) => d['k$i'] = i),
      ]);
      expect((await f.read()).length, 20);
      // The lock file stays: removing it could split the lock.
      expect(
        Directory(
          '${dir.path}/sub',
        ).listSync().map((e) => e.uri.pathSegments.last),
        unorderedEquals(['a.json', 'a.json.lock']),
      );
    });

    test('two processes updating one file lose no update and leave whole '
        'JSON', () async {
      final path = fileNamed('shared.json').path;
      Future<ProcessResult> writer(String me) => Process.run('dart', [
        'run',
        'test/support/json_file_writer.dart',
        path,
        '150',
        me,
      ]);
      final results = await Future.wait([writer('a'), writer('bbbbbbbbbb')]);
      for (final r in results) {
        expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      }
      expect((await JsonFile(fileNamed('shared.json')).read())['n'], 300);
      expect(
        dir.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a write that cannot replace the file leaves no temp file', () async {
      // A directory where the file goes: the rename fails.
      Directory('${dir.path}/a.json/x').createSync(recursive: true);
      final f = JsonFile(fileNamed('a.json'));
      await expectLater(
        f.update((d) => d['k'] = 1),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        dir.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );
    });

    test('updateIf writes only when the change says so', () async {
      final path = fileNamed('a.json');
      final f = JsonFile(path);
      expect(await f.updateIf((d) => false), isFalse);
      expect(path.existsSync(), isFalse, reason: 'nothing written');
      expect(await f.updateIf((d) => (d['k'] = 1) == 1), isTrue);
      expect(await f.read(), {'k': 1});
      final written = path.lastModifiedSync();
      await f.updateIf((d) {
        d['k'] = 2; // changed in memory, but not written
        return false;
      });
      expect(await f.read(), {'k': 1});
      expect(path.lastModifiedSync(), written);
    });

    test('a read waits for the updates started before it', () async {
      final f = JsonFile(fileNamed('a.json'));
      final writes = [
        for (var i = 0; i < 5; i++) f.update((d) => d['k$i'] = i),
        f.update((_) => throw StateError('boom')),
      ];
      // Not awaited: the read alone must see all five.
      expect(await f.read(), {for (var i = 0; i < 5; i++) 'k$i': i});
      await expectLater(writes.last, throwsStateError);
    });

    test('a failed update does not block the next one', () async {
      final f = JsonFile(fileNamed('a.json'));
      await expectLater(
        f.update((_) => throw StateError('boom')),
        throwsStateError,
      );
      await f.update((d) => d['ok'] = true);
      expect(await f.read(), {'ok': true});
    });
  });

  group('HostStore', () {
    Host host(
      String id, {
      String label = 'workbox',
      String? session,
      bool disconnected = false,
    }) => Host(
      id: id,
      label: label,
      address: 'workbox.lan',
      user: 'dev',
      keyId: 'k1',
      herdrSession: session,
      disconnected: disconnected,
    );

    test('saves, replaces in place, keeps order, and removes', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(host('a'));
      await store.save(host('b', session: 'work'));
      await store.save(host('a', label: 'renamed'));
      final hosts = await store.list();
      expect(hosts.map((h) => h.id), ['a', 'b']);
      expect(hosts.first.label, 'renamed');
      expect(hosts.last.herdrSession, 'work');
      expect((await store.get('b'))!.port, 22);

      await store.remove('a');
      expect((await store.list()).map((h) => h.id), ['b']);
      expect(await store.get('a'), isNull);
    });

    test('the file holds no unset fields and round-trips', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(host('a'));
      final json = jsonDecode(fileNamed('hosts.json').readAsStringSync());
      final saved = (json as Map)['hosts'][0] as Map;
      expect(saved.containsKey('herdrSession'), isFalse);
      expect(Host.fromJson(saved.cast()).toJson(), saved);
    });

    test('rejects an empty address and a bad port', () {
      expect(
        () => Host(id: 'x', label: 'l', address: '', user: 'u', keyId: 'k'),
        throwsArgumentError,
      );
      expect(
        () => Host(
          id: 'x',
          label: 'l',
          address: 'a',
          port: 70000,
          user: 'u',
          keyId: 'k',
        ),
        throwsArgumentError,
      );
    });

    test('a host saved before passwords loads as a key host', () {
      final old = host('a').toJson()..remove('auth');
      final loaded = Host.fromJson(old);
      expect(loaded.auth, SshAuth.key);
      expect(loaded.keyId, 'k1');
    });

    test('a host saved before the Herdr app loads as a herdr host', () {
      final old = host('a').toJson()..remove('herdrKind');
      expect(Host.fromJson(old).herdrKind, HerdrKind.herdr);
    });

    test('a Herdr app host round-trips', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(
        Host(
          id: 'h',
          label: 'l',
          address: 'a',
          user: 'u',
          keyId: 'k',
          herdrKind: HerdrKind.herdrApp,
        ),
      );
      expect((await store.list()).single.herdrKind, HerdrKind.herdrApp);
    });

    test('a host saved before Disconnect loads as connected', () {
      final old = host('a').toJson()..remove('disconnected');
      expect(Host.fromJson(old).disconnected, isFalse);
    });

    test('only a connected host with notify on is watched', () {
      Host h({required bool notify, required bool disconnected}) => Host(
        id: 'a',
        label: 'l',
        address: 'a',
        user: 'u',
        keyId: 'k',
        notify: notify,
        disconnected: disconnected,
      );
      expect(h(notify: true, disconnected: false).watched, isTrue);
      expect(h(notify: true, disconnected: true).watched, isFalse);
      expect(h(notify: false, disconnected: false).watched, isFalse);
      expect(h(notify: false, disconnected: true).watched, isFalse);
    });

    test('setDisconnected changes one host in place and says if it changed, '
        'and the flag stays for the next store', () async {
      final path = fileNamed('hosts.json');
      final store = HostStore(JsonFile(path));
      await store.save(host('a'));
      await store.save(host('b', session: 'work'));

      expect(await store.setDisconnected('b', true), isTrue);
      expect(await store.setDisconnected('b', true), isFalse, reason: 'same');
      expect(await store.setDisconnected('gone', true), isFalse);
      final unchanged = path.readAsStringSync();
      expect(await store.setDisconnected('a', false), isFalse);
      expect(path.readAsStringSync(), unchanged);

      final hosts = await HostStore(JsonFile(path)).list();
      expect(hosts.map((h) => h.id), ['a', 'b']);
      expect(hosts.map((h) => h.disconnected), [false, true]);
      expect(hosts.last.herdrSession, 'work', reason: 'the rest is kept');

      expect(await store.setDisconnected('b', false), isTrue);
      expect((await store.get('b'))!.disconnected, isFalse);
    });

    test('a setDisconnected that runs with a save does not lose it', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(host('a'));
      await Future.wait([
        store.setDisconnected('a', true),
        store.save(host('b')),
      ]);
      final hosts = await store.list();
      expect(hosts.map((h) => h.id), ['a', 'b']);
      expect(hosts.first.disconnected, isTrue);
    });

    test('a save over a saved host keeps its disconnect, a new host keeps '
        'its own', () async {
      final path = fileNamed('hosts.json');
      final store = HostStore(JsonFile(path));
      await store.save(host('a'));
      await store.setDisconnected('a', true);
      await store.save(host('a', label: 'renamed'));
      var saved = (await store.get('a'))!;
      expect(saved.label, 'renamed');
      expect(saved.disconnected, isTrue);

      await store.setDisconnected('a', false);
      await store.save(host('a', disconnected: true));
      expect((await store.get('a'))!.disconnected, isFalse);

      await store.save(host('b', disconnected: true));
      expect((await store.get('b'))!.disconnected, isTrue);

      // A host saved before Disconnect came has no flag: it is connected.
      final json = jsonDecode(path.readAsStringSync()) as Map;
      ((json['hosts'] as List).first as Map).remove('disconnected');
      path.writeAsStringSync(jsonEncode(json));
      await store.save(host('a', label: 'old', disconnected: true));
      saved = (await store.get('a'))!;
      expect(saved.label, 'old');
      expect(saved.disconnected, isFalse);
    });

    for (final value in [true, false]) {
      for (final saveFirst in [true, false]) {
        test('a save from an old copy and a setDisconnected($value) queued '
            'together both land, the save ${saveFirst ? 'first' : 'last'}', () async {
          final store = HostStore(JsonFile(fileNamed('hosts.json')));
          await store.save(host('a', disconnected: !value));
          final save = host('a', label: 'renamed', disconnected: !value);
          await Future.wait([
            if (saveFirst) store.save(save),
            store.setDisconnected('a', value),
            if (!saveFirst) store.save(save),
          ]);
          final saved = (await store.list()).single;
          expect(saved.label, 'renamed');
          expect(saved.disconnected, value);
        });
      }
    }

    test('any host goes through the file and back unchanged', () {
      // Seeded, so that a failure repeats.
      final random = Random(7);
      T pick<T>(List<T> values) => values[random.nextInt(values.length)];
      String? maybe(String value) => random.nextBool() ? value : null;
      for (var i = 0; i < 500; i++) {
        final auth = pick(SshAuth.values);
        final saved = Host(
          id: randomId(),
          label: pick(['workbox', 'ünï · 💻', ' x ']),
          address: pick(['workbox.lan', '10.0.0.2', 'fe80::1', 'box']),
          port: 1 + random.nextInt(65535),
          user: pick(['dev', 'root', 'a b']),
          auth: auth,
          keyId: auth == SshAuth.key ? randomId() : null,
          passwordId: auth == SshAuth.password ? maybe(randomId()) : null,
          herdrKind: pick(HerdrKind.values),
          herdrSession: maybe('work'),
          herdrSocket: maybe('/run/herdr.sock'),
          mosh: random.nextBool(),
          moshServer: pick([Host.defaultMoshServer, '~/bin/mosh-server']),
          notify: random.nextBool(),
          disconnected: random.nextBool(),
        );
        final json = saved.toJson();
        final loaded = Host.fromJson(
          (jsonDecode(jsonEncode(json)) as Map).cast(),
        );
        expect(loaded.toJson(), json);
        expect(loaded.disconnected, saved.disconnected);
        expect(loaded.watched, saved.watched);
      }
    });

    test('a password host has no key, and the file holds no secret', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(
        Host(
          id: 'p',
          label: 'l',
          address: 'a',
          user: 'u',
          auth: SshAuth.password,
        ),
      );
      final saved = (await store.list()).single;
      expect(saved.auth, SshAuth.password);
      expect(saved.keyId, isNull);
      final json = jsonDecode(fileNamed('hosts.json').readAsStringSync());
      expect((json as Map)['hosts'][0], {
        'id': 'p',
        'label': 'l',
        'address': 'a',
        'port': 22,
        'user': 'u',
        'auth': 'password',
        'herdrKind': 'herdr',
        'mosh': false,
        'moshServer': 'mosh-server',
        'notify': false,
        'disconnected': false,
      });
    });

    test('a password lives in a slot of its own, or under the id of a host '
        'saved before slots', () {
      Host password({String? passwordId}) => Host(
        id: 'p',
        label: 'l',
        address: 'a',
        user: 'u',
        auth: SshAuth.password,
        passwordId: passwordId,
      );
      expect(password(passwordId: 's1').passwordSlot, 's1');
      expect(password().passwordSlot, 'p');
      expect(password(passwordId: 's1').toJson()['passwordId'], 's1');
      expect(password().toJson().containsKey('passwordId'), isFalse);
      expect(host('k').passwordSlot, isNull, reason: 'a key host has none');
      expect(
        () => Host(
          id: 'x',
          label: 'l',
          address: 'a',
          user: 'u',
          keyId: 'k',
          passwordId: 's1',
        ),
        throwsArgumentError,
      );
    });

    group('a save or remove that names the host it read', () {
      late HostStore store;
      setUp(() async {
        store = HostStore(JsonFile(fileNamed('hosts.json')));
        await store.save(host('a'));
      });

      test('lands while the saved host is still that one', () async {
        await store.save(host('a', label: 'renamed'), expected: host('a'));
        expect((await store.get('a'))!.label, 'renamed');
      });

      test('lands over a disconnect, which it does not own', () async {
        await store.setDisconnected('a', true);
        await store.save(host('a', label: 'renamed'), expected: host('a'));
        final saved = (await store.get('a'))!;
        expect(saved.label, 'renamed');
        expect(saved.disconnected, isTrue);
      });

      test('is refused, and writes nothing, once another save changed it', () async {
        await store.save(host('a', session: 'other'));
        final before = fileNamed('hosts.json').readAsStringSync();
        await expectLater(
          store.save(host('a', label: 'renamed'), expected: host('a')),
          throwsA(isA<HostChangedException>()),
        );
        await expectLater(
          store.remove('a', expected: host('a')),
          throwsA(isA<HostChangedException>()),
        );
        expect(fileNamed('hosts.json').readAsStringSync(), before);
      });

      test('a save is refused once the host is gone; a remove has nothing '
          'to do', () async {
        await store.remove('a');
        await expectLater(
          store.save(host('a', label: 'renamed'), expected: host('a')),
          throwsA(isA<HostChangedException>()),
        );
        await store.remove('a', expected: host('a'));
        expect(await store.list(), isEmpty);
      });

      test('a remove lands while the host is that one', () async {
        await store.setDisconnected('a', true);
        await store.remove('a', expected: host('a'));
        expect(await store.list(), isEmpty);
      });
    });

    test('a key host needs a key, a password host none', () {
      expect(
        () => Host(id: 'x', label: 'l', address: 'a', user: 'u'),
        throwsArgumentError,
      );
      expect(
        () => Host(
          id: 'x',
          label: 'l',
          address: 'a',
          user: 'u',
          auth: SshAuth.password,
          keyId: 'k',
        ),
        throwsArgumentError,
      );
    });

    test('a Tailscale host has no key and round-trips', () async {
      final store = HostStore(JsonFile(fileNamed('hosts.json')));
      await store.save(
        Host(
          id: 't',
          label: 'l',
          address: 'workbox',
          user: 'u',
          auth: SshAuth.tailscale,
        ),
      );
      final saved = (await store.list()).single;
      expect(saved.auth, SshAuth.tailscale);
      expect(saved.keyId, isNull);
      expect(
        () => Host(
          id: 'x',
          label: 'l',
          address: 'a',
          user: 'u',
          auth: SshAuth.tailscale,
          keyId: 'k',
        ),
        throwsArgumentError,
      );
    });

    test('new ids are 32 hex characters and differ', () {
      final a = randomId();
      expect(a, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(randomId(), isNot(a));
    });
  });

  group('KnownHosts', () {
    const key = HostKey('ssh-ed25519', 'SHA256:abc');

    test('trust, lookup and forget by address and port', () async {
      final kh = KnownHosts(JsonFile(fileNamed('known_hosts.json')));
      expect(await kh.lookup('WorkBox.lan', 22), isNull);
      await kh.trust('WorkBox.lan', 22, key);
      expect(await kh.lookup('workbox.lan', 22), key); // case-insensitive
      expect(await kh.lookup('workbox.lan', 2222), isNull); // per port
      await kh.forget('workbox.lan', 22);
      expect(await kh.lookup('workbox.lan', 22), isNull);
    });

    test('trust never replaces a trusted key', () async {
      final kh = KnownHosts(JsonFile(fileNamed('known_hosts.json')));
      const other = HostKey('ssh-ed25519', 'SHA256:xyz');
      expect(await kh.trust('h', 22, key), key);
      expect(await kh.trust('h', 22, other), key);
      expect(await kh.lookup('h', 22), key);
    });

    test('an entry that does not read is an error, never replaced', () async {
      for (final entry in ['"x"', 'null', '{"type": "ssh-ed25519"}']) {
        final file = fileNamed('known_hosts.json')
          ..writeAsStringSync('{"h:22": $entry}');
        final kh = KnownHosts(JsonFile(file));
        await expectLater(kh.lookup('h', 22), throwsA(anything));
        await expectLater(kh.trust('h', 22, key), throwsA(anything));
        expect(file.readAsStringSync(), '{"h:22": $entry}', reason: entry);
      }
    });

    test('an IPv6 address gets brackets so the port stays apart', () async {
      final kh = KnownHosts(JsonFile(fileNamed('known_hosts.json')));
      await kh.trust('fe80::1', 22, key);
      final json = jsonDecode(fileNamed('known_hosts.json').readAsStringSync());
      expect((json as Map).keys, ['[fe80::1]:22']);
      expect(await kh.lookup('fe80::1', 22), key);
    });
  });

  group('KeyStore', () {
    test('keeps a password per host, apart from the keys', () async {
      final secrets = MemorySecretStore();
      final keys = KeyStore(secrets);
      expect(await keys.password('h1'), isNull);
      await keys.savePassword('h1', 'pw 1');
      await keys.savePassword('h2', 'pw 2');
      expect(await keys.password('h1'), 'pw 1');
      expect(await keys.ids(), isEmpty, reason: 'a password is no key');
      await keys.deletePassword('h1');
      expect(await keys.password('h1'), isNull);
      expect(secrets.values, {'ssh-password.h2': 'pw 2'});
    });

    test('generates distinct ed25519 keys and lists them', () async {
      final secrets = MemorySecretStore()..values['other'] = 'x';
      final keys = KeyStore(secrets);
      final a = await keys.generate();
      final b = await keys.generate(comment: 'phone');
      expect(await keys.ids(), unorderedEquals([a, b]));
      final lineA = await keys.publicLine(a);
      expect(
        lineA,
        matches(RegExp(r'^ssh-ed25519 [A-Za-z0-9+/=]+ shellherd$')),
      );
      expect(await keys.publicLine(b), endsWith(' phone'));
      expect(await keys.publicLine(b), isNot(startsWith(lineA.split(' ')[1])));
      expect((await keys.identities(a)).single.type, 'ssh-ed25519');
    });

    test('delete removes the key', () async {
      final keys = KeyStore(MemorySecretStore());
      final id = await keys.generate();
      await keys.delete(id);
      expect(await keys.ids(), isEmpty);
      await expectLater(keys.identities(id), throwsStateError);
    });

    group('the list of keys and passwords no host may use', () {
      late _FailingDeletes secrets;
      late JsonFile left;
      late KeyStore keys;
      setUp(() {
        secrets = _FailingDeletes();
        left = JsonFile(fileNamed('left-secrets.json'));
        keys = KeyStore(secrets, left: left);
      });

      Host keyHost(String keyId) =>
          Host(id: 'h-$keyId', label: 'l', address: 'a', user: 'u', keyId: keyId);
      Host passwordHost(String slot) => Host(
        id: 'p-$slot',
        label: 'l',
        address: 'a',
        user: 'u',
        auth: SshAuth.password,
        passwordId: slot,
      );

      /// What a start after a crash does: this process no longer runs then.
      Future<void> nextStart(List<Host> hosts) async =>
          KeyStore(secrets, left: left, running: (_) => false)
              .deleteLeft(await keys.leftNames(), hosts);

      test('a stored key or password stays on it until a host uses it; a '
          'crash before leaves it to the next start', () async {
        final kept = await keys.generate();
        final lost = await keys.generate();
        await keys.savePassword('s1', 'pw 1');
        await keys.savePassword('s2', 'pw 2');
        await keys.inUse(keyId: kept, passwordSlot: 's1');
        expect(
          (await keys.leftNames()).keys,
          unorderedEquals(['ssh-key.$lost', 'ssh-password.s2']),
        );
        expect((await keys.leftNames()).values, everyElement(pid));
        expect(
          fileNamed('left-secrets.json').readAsStringSync(),
          isNot(contains('pw')),
          reason: 'names only',
        );
        await nextStart([keyHost(kept), passwordHost('s1')]);
        expect(await keys.ids(), [kept]);
        expect(await keys.password('s1'), 'pw 1');
        expect(await keys.password('s2'), isNull);
        expect(await keys.leftNames(), isEmpty);
      });

      test('what a save is about to stop using goes at the next start, '
          'unless a saved host still uses it', () async {
        final old = await keys.generate();
        await keys.savePassword('s1', 'pw');
        await keys.inUse(keyId: old, passwordSlot: 's1');
        await keys.mayBeUnused(keyId: old, passwordSlot: 's1');
        expect(await keys.leftNames(), hasLength(2));
        // The save failed, or never ran: the host still uses both.
        await nextStart([keyHost(old), passwordHost('s1')]);
        expect(await keys.ids(), [old]);
        expect(await keys.leftNames(), isEmpty);
        // The save ran, and a crash came before the deletes.
        await keys.mayBeUnused(keyId: old, passwordSlot: 's1');
        await nextStart(const []);
        expect(secrets.values, isEmpty);
      });

      test('a delete takes the name off; a failed one leaves it on, and '
          'still throws', () async {
        final key = await keys.generate();
        await keys.savePassword('s1', 'pw');
        secrets.fail = true;
        await expectLater(keys.delete(key), throwsStateError);
        await expectLater(keys.deletePassword('s1'), throwsStateError);
        await nextStart(const []);
        expect(await keys.ids(), [key], reason: 'it still fails');
        expect(await keys.leftNames(), hasLength(2));
        secrets.fail = false;
        await nextStart(const []);
        expect(secrets.values, isEmpty);
        expect(await keys.leftNames(), isEmpty);
      });

      test('a key stored after the list was read is not touched', () async {
        final names = await keys.leftNames();
        final fresh = await keys.generate();
        await KeyStore(
          secrets,
          left: left,
          running: (_) => false,
        ).deleteLeft(names, const []);
        expect(await keys.ids(), [fresh]);
      });

      test('what a process that still runs put on it stays: another '
          'instance may be about to save a host with it', () async {
        final key = await keys.generate();
        await keys.deleteLeft(await keys.leftNames(), const []);
        expect(await keys.ids(), [key], reason: 'this process runs');
        await nextStart(const []);
        expect(await keys.ids(), isEmpty);
      });

      test('a used name that a save of this run put back on stays', () async {
        final key = await keys.generate();
        await keys.inUse(keyId: key);
        // An earlier run, gone now, was about to stop using it.
        await left.update((data) => data['names'] = {'ssh-key.$key': 1});
        final names = await keys.leftNames();
        // This run's save is about to stop using it too.
        await keys.mayBeUnused(keyId: key);
        await KeyStore(
          secrets,
          left: left,
          running: (_) => false,
        ).deleteLeft(names, [keyHost(key)]);
        expect(await keys.leftNames(), {'ssh-key.$key': pid});
      });

      test('a list that cannot be written stops what it would guard', () async {
        fileNamed('left-secrets.json').writeAsStringSync('{not json');
        await expectLater(keys.generate(), throwsFormatException);
        await expectLater(keys.savePassword('s1', 'pw'), throwsFormatException);
        await expectLater(keys.mayBeUnused(keyId: 'k'), throwsFormatException);
        expect(secrets.values, isEmpty);
      });

      test('with no list it only throws', () async {
        final bare = KeyStore(secrets);
        final key = await bare.generate();
        secrets.fail = true;
        await expectLater(bare.delete(key), throwsStateError);
        expect(await bare.leftNames(), isEmpty);
        expect(fileNamed('left-secrets.json').existsSync(), isFalse);
      });
    });

    test('text that is not a key is a KeyImportException', () async {
      final keys = KeyStore(MemorySecretStore());
      await expectLater(
        keys.importPem('not a key'),
        throwsA(
          isA<KeyImportException>().having(
            (e) => e.problem,
            'problem',
            KeyImportProblem.notAKey,
          ),
        ),
      );
      expect(await keys.ids(), isEmpty);
    });
  });

  group('KeyStore import of ssh-keygen keys', () {
    /// Makes a key with ssh-keygen in [format] (null: OpenSSH) and returns
    /// its private PEM text and the type and base64 of its public line.
    Future<(String, String)> keygen(
      String type, {
      String? format,
      String passphrase = '',
    }) async {
      final path = '${dir.path}/$type-${format ?? 'openssh'}';
      final r = await Process.run('ssh-keygen', [
        '-q',
        '-t',
        type,
        if (type == 'rsa') ...['-b', '2048'],
        if (format != null) ...['-m', format],
        '-N',
        passphrase,
        '-C',
        'imported',
        '-f',
        path,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final public = await File('$path.pub').readAsString();
      return (
        await File(path).readAsString(),
        public.split(' ').take(2).join(' '),
      );
    }

    Future<String> publicOf(KeyStore keys, String id) async =>
        (await keys.publicLine(id)).split(' ').take(2).join(' ');

    String kindOf(String type, String? format) =>
        '$type ${format ?? 'OpenSSH'}';

    for (final (type, format) in [
      ('ed25519', null),
      ('rsa', null),
      ('ecdsa', null),
      ('rsa', 'PEM'),
      ('ecdsa', 'PEM'),
    ]) {
      test('imports a ${kindOf(type, format)} key, also with a passphrase '
          'typed for none', () async {
        final (pem, public) = await keygen(type, format: format);
        final keys = KeyStore(MemorySecretStore());
        expect(await publicOf(keys, await keys.importPem(pem)), public);
        final typed = await keys.importPem(pem, passphrase: 'typed anyway');
        expect(await publicOf(keys, typed), public);
      });
    }

    for (final (type, format) in [
      ('ed25519', null),
      ('rsa', null),
      ('ecdsa', null),
      ('rsa', 'PEM'),
    ]) {
      test('imports a ${kindOf(type, format)} key with its passphrase, and '
          'blames a missing or wrong one', () async {
        final (pem, public) = await keygen(
          type,
          format: format,
          passphrase: 'pass phrase',
        );
        final keys = KeyStore(MemorySecretStore());
        for (final wrong in [null, 'wrong']) {
          await expectLater(
            keys.importPem(pem, passphrase: wrong),
            throwsA(
              isA<KeyImportException>().having(
                (e) => e.problem,
                'problem',
                KeyImportProblem.passphrase,
              ),
            ),
          );
        }
        final id = await keys.importPem(pem, passphrase: 'pass phrase');
        expect(await publicOf(keys, id), public);
      });
    }

    Matcher unsupported() => throwsA(
      isA<KeyImportException>().having(
        (e) => e.problem,
        'problem',
        KeyImportProblem.unsupported,
      ),
    );

    test(
      'an EC key in PEM with a passphrase is a kind it cannot read',
      () async {
        final (pem, _) = await keygen(
          'ecdsa',
          format: 'PEM',
          passphrase: 'pass phrase',
        );
        final keys = KeyStore(MemorySecretStore());
        await expectLater(
          keys.importPem(pem, passphrase: 'pass phrase'),
          unsupported(),
        );
        await expectLater(keys.importPem(pem), unsupported());
        expect(await keys.ids(), isEmpty);
      },
    );

    test('a PKCS#8 key is a kind it cannot read, with or without a '
        'passphrase', () async {
      final (plain, _) = await keygen('ecdsa', format: 'PKCS8');
      expect(plain, contains('BEGIN PRIVATE KEY'));
      final keys = KeyStore(MemorySecretStore());
      await expectLater(keys.importPem(plain), unsupported());
      await File('${dir.path}/ecdsa-PKCS8').delete();
      final (encrypted, _) = await keygen(
        'ecdsa',
        format: 'PKCS8',
        passphrase: 'pass phrase',
      );
      expect(encrypted, contains('BEGIN ENCRYPTED PRIVATE KEY'));
      await expectLater(
        keys.importPem(encrypted, passphrase: 'pass phrase'),
        unsupported(),
      );
      expect(await keys.ids(), isEmpty);
    });

    test(
      'ssh-keygen -p makes such a key one it reads, as the dialog says',
      () async {
        final (pem, public) = await keygen(
          'ecdsa',
          format: 'PEM',
          passphrase: 'pass phrase',
        );
        final keys = KeyStore(MemorySecretStore());
        await expectLater(
          keys.importPem(pem, passphrase: 'pass phrase'),
          unsupported(),
        );
        final path = '${dir.path}/ecdsa-PEM';
        final r = await Process.run('ssh-keygen', [
          '-q',
          '-p',
          '-P',
          'pass phrase',
          '-N',
          'pass phrase',
          '-f',
          path,
        ]);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        final converted = await File(path).readAsString();
        expect(converted, contains('BEGIN OPENSSH PRIVATE KEY'));
        final id = await keys.importPem(converted, passphrase: 'pass phrase');
        expect(await publicOf(keys, id), public);
      },
    );
  });
}

/// A [MemorySecretStore] whose deletes fail while [fail] is set.
class _FailingDeletes extends MemorySecretStore {
  var fail = false;

  @override
  Future<void> delete(String key) async {
    if (fail) throw StateError('delete failed');
    await super.delete(key);
  }
}
