import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_exec.dart';

/// Runs one command of the Herdr app's window, as `herdr-app do` does:
/// [command] with its arguments [args]. Returns the window's reply, such
/// as `{"space": "sp1", "tab": "tb1", "terminal": "t7"}` for `tab.new`;
/// empty when it printed no JSON object. Throws [HerdrAppException] when
/// the window refuses it or there is none.
typedef HerdrAppRunner = Future<Map<String, Object?>> Function(
  String command,
  Map<String, Object?> args,
);

/// The Herdr app's window refused a command, or no window runs.
class HerdrAppException implements Exception {
  const HerdrAppException(this.message, {this.nothingRan = false});

  final String message;

  /// The command certainly did nothing: no window is open, herdr-app is
  /// missing, or the window found no such terminal. Otherwise it may have
  /// run.
  final bool nothingRan;

  @override
  String toString() => message;
}

/// A [HerdrAppRunner] over an SSH exec on the PC. The window must be open
/// there: `herdr-app do` talks to it, not to herdr-core. A link that fails
/// or does not answer is a [HerdrAppException] too. A command waits
/// [timeout], one that starts a terminal [launchTimeout]: see
/// [herdrAppTimeout].
HerdrAppRunner sshHerdrApp(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 30),
  Duration launchTimeout = const Duration(seconds: 60),
}) => (command, args) async {
  final wait = herdrAppTimeout(
    command,
    timeout: timeout,
    launch: launchTimeout,
  );
  final String out;
  final int? code;
  try {
    (out, code) = await sshExec(
      ssh,
      herdrAppCommand(command, args),
      wait,
      maxBytes: 64 * 1024,
      allowMalformed: true,
    );
  } on TimeoutException {
    throw HerdrAppException(
      'The Herdr app did not answer within ${wait.inSeconds} s. It may '
      'have happened anyway.',
    );
  } on SSHError catch (e) {
    throw HerdrAppException(
      'The link to the PC failed: $e. It may have happened anyway.',
    );
  }
  return checkHerdrAppReply(out, code);
};

/// The commands that start a terminal: the window gives each 45 s (two
/// folders, each with a shell to fall back to, at up to 10 s a call), and
/// `herdr-app do` waits 5 s more for its reply.
const _launches = {'space.new', 'tab.new', 'pane.split', 'terminal.open'};

/// How long to wait for [command]: [launch] for one that starts a terminal,
/// which must outlast the 50 s that `herdr-app do` waits for the window
/// (herdr-app after 0.1.21; 0.1.21 itself answers after 5 s that the
/// window did not answer), so that a slow start does not read as lost and
/// get tried again; [timeout] for the others.
Duration herdrAppTimeout(
  String command, {
  required Duration timeout,
  required Duration launch,
}) => _launches.contains(command) ? launch : timeout;

/// App commands are dotted words, such as `space.new`.
final _command = RegExp(r'^[a-z_]+(\.[a-z_]+)*$');

/// `herdr-app do <command> <args as JSON>` through `sh`, because the login
/// shell can be fish. It finds herdr-app on the PATH, else in
/// `~/.local/bin`, where its installer puts it. Its errors go to stdout,
/// so their text comes back.
///
/// The JSON travels as printf's octal escapes, one per byte, so no quote
/// or backslash of a name the user typed reaches the shell: fish reads
/// `\'` and `\\` inside single quotes, but keeps a backslash before a
/// digit. Not base64: older macOS decodes it with -D, not -d.
String herdrAppCommand(String command, Map<String, Object?> args) {
  if (!_command.hasMatch(command)) {
    throw ArgumentError.value(command, 'command', 'not a Herdr app command');
  }
  final json = [
    for (final byte in utf8.encode(jsonEncode(args)))
      '\\${byte.toRadixString(8).padLeft(3, '0')}',
  ].join();
  final inner = [
    'a=\$(printf "$json")',
    'for h in herdr-app "\$HOME/.local/bin/herdr-app"; do',
    '  command -v "\$h" >/dev/null 2>&1 || continue',
    '  exec "\$h" do $command "\$a" 2>&1',
    'done',
    'echo "herdr-app is not on the PATH or in ~/.local/bin"',
    'exit 127',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// The reply in what `herdr-app do` printed, [out], with its exit [code]:
/// the JSON object it printed, or an empty one. Throws
/// [HerdrAppException] unless the command worked. It prints
/// `{"error": "..."}` for a refused command.
Map<String, Object?> checkHerdrAppReply(String out, int? code) {
  final text = out.trim();
  // A reply that is no JSON object names nothing to follow.
  if (code == 0) return _jsonObject(text) ?? const {};
  if (text.contains('no Herdr window')) {
    throw const HerdrAppException(
      'The Herdr app is not open on the PC.',
      nothingRan: true,
    );
  }
  if (code == 127) {
    throw const HerdrAppException(
      'herdr-app is not on the PATH or in ~/.local/bin on the PC.',
      nothingRan: true,
    );
  }
  if (_jsonObject(text) case {'error': final String error}) {
    // herdr-app 0.1.21 (control.rs) says this when the window took the
    // command but did not reply within its wait: it may still run it.
    if (error == 'the window did not answer') {
      throw const HerdrAppException(
        'The Herdr app did not answer in time. It may have happened anyway.',
      );
    }
    // Of the window's other refusals, only this one is known to come
    // before it acts (herdr-app 0.1.21, window.rs): any other may have run.
    throw HerdrAppException(
      error,
      nothingRan: error.startsWith('no running terminal '),
    );
  }
  // No exit status: the link can have dropped after the command started.
  if (code == null) {
    throw HerdrAppException(
      'herdr-app gave no exit status${text.isEmpty ? '' : ': $text'}. It '
      'may have happened anyway.',
    );
  }
  throw HerdrAppException(
    text.isEmpty
        ? 'herdr-app ended with exit code $code.'
        : text,
  );
}

/// [text] as a JSON object; null when it is none.
Map<String, Object?>? _jsonObject(String text) {
  try {
    return switch (jsonDecode(text)) {
      final Map<String, Object?> object => object,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}
