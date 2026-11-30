import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:pinenacl/ed25519.dart' as ed25519;

import 'host.dart';
import 'ids.dart';
import 'json_file.dart';
import 'secret_store.dart';

/// The user's SSH private keys, kept in a [SecretStore] as unencrypted
/// OpenSSH PEM text under `ssh-key.<id>`. The keystore of the platform does
/// the encryption, so an imported key loses its passphrase once, here.
///
/// Also the login passwords of password hosts, under
/// `ssh-password.<slot>` ([Host.passwordSlot]).
///
/// Keys and passwords that no saved host may use are on a list, names
/// only, each with the pid of the process that put it there: one stored
/// but whose host is not saved yet, one a save or remove is about to stop
/// using, one whose delete failed. A crash or a keystore error then leaves
/// nothing behind for good: [deleteLeft], at the next start, deletes those
/// no saved host uses, of processes that no longer run.
class KeyStore {
  /// [running] tells whether a process runs, for [deleteLeft].
  KeyStore(this._secrets, {this._left, bool Function(int pid)? running})
    : _running = running ?? _processRunning;
  final SecretStore _secrets;

  /// The list, `left-secrets.json`; null keeps none.
  final JsonFile? _left;
  final bool Function(int pid) _running;

  static bool _processRunning(int pid) => Directory('/proc/$pid').existsSync();

  static const _prefix = 'ssh-key.';
  static const _passwordPrefix = 'ssh-password.';

  /// Makes a new ed25519 key and returns its id.
  Future<String> generate({String comment = 'shellherd'}) async {
    final signing = ed25519.SigningKey.generate();
    final pair = OpenSSHEd25519KeyPair(
      signing.verifyKey.asTypedList,
      signing.asTypedList, // seed + public key, as OpenSSH stores it
      comment,
    );
    return _store(pair);
  }

  /// Imports a private key in PEM text (OpenSSH, PKCS#1 RSA or SEC1 EC) and
  /// returns its id. A [passphrase] for a key that has none is ignored.
  /// Throws [KeyImportException] when the text is not a key, [passphrase]
  /// is missing or wrong, or dartssh2 cannot read this kind of key.
  Future<String> importPem(String pem, {String? passphrase}) async {
    final List<SSHKeyPair> pairs;
    var encrypted = false;
    try {
      encrypted = SSHKeyPair.isEncryptedPem(pem);
      // dartssh2 rejects a passphrase for a key that has none.
      pairs = SSHKeyPair.fromPem(pem, encrypted ? passphrase : null);
    } on UnsupportedError catch (e) {
      // PKCS#8, an SEC1 EC key with a passphrase, or another cipher or key
      // type.
      throw KeyImportException(KeyImportProblem.unsupported, '$e');
    } catch (e) {
      throw KeyImportException(
        encrypted ? KeyImportProblem.passphrase : KeyImportProblem.notAKey,
        '$e',
      );
    }
    if (pairs.isEmpty) {
      throw const KeyImportException(
        KeyImportProblem.notAKey,
        'no key in the text',
      );
    }
    return _store(pairs.first);
  }

  Future<String> _store(SSHKeyPair pair) async {
    final id = randomId();
    // On the list first: a crash before a host owns it leaves none behind.
    await _track(['$_prefix$id']);
    await _secrets.write('$_prefix$id', pair.toPem());
    return id;
  }

  /// The ids of all stored keys.
  Future<List<String>> ids() async => [
    for (final k in (await _secrets.readAll()).keys)
      if (k.startsWith(_prefix)) k.substring(_prefix.length),
  ];

  /// The key pair for SSHClient(identities: ...).
  Future<List<SSHKeyPair>> identities(String id) async =>
      SSHKeyPair.fromPem(await _pem(id));

  /// The line for `~/.ssh/authorized_keys`: "ssh-ed25519 AAAA... comment".
  Future<String> publicLine(String id) async {
    final pair = (await identities(id)).first;
    final blob = base64Encode(pair.toPublicKey().encode());
    final comment = pair is OpenSSHKeyPair ? pair.comment : null;
    return [pair.name, blob, ?comment].join(' ').trim();
  }

  Future<void> delete(String id) => _delete('$_prefix$id');

  /// The password saved in [slot], or null.
  Future<String?> password(String slot) =>
      _secrets.read('$_passwordPrefix$slot');

  /// Saves [password] in [slot], which goes on the list first.
  Future<void> savePassword(String slot, String password) async {
    await _track(['$_passwordPrefix$slot']);
    await _secrets.write('$_passwordPrefix$slot', password);
  }

  Future<void> deletePassword(String slot) => _delete('$_passwordPrefix$slot');

  /// Puts the key [keyId] and the password [passwordSlot] on the list: a
  /// later start deletes them unless a saved host uses them then. For
  /// what a save is about to stop using, before it saves the host.
  Future<void> mayBeUnused({String? keyId, String? passwordSlot}) =>
      _track(_namesOf(keyId, passwordSlot));

  /// Takes the key [keyId] and the password [passwordSlot] off the list: a
  /// saved host uses them now.
  Future<void> inUse({String? keyId, String? passwordSlot}) =>
      _untrack(_namesOf(keyId, passwordSlot));

  static List<String> _namesOf(String? keyId, String? passwordSlot) => [
    if (keyId != null) '$_prefix$keyId',
    if (passwordSlot != null) '$_passwordPrefix$passwordSlot',
  ];

  /// Deletes [name] and takes it off the list. A failed delete puts it on
  /// the list if it can, and throws its own error.
  Future<void> _delete(String name) async {
    try {
      await _secrets.delete(name);
    } catch (_) {
      try {
        await _track([name]);
      } catch (e) {
        debugPrint('shellherd: cannot keep $name to delete later: $e');
      }
      rethrow;
    }
    await _untrack([name]);
  }

  /// Puts [names] on the list as this process's. It throws when the list
  /// cannot be written: what it guards must not happen then.
  Future<void> _track(List<String> names) async {
    final left = _left;
    if (left == null || names.isEmpty) return;
    await left.update(
      (data) =>
          data['names'] = {..._listed(data), for (final n in names) n: pid},
    );
  }

  /// Takes [names] off the list; with [owners], each only while it still
  /// has the owner it had there. A failure is only logged: the next start
  /// sorts out a name left on it.
  Future<void> _untrack(List<String> names, {Map<String, int>? owners}) async {
    final left = _left;
    if (left == null || names.isEmpty) return;
    try {
      await left.update((data) {
        final listed = _listed(data);
        for (final name in names) {
          if (owners == null || listed[name] == owners[name]) {
            listed.remove(name);
          }
        }
        data['names'] = listed;
      });
    } catch (e) {
      debugPrint('shellherd: cannot update the list of keys to delete: $e');
    }
  }

  static Map<String, int> _listed(Map<String, Object?> data) => {
    ...?(data['names'] as Map<String, Object?>?)?.cast<String, int>(),
  };

  /// The list now, each name with the pid that put it there, for
  /// [deleteLeft].
  Future<Map<String, int>> leftNames() async {
    final left = _left;
    return left == null ? const {} : _listed(await left.read());
  }

  /// Deletes those of [names], read with [leftNames], that none of [hosts],
  /// the saved hosts, uses; a used one only leaves the list. One whose
  /// process still runs stays: another instance of the desktop app may be
  /// about to save a host with it. One whose delete fails again stays too.
  /// [names] must be read before this run stores anything.
  Future<void> deleteLeft(Map<String, int> names, List<Host> hosts) async {
    final used = {
      for (final host in hosts) ..._namesOf(host.keyId, host.passwordSlot),
    };
    for (final MapEntry(key: name, value: owner) in names.entries) {
      if (_running(owner)) continue;
      if (used.contains(name)) {
        // Only as read: a save of this run may have put it back on since.
        await _untrack([name], owners: {name: owner});
        continue;
      }
      try {
        await _delete(name);
      } catch (e) {
        debugPrint('shellherd: still cannot delete $name: $e');
      }
    }
  }

  Future<String> _pem(String id) async =>
      await _secrets.read('$_prefix$id') ??
      (throw StateError('no SSH key with id $id'));
}

/// Why [KeyStore.importPem] did not import a key.
enum KeyImportProblem {
  /// The text is not a private key, or the key is damaged.
  notAKey,

  /// The key has a passphrase, and none or another one was given.
  passphrase,

  /// A kind of key that dartssh2 cannot read.
  unsupported,
}

class KeyImportException implements Exception {
  const KeyImportException(this.problem, this.message);
  final KeyImportProblem problem;

  /// The parser's message. It can quote the key: never show it.
  final String message;

  @override
  String toString() => 'KeyImportException: $message';
}
