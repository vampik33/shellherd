import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:shellherd/ssh/known_hosts.dart';

/// A throwaway OpenSSH server for the current user on 127.0.0.1.
///
/// It runs without root: its own host key, its own authorized key, no PAM.
/// It logs in as the current user with the login shell of that user, so
/// remote commands meet the same shell as a real `ssh localhost`.
class TestSshd {
  TestSshd._(
    this.port,
    this._dir,
    this._process,
    this._log,
    this._hostFp,
    this._rsaFp,
  );

  final int port;
  final Directory _dir;
  final Process _process;
  final StringBuffer _log;

  /// SHA256 fingerprint of the host key, as `ssh-keygen -l` prints it.
  final String _hostFp;

  /// The host key as the app stores it: type and fingerprint text.
  HostKey get hostKey => HostKey('ssh-ed25519', _hostFp);

  /// The second host key of a server started with `rsa: true`.
  HostKey get rsaHostKey => HostKey('ssh-rsa', _rsaFp!);
  final String? _rsaFp;

  static const _candidates = ['/usr/bin/sshd', '/usr/sbin/sshd'];

  /// The sshd binary, or null. sshd must be started with an absolute path.
  static String? get binary =>
      _candidates.where((p) => File(p).existsSync()).firstOrNull;

  /// Starts on [port], or on a free port. A restart on the same port with
  /// a new host key looks to a client like a changed server key. With
  /// [rsa] the server also has an RSA host key, after the ed25519 one.
  /// [env] is set for every session (sshd's SetEnv, on one line: sshd
  /// keeps only the first; no spaces in values).
  static Future<TestSshd> start({
    int? port,
    bool rsa = false,
    Map<String, String> env = const {},
  }) async {
    final sshd = binary ?? (throw StateError('no sshd binary'));
    final dir = await Directory.systemTemp.createTemp('shellherd-sshd-');
    TestSshd? server;
    try {
      await Future.wait([
        _keygen('${dir.path}/host_key'),
        _keygen('${dir.path}/client_key'),
        if (rsa) _keygen('${dir.path}/rsa_host_key', type: 'rsa'),
      ]);
      await File('${dir.path}/client_key.pub')
          .copy('${dir.path}/authorized_keys');
      final hostFp = await _fingerprint('${dir.path}/host_key.pub');
      final rsaFp = rsa
          ? await _fingerprint('${dir.path}/rsa_host_key.pub')
          : null;

      port ??= await _freePort();
      await File('${dir.path}/sshd_config').writeAsString('''
Port $port
ListenAddress 127.0.0.1
HostKey ${dir.path}/host_key
${rsa ? 'HostKey ${dir.path}/rsa_host_key' : ''}
AuthorizedKeysFile ${dir.path}/authorized_keys
PidFile ${dir.path}/sshd.pid
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowStreamLocalForwarding yes
${env.isEmpty ? '' : 'SetEnv ${[for (final MapEntry(:key, :value) in env.entries) '$key=$value'].join(' ')}'}
''');

      final log = StringBuffer();
      final process = await Process.start(sshd, [
        '-D',
        '-e',
        '-f',
        '${dir.path}/sshd_config',
      ]);
      final listening = Completer<void>();
      process.stdout.transform(utf8.decoder).listen(log.write);
      process.stderr.transform(utf8.decoder).listen((s) {
        log.write(s);
        if (s.contains('Server listening') && !listening.isCompleted) {
          listening.complete();
        }
      });
      server = TestSshd._(port, dir, process, log, hostFp, rsaFp);
      await Future.any([
        listening.future,
        process.exitCode.then(
          (code) => throw StateError('sshd exited with $code:\n$log'),
        ),
      ]).timeout(const Duration(seconds: 10));
      await server._refuseHcSocket(env['HC_SOCKET'] ?? '');
      return server;
    } catch (_) {
      // stop() also deletes the directory.
      await (server?.stop() ?? dir.delete(recursive: true));
      rethrow;
    }
  }

  /// Opens an authenticated SSH connection, to this server's port or the
  /// port [via], such as a NetProxy's. It accepts only the host key of
  /// this server.
  Future<SSHClient> connect({int? via}) async {
    final pem = await File('${_dir.path}/client_key').readAsString();
    final client = SSHClient(
      _QuietClose(await SSHSocket.connect('127.0.0.1', via ?? port)),
      username: Platform.environment['USER']!,
      identities: SSHKeyPair.fromPem(pem),
      // dartssh2 passes the fingerprint as the UTF-8 text "SHA256:<base64>".
      onVerifyHostKey: (type, fp) => utf8.decode(fp) == _hostFp,
    );
    try {
      await client.authenticated;
    } catch (e) {
      client.close();
      throw StateError('ssh login failed: $e\nsshd log:\n$log');
    }
    return client;
  }

  String get log => _log.toString();

  /// Throws unless the account's shell over SSH has [expected] as
  /// `HC_SOCKET`. Its startup files can export one, which would lead every
  /// hc lookup of the tests to that core, maybe the user's own; checked
  /// before any test dials.
  Future<void> _refuseHcSocket(String expected) async {
    final client = await connect();
    try {
      final seen = utf8.decode(await client.run('printf %s "\$HC_SOCKET"'));
      if (seen != expected) {
        throw StateError(
          'the shell over SSH sets HC_SOCKET to "$seen": unset it there '
          'for the tests, or they would use that core',
        );
      }
    } finally {
      client.close();
      await client.done.catchError((Object _) {});
    }
  }

  /// Lets [publicLine] (an `authorized_keys` line) log in.
  Future<void> authorize(String publicLine) =>
      File('${_dir.path}/authorized_keys')
          .writeAsString('$publicLine\n', mode: FileMode.append);

  /// Sends [signal] to the per-connection sshd processes (all processes
  /// under the listener). SIGSTOP stalls every open connection without
  /// closing it, the way a dead mobile network does; SIGCONT resumes them.
  Future<void> signalConnections(ProcessSignal signal) async {
    final pids = <int>[];
    var parents = [_process.pid];
    while (parents.isNotEmpty) {
      final children = <int>[];
      for (final parent in parents) {
        final r = await Process.run('pgrep', ['-P', '$parent']);
        children.addAll(LineSplitter.split(r.stdout as String).map(int.parse));
      }
      pids.addAll(children);
      parents = children;
    }
    if (pids.isEmpty) throw StateError('sshd has no open connections');
    for (final p in pids) {
      Process.killPid(p, signal);
    }
  }

  Future<void> stop() async {
    _process.kill();
    try {
      await _process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
      await _process.exitCode;
    }
    if (_dir.existsSync()) await _dir.delete(recursive: true);
  }

  static Future<void> _keygen(String path, {String type = 'ed25519'}) async {
    final r = await Process.run('ssh-keygen', [
      '-q',
      '-t',
      type,
      if (type == 'rsa') ...['-b', '2048'], // quicker; only a throwaway
      '-N',
      '',
      '-C',
      'shellherd-test',
      '-f',
      path,
    ]);
    if (r.exitCode != 0) throw StateError('ssh-keygen failed: ${r.stderr}');
  }

  static Future<String> _fingerprint(String pubPath) async {
    final r = await Process.run('ssh-keygen', [
      '-l',
      '-E',
      'sha256',
      '-f',
      pubPath,
    ]);
    if (r.exitCode != 0) throw StateError('ssh-keygen -l failed: ${r.stderr}');
    return (r.stdout as String).split(' ')[1];
  }

  /// A port that was free a moment ago. sshd fails clearly if it is taken.
  static Future<int> _freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return port;
  }
}

/// [socket] with a [close] that never fails: a failed write fails [done] as
/// well, which dartssh2 handles. dartssh2 closes on the server's EOF without
/// waiting, so the same error from [close] would go unhandled.
class _QuietClose implements SSHSocket {
  _QuietClose(this._socket);

  final SSHSocket _socket;

  @override
  Stream<Uint8List> get stream => _socket.stream;

  @override
  StreamSink<List<int>> get sink => _socket.sink;

  @override
  Future<void> get done => _socket.done;

  @override
  Future<void> close() => _socket.close().then((_) {}, onError: (Object _) {});

  @override
  void destroy() => _socket.destroy();

  @override
  Future<void> flush() => _socket.flush();
}
