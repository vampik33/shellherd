import 'dart:convert';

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
/// only: one stored but whose host is not saved yet, one a save is about
/// to stop using, one whose delete failed. A crash or a keystore error
/// then leaves nothing behind for good: [deleteLeft], at the next start,
/// deletes those no saved host uses.
class KeyStore {
  KeyStore(this._secrets, {this._left});
  final SecretStore _secrets;

  /// The list, `left-secrets.json`; null keeps none.
  final JsonFile? _left;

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

  /// Deletes [name] and takes it off the list; a failed delete puts it on
  /// the list and still throws.
  Future<void> _delete(String name) async {
    try {
      await _secrets.delete(name);
    } catch (_) {
      await _track([name]);
      rethrow;
    }
    await _untrack([name]);
  }

  Future<void> _track(List<String> names) => _changeList(
    names,
    (data) => data['names'] = {..._listed(data), ...names}.toList(),
  );

  Future<void> _untrack(List<String> names) => _changeList(
    names,
    (data) => data['names'] = [
      for (final n in _listed(data))
        if (!names.contains(n)) n,
    ],
  );

  /// The list is best effort: a failure to change it is only logged.
  Future<void> _changeList(
    List<String> names,
    void Function(Map<String, Object?> data) change,
  ) async {
    final left = _left;
    if (left == null || names.isEmpty) return;
    try {
      await left.update(change);
    } catch (e) {
      debugPrint('shellherd: cannot update the list of keys to delete: $e');
    }
  }

  static List<String> _listed(Map<String, Object?> data) =>
      (data['names'] as List<Object?>? ?? const []).cast<String>();

  /// The names on the list now, for [deleteLeft].
  Future<List<String>> leftNames() async {
    final left = _left;
    return left == null ? const [] : _listed(await left.read());
  }

  /// Deletes those of [names], read with [leftNames], that none of [hosts],
  /// the saved hosts, uses; a used one only leaves the list. One whose
  /// delete fails again stays on it. [names] must be read before this run
  /// stores anything: a key or password stored since is on the list until
  /// its host is saved.
  Future<void> deleteLeft(List<String> names, List<Host> hosts) async {
    final used = {
      for (final host in hosts) ..._namesOf(host.keyId, host.passwordSlot),
    };
    for (final name in names) {
      if (used.contains(name)) {
        await _untrack([name]);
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
