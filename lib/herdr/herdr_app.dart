import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_exec.dart';

/// Runs one command of the Herdr app's window, as `herdr-app do` does:
/// [command] with its arguments [args]. Throws [HerdrAppException] when
/// the window refuses it or there is none.
typedef HerdrAppRunner = Future<void> Function(
  String command,
  Map<String, Object?> args,
);

/// The Herdr app's window refused a command, or no window runs.
class HerdrAppException implements Exception {
  const HerdrAppException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A [HerdrAppRunner] over an SSH exec on the PC. The window must be open
/// there: `herdr-app do` talks to it, not to herdr-core.
HerdrAppRunner sshHerdrApp(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 30),
}) => (command, args) async {
  final String out;
  final int? code;
  try {
    (out, code) = await sshExec(
      ssh,
      herdrAppCommand(command, args),
      timeout,
      maxBytes: 64 * 1024,
      allowMalformed: true,
    );
  } on TimeoutException {
    throw HerdrAppException(
      'The Herdr app did not answer within ${timeout.inSeconds} s.',
    );
  }
  checkHerdrAppReply(out, code);
};

/// App commands are dotted words, such as `space.new`.
final _command = RegExp(r'^[a-z_]+(\.[a-z_]+)*$');

/// `herdr-app do <command> <args as JSON>` through `sh`, because the login
/// shell can be fish. It finds herdr-app on the PATH, else in
/// `~/.local/bin`, where its installer puts it. Its errors go to stdout,
/// so their text comes back.
///
/// The JSON travels as base64, so no quote or backslash of a name the
/// user typed reaches the shell: fish reads both inside single quotes.
String herdrAppCommand(String command, Map<String, Object?> args) {
  if (!_command.hasMatch(command)) {
    throw ArgumentError.value(command, 'command', 'not a Herdr app command');
  }
  final json = base64Encode(utf8.encode(jsonEncode(args)));
  final inner = [
    'a=\$(printf %s $json | base64 -d) || exit 1',
    'for h in herdr-app "\$HOME/.local/bin/herdr-app"; do',
    '  command -v "\$h" >/dev/null 2>&1 || continue',
    '  exec "\$h" do $command "\$a" 2>&1',
    'done',
    'echo "herdr-app is not on the PATH or in ~/.local/bin"',
    'exit 127',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// Throws [HerdrAppException] for what `herdr-app do` printed, [out], and
/// its exit [code], unless the command worked. It prints
/// `{"error": "..."}` for a refused command.
void checkHerdrAppReply(String out, int? code) {
  if (code == 0) return;
  final text = out.trim();
  if (text.contains('no Herdr window')) {
    throw const HerdrAppException('The Herdr app is not open on the PC.');
  }
  if (code == 127) {
    throw const HerdrAppException(
      'herdr-app is not on the PATH or in ~/.local/bin on the PC.',
    );
  }
  Object? reply;
  try {
    reply = jsonDecode(text);
  } on FormatException {
    reply = null;
  }
  if (reply case {'error': final String error}) throw HerdrAppException(error);
  throw HerdrAppException(
    text.isEmpty
        ? 'herdr-app ended with exit code ${code ?? 'unknown'}.'
        : text,
  );
}
