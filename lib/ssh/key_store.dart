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
/// A delete that fails puts the name on the list in [left], for
/// [deleteLeft] to try again.
class KeyStore {
  KeyStore(this._secrets, {this._left});
  final SecretStore _secrets;

  /// The names of the keys and passwords whose delete failed (names only,
  /// no secret); null keeps no list.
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

  Future<void> savePassword(String slot, String password) =>
      _secrets.write('$_passwordPrefix$slot', password);

  Future<void> deletePassword(String slot) => _delete('$_passwordPrefix$slot');

  /// Deletes [name]; a failure still throws, once [name] is on the list.
  Future<void> _delete(String name) async {
    try {
      await _secrets.delete(name);
    } catch (_) {
      try {
        await _left?.update((data) {
          data['names'] = {..._names(data), name}.toList();
        });
      } catch (e) {
        debugPrint('shellherd: cannot keep $name to delete later: $e');
      }
      rethrow;
    }
  }

  static List<String> _names(Map<String, Object?> data) =>
      (data['names'] as List<Object?>? ?? const []).cast<String>();

  /// Deletes again the keys and passwords whose delete failed, but those
  /// that one of [hosts], the saved hosts, uses by then. A name leaves the
  /// list once it is deleted or used; one whose delete fails again stays.
  Future<void> deleteLeft(List<Host> hosts) async {
    final left = _left;
    if (left == null) return;
    final used = {
      for (final host in hosts) ...[
        if (host.keyId case final id?) '$_prefix$id',
        if (host.passwordSlot case final slot?) '$_passwordPrefix$slot',
      ],
    };
    for (final name in _names(await left.read())) {
      if (!used.contains(name)) {
        try {
          await _secrets.delete(name);
        } catch (e) {
          debugPrint('shellherd: still cannot delete $name: $e');
          continue;
        }
      }
      await left.update((data) {
        data['names'] = [..._names(data)]..remove(name);
      });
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
