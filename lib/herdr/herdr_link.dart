import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_exec.dart';
import '../timing.dart';
import 'api/herdr_client.dart';
import 'pane_stream.dart';

/// A [HerdrDialer] that reaches the herdr socket at [socketPath] on the
/// remote host through [ssh].
///
/// [HerdrClient] calls it once for each request and once for each
/// subscription. Every call opens a new `direct-streamlocal@openssh.com`
/// channel on the same SSH connection. A stalled connection never answers
/// the open (dartssh2 has no deadline for it), so [HerdrClient] bounds each
/// dial with its timeout.
HerdrDialer sshDialer(SSHClient ssh, String socketPath) =>
    () async => _SshHerdrChannel(await ssh.forwardLocalUnix(socketPath));

class _SshHerdrChannel implements HerdrChannel {
  _SshHerdrChannel(this._channel);
  final SSHForwardChannel _channel;

  @override
  Stream<List<int>> get input => _channel.stream;

  @override
  void write(List<int> bytes) => _channel.sink.add(bytes);

  /// Closes both directions at once, like the local socket's `destroy`.
  /// [HerdrClient] calls this only when it needs no more data, so there is
  /// no reason to wait for herdr to close its side.
  @override
  Future<void> close() async => _channel.destroy();
}

/// The herdr server on a remote host, reached over one SSH connection.
///
/// The link does not own the SSH connection: the terminal can share it, and
/// the caller closes it. [HerdrLink] only finds the socket and checks that
/// herdr answers.
class HerdrLink {
  HerdrLink._(this.socketPath, this.client, this.server);

  /// Absolute path of the herdr API socket on the remote host.
  final String socketPath;

  final HerdrClient client;

  /// The `ping` reply from [connect]: herdr version, protocol, capabilities.
  final HerdrPing server;

  /// Finds the socket of herdr [session] (the default session if null) on
  /// the remote host and pings it. [socketPath] skips the lookup.
  ///
  /// Throws [HerdrConnectException] when the remote shell does not answer
  /// the config directory lookup or no herdr socket answers, and
  /// [HerdrProtocolException] when the shell gives no config directory. For a missing
  /// socket it is a [HerdrNoSocketException], whose cause is an
  /// [SSHChannelOpenError]. Throws
  /// [HerdrTimeoutException] when the remote shell or herdr does not answer
  /// within [timeout].
  static Future<HerdrLink> connect(
    SSHClient ssh, {
    String? session,
    String? socketPath,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final path =
        socketPath ??
        await herdrSocketLookup(ssh, session: session, timeout: timeout);
    final client = HerdrClient(sshDialer(ssh, path), timeout: timeout);
    final server = await withSocketPath(path, client.ping);
    return HerdrLink._(path, client, server);
  }
}

/// Finds the socket of herdr [session] (the default session if null) on
/// the remote host, as [HerdrLink.connect] does without a path. Throws as
/// [remoteDir] does, and [ArgumentError], before the lookup, for a session
/// name herdr refuses.
Future<String> herdrSocketLookup(
  SSHClient ssh, {
  String? session,
  required Duration timeout,
}) async {
  _checkHerdrSession(session);
  return herdrSocketPath(
    await remoteDir(
      ssh,
      r'${XDG_CONFIG_HOME:-$HOME/.config}',
      what: 'config dir lookup',
      timeout: timeout,
    ),
    session: session,
  );
}

/// Runs [connect], and names [socketPath] when no server listens there:
/// the channel to it did not open, which is a [HerdrNoSocketException].
Future<T> withSocketPath<T>(
  String socketPath,
  Future<T> Function() connect,
) async {
  try {
    return await connect();
  } on HerdrConnectException catch (e) {
    if (e.cause is! SSHChannelOpenError) rethrow;
    throw HerdrNoSocketException(socketPath, e.method, e.cause);
  }
}

const _marker = 'SHELLHERD_DIR=';

/// The absolute directory that the shell [expression] gives on the remote
/// host, for example `${XDG_CONFIG_HOME:-$HOME/.config}`. [what] names the
/// lookup in errors. Throws as [remoteValue] does.
Future<String> remoteDir(
  SSHClient ssh,
  String expression, {
  required String what,
  required Duration timeout,
}) => remoteValue(
  ssh,
  expression,
  (v) => v.startsWith('/') ? v : null,
  what: what,
  timeout: timeout,
);

/// What [parse] makes of the text that the shell [expression] gives on the
/// remote host. [what] names the lookup in errors.
///
/// The command runs through `sh -c`, because the login shell of the user
/// can be fish. The marker skips any text that shell startup files print,
/// up to [remoteValueMaxBytes] of output in all. Throws
/// [HerdrProtocolException] when there is more, or when [parse] returns
/// null for what a shell that ended gave, [HerdrConnectException] when the exec fails or
/// ends without an exit code, and [HerdrTimeoutException] when the shell
/// does not answer within [timeout].
Future<T> remoteValue<T extends Object>(
  SSHClient ssh,
  String expression,
  T? Function(String value) parse, {
  required String what,
  required Duration timeout,
}) async {
  if (expression.contains("'")) {
    throw ArgumentError.value(expression, 'expression', 'holds a quote');
  }
  final cmd = 'sh -c \'printf "\\n%s%s\\n" $_marker "$expression"\'';
  final Uint8List bytes;
  final int? code;
  try {
    (bytes, code) = await timed(
      what,
      () => sshExecBytes(ssh, cmd, timeout, maxBytes: remoteValueMaxBytes),
    );
  } on TimeoutException {
    throw HerdrTimeoutException(what, timeout);
  } catch (e) {
    // A refused exec says nothing of the server: as the cause, a channel
    // open error would read as a socket no server listens on, which the
    // link does not retry.
    throw HerdrConnectException(what, e is SSHChannelOpenError ? '$e' : e);
  }
  if (bytes.length >= remoteValueMaxBytes) {
    // The marker comes last: startup files that print this much print it
    // again on another try.
    throw HerdrProtocolException(
      '$what: more than $remoteValueMaxBytes bytes of output',
    );
  }
  // Startup files may print anything: their text is skipped, not decoded.
  final out = utf8.decode(bytes, allowMalformed: true);
  final value = LineSplitter.split(out)
      .where((l) => l.startsWith(_marker))
      .map((l) => l.substring(_marker.length))
      .lastOrNull;
  final parsed = value == null ? null : parse(value);
  if (parsed == null) {
    // Its end: the value comes last, after what startup files print.
    final shown = out.trim().runes;
    final message =
        'unexpected output: '
        '${shown.length > _shownOutput ? '…' : ''}'
        '${String.fromCharCodes(shown.skip(max(0, shown.length - _shownOutput)))}';
    // Without an exit code the link may have dropped before the value
    // came: another try can get it. A shell that ended gives the same
    // value again.
    if (code == null) throw HerdrConnectException(what, message);
    throw HerdrProtocolException('$what: $message');
  }
  return parsed;
}

/// The most output [remoteValue] reads: its value is one path, and shell
/// startup files print a few lines at most.
const remoteValueMaxBytes = 64 * 1024;

/// How much of the output an error about it quotes, in characters.
const _shownOutput = 300;

/// herdr's validate_name: ASCII letters, digits, . _ -, up to 64 bytes.
final _herdrSession = RegExp(r'^[A-Za-z0-9._-]{1,64}$');

/// Throws [ArgumentError] for a [session] name herdr refuses; null and
/// `default` are the default session.
void _checkHerdrSession(String? session) {
  if (session == null || session == 'default') return;
  if (session == '.' || session == '..' || !_herdrSession.hasMatch(session)) {
    throw ArgumentError.value(session, 'session', 'not a herdr session name');
  }
}

/// Path of the herdr API socket under the remote [configDir]:
/// `herdr/herdr.sock` for the default session (null or `default`, as herdr
/// names it), else `herdr/sessions/<session>/herdr.sock`. Throws
/// [ArgumentError] for a name herdr refuses.
String herdrSocketPath(String configDir, {String? session}) {
  _checkHerdrSession(session);
  if (session == null || session == 'default') {
    return '$configDir/herdr/herdr.sock';
  }
  return '$configDir/herdr/sessions/$session/herdr.sock';
}

/// A [ScreenOpener] that runs [observeCommand] on the remote host for the
/// herdr server at [socketPath], each observer on its own exec channel.
ScreenOpener sshScreenOpener(
  SSHClient ssh,
  String socketPath, {
  Duration timeout = const Duration(seconds: 15),
}) =>
    (paneId, size) async => ObserveChannel(
      SshExecChannel(
        await openExec(ssh, observeCommand(socketPath, paneId, size), timeout),
        'terminal session observe',
      ),
    );

/// Characters herdr uses in pane ids. Only these reach the command: a
/// quote or a backslash would also break the quoting for fish, which reads
/// both inside single quotes.
final _paneTarget = RegExp(r'^[A-Za-z0-9:_.-]{1,128}$');

/// Runs `herdr terminal session observe` for [paneId] at [size] on the
/// remote host, through `sh` because the login shell can be fish. It finds
/// herdr on the PATH, else in `~/.local/bin`, where its installer puts it.
///
/// HERDR_SOCKET_PATH points herdr at the API socket the link uses: herdr
/// derives the socket of its screen stream from it, so a named session or
/// a socket set by hand needs no flag.
///
/// An observer that loses its reader keeps running until the pane prints
/// again, maybe never. So the command watches its stdin, which ends when
/// the app closes the channel or the SSH connection goes, and stops herdr
/// then.
String observeCommand(String socketPath, String paneId, PaneSize size) {
  if (!_paneTarget.hasMatch(paneId)) {
    throw ArgumentError.value(paneId, 'paneId', 'not a herdr pane id');
  }
  final inner = [
    'HERDR_SOCKET_PATH=${shQuote(socketPath)}',
    'export HERDR_SOCKET_PATH',
    'for h in herdr "\$HOME/.local/bin/herdr"; do',
    '  command -v "\$h" >/dev/null 2>&1 || continue',
    for (final line in untilStdinEnds(
      '"\$h" terminal session observe $paneId'
      ' --cols ${size.cols} --rows ${size.rows}',
    ))
      '  $line',
    'done',
    'echo "herdr is not on the PATH or in ~/.local/bin" >&2',
    'exit 127',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}
