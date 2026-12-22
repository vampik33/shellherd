import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../bounded_open.dart';

/// Runs [cmd] and returns its stdout and exit code. Not [SSHClient.run]:
/// that has no deadline and leaves stdin open. Here stdin gets EOF at once,
/// so a startup file that reads it cannot block.
///
/// The open throws [TimeoutException] after [timeout], and the read when
/// no output comes for [timeout]: a slow link that still delivers can take
/// longer, up to [sshExecBytes]'s cap. A channel that opens late is
/// destroyed. The exit code is null when it does not come within [timeout]
/// after the output ends.
///
/// With [maxBytes], the read stops there, and the exit code is null. With
/// [allowMalformed], bad UTF-8, such as a character cut by `head -c`,
/// becomes U+FFFD instead of a [FormatException].
Future<(String, int?)> sshExec(
  SSHClient ssh,
  String cmd,
  Duration timeout, {
  int? maxBytes,
  bool allowMalformed = false,
}) async {
  final (bytes, code) = await sshExecBytes(
    ssh,
    cmd,
    timeout,
    maxBytes: maxBytes,
  );
  return (utf8.decode(bytes, allowMalformed: allowMalformed), code);
}

/// [sshExec] without decoding: stdout as bytes. The whole read may take
/// [readTimeout], by default four times [timeout], so that output that
/// keeps trickling still ends.
///
/// Stderr is read and dropped from the start: dartssh2 (4.4.1 checked)
/// keeps what nobody reads in memory until the channel ends, and the login
/// shell's startup files can print any amount there, before a command can
/// cap it on the PC.
Future<(Uint8List, int?)> sshExecBytes(
  SSHClient ssh,
  String cmd,
  Duration timeout, {
  Duration? readTimeout,
  int? maxBytes,
}) async {
  final session = await openExec(ssh, cmd, timeout);
  final stderr = session.stderr.listen(null, onError: (Object _) {});
  try {
    await session.stdin.close();
    final bytes = BytesBuilder(copy: false);
    var cut = false;
    // A deadline on the silence between chunks, and a cap on the whole.
    await () async {
      await for (final chunk in session.stdout.timeout(timeout)) {
        bytes.add(chunk);
        if (maxBytes != null && bytes.length >= maxBytes) {
          cut = true;
          break;
        }
      }
    }().timeout(readTimeout ?? timeout * 4);
    final out = bytes.takeBytes();
    if (cut) return (out, null);
    await session.done.timeout(timeout, onTimeout: () {});
    return (out, session.exitCode);
  } finally {
    session.channel.destroy();
    unawaited(stderr.cancel());
  }
}

/// Starts [cmd] and returns its session. Throws [TimeoutException] when the
/// channel does not open within [timeout]; one that opens late is
/// destroyed.
Future<SSHSession> openExec(SSHClient ssh, String cmd, Duration timeout) =>
    boundedOpen(ssh.execute(cmd), timeout, (s) => s.channel.destroy());

/// Quotes [s] for `sh`.
String shQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";

/// A command on its own exec channel, whose output a reader takes.
abstract interface class ExecChannel {
  /// What the command prints. Ends when it exits; with an error when it
  /// failed.
  Stream<List<int>> get output;

  /// Ends the command.
  void close();
}

/// A command exited with [code] and wrote [stderr].
class ExecFailed implements Exception {
  const ExecFailed(this.what, this.code, this.stderr);

  /// The command, in the message.
  final String what;
  final int code;
  final String stderr;

  @override
  String toString() => '$what: exit $code: $stderr';
}

/// An [ExecChannel] on [session], an exec of the command [what] names.
class SshExecChannel implements ExecChannel {
  SshExecChannel(this._session, this._what) {
    _stderr = stderrExcerpt(_session.stderr);
  }

  final SSHSession _session;

  /// The command, in errors.
  final String _what;
  late final Future<String> _stderr;

  /// stdout, then an [ExecFailed] when the command failed.
  @override
  Stream<List<int>> get output async* {
    yield* _session.stdout;
    await _session.done.timeout(const Duration(seconds: 5), onTimeout: () {});
    final code = _session.exitCode;
    if (code != null && code != 0) {
      throw ExecFailed(_what, code, (await _stderr).trim());
    }
  }

  /// Ends stdin first: a command built with [untilStdinEnds] stops its
  /// program when stdin ends, which it also does when the SSH connection
  /// goes.
  @override
  void close() {
    unawaited(_session.stdin.close().catchError((Object _) {}));
    _session.channel.destroy();
  }
}

/// The most of a command's stderr that [SshExecChannel] keeps for its
/// [ExecFailed]: an observer can run for hours, and what it writes to
/// stderr past this is read and dropped.
const execStderrMax = 4 * 1024;

/// The first [maxBytes] of [stderr], which it reads to the end; "…" marks
/// a cut, and a character cut there, or bad UTF-8, is U+FFFD. A read that
/// fails keeps what came before.
Future<String> stderrExcerpt(
  Stream<List<int>> stderr, {
  int maxBytes = execStderrMax,
}) async {
  final kept = BytesBuilder();
  var total = 0;
  try {
    await for (final chunk in stderr) {
      final room = maxBytes - kept.length;
      total += chunk.length;
      if (room > 0) kept.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
    }
  } on Object {
    // The channel failed: what came is the excerpt.
  }
  final text = utf8.decode(kept.takeBytes(), allowMalformed: true);
  return total > maxBytes ? '$text…' : text;
}

/// Lines of `sh` that run [lines] in a subshell, then exit with its status.
///
/// Its stderr is capped on the PC, at one byte more than [execStderrMax]
/// so that [stderrExcerpt] still marks the cut, by `dd`: `head -c` is not
/// POSIX, and BusyBox can be built without it. The rest is read and
/// dropped, so a program that goes on writing to stderr does not die of
/// SIGPIPE. Its stdout goes straight out on fd 6; fd 7 carries its status
/// out of the pipe. Neither stays open in [lines]: the command
/// substitution ends when the pipe's writers do.
List<String> cappedStderr(List<String> lines) => [
  'exec 6>&1',
  'rc=\$( { {',
  '  (',
  for (final line in lines) '    $line',
  '  ) 2>&1 >&6 6>&- 7>&-',
  '  echo \$? >&7',
  '} | { dd bs=1 count=${execStderrMax + 1} 2>/dev/null; cat >/dev/null; } >&2 6>&- 7>&-; } 7>&1 )',
  'exit "\$rc"',
];

/// Lines of `sh` that run [command] in the background and stop it when
/// stdin ends, then exit with its status. A program that loses its reader
/// can keep running until it next prints, maybe never; stdin ends when the
/// app closes the channel or the SSH connection goes. Its stderr is capped
/// on the PC ([cappedStderr]); neither fd 6 nor fd 7 stays open in the
/// stdin watcher.
///
/// The lines [first] run before it, in the same subshell and under the
/// same cap: what they set, [command] sees, and when they exit, with a
/// setup's exit 66 say, that is the script's status.
List<String> untilStdinEnds(
  String command, {
  List<String> first = const [],
}) => cappedStderr([
  ...first,
  'exec 3<&0',
  '$command </dev/null 3<&- &',
  'p=\$!',
  '{ cat <&3 >/dev/null 2>&1; kill \$p 2>/dev/null; } >/dev/null 2>&1 &',
  'w=\$!',
  'exec 3<&-',
  'wait \$p; s=\$?',
  'kill \$w 2>/dev/null',
  'exit \$s',
]);
