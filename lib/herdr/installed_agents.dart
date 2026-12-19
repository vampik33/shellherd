/// Which agents the PC can start, asked of the shell they start in.
///
/// A port of the Herdr app's check (herdr-app src/remote_shell.rs `check`
/// and src/programs.rs `installed_result`, checked at herdr-app 0.1.21):
/// the user's `$SHELL`, with its login and interactive profiles, as
/// [hcAgentArgv] starts an agent, looks up each program with `command -v`,
/// so shell functions count and aliases do not (they cannot be run by
/// name). A shell other than sh, bash, zsh, dash, ksh or fish is replaced by
/// `sh`. Each found program is a marked line, and the check ends with a
/// line of its own: an interactive shell may print a greeting or prompt
/// escapes around them. Without that last line, or with an exit code other
/// than 0, the check failed: it says nothing about what is installed.
///
/// The script holds no backslash and no nested quoting: the login shell that
/// runs the command can be fish, which reads `\'` and `\\` inside single
/// quotes as escapes, so nested `'\''` quoting would reach `sh` broken. The PC drops the
/// shells' stderr and caps stdout at [_maxBytes].
library;

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_exec.dart';
import 'agent_kind.dart';
import 'server_api.dart' show hcAgentArgv;

/// Gives the agents the PC can start; null when the check failed. Not an
/// error: a dialog that shows the answer listens a frame later, in another
/// error zone, where an error would count as uncaught.
typedef InstalledAgentsCheck = Future<Set<AgentProgram>?> Function();

/// The check could not run or did not finish.
class InstalledAgentsException implements Exception {
  const InstalledAgentsException(this.message);

  final String message;

  @override
  String toString() => message;
}

const _complete = 'herdr-check-complete';
final _marker = RegExp(r'herdr-has:(\S+)');
final _lineBreak = RegExp(r'\r?\n');

/// What the login shell runs for each program given, in POSIX sh and in
/// fish; the program names are arguments, never shell source. Neither
/// holds a quote or a backslash, so each goes inside single quotes as is.
const _posix =
    r'''for c; do unalias -- "$c" 2>/dev/null; command -v "$c" >/dev/null 2>&1 && echo "herdr-has:$c"; done; echo; echo herdr-check-complete;''';
const _fish =
    r'''for c in $argv[2..]; command -v $c >/dev/null 2>&1; and echo herdr-has:$c; end; echo; echo herdr-check-complete;''';

/// How much of the check's output the PC sends, and the phone reads.
const _maxBytes = 64 * 1024;

final _script =
    r'''shell=${SHELL:-/bin/sh}
case "${shell##*/}" in
  fish) exec "$shell" -lic '@FISH' "$shell" "$@" ;;
  sh|bash|zsh|dash|ksh) exec "$shell" -lic '@POSIX' "$shell" "$@" ;;
  *) exec sh -c '@POSIX' sh "$@" ;;
esac'''
        .replaceAll('@FISH', _fish)
        .replaceAll('@POSIX', _posix);

/// The command that checks which of [programs] the PC can start: `sh -c`,
/// since the login shell that runs it can be fish, with its stderr dropped
/// and its stdout capped on the PC. The names are arguments, never shell
/// source.
String installedProgramsCommand(Iterable<String> programs) => [
  'sh -c',
  shQuote(_script),
  'sh',
  for (final p in programs) shQuote(p),
  '2>/dev/null | head -c $_maxBytes',
].join(' ');

/// The ones of [programs] that the output [out] of
/// [installedProgramsCommand], which exited with [code], found. A marker
/// counts anywhere in a line, as in the Herdr app: a greeting without a
/// newline can come before it. Throws [InstalledAgentsException] when the
/// check did not complete.
Set<String> parseInstalledPrograms(
  Iterable<String> programs,
  String out,
  int? code,
) {
  if (code != 0 || !out.split(_lineBreak).contains(_complete)) {
    throw InstalledAgentsException(
      'could not check installed agents (exit ${code ?? 'unknown'})',
    );
  }
  final found = {for (final m in _marker.allMatches(out)) m[1]};
  return {
    for (final p in programs)
      if (found.contains(p)) p,
  };
}

/// Checks over [ssh] which [AgentProgram]s the PC can start. A login shell
/// can be slow: [timeout] bounds the open and each silence (see [sshExec]).
Future<Set<AgentProgram>> sshInstalledAgents(
  SSHClient ssh, {
  required Duration timeout,
}) async {
  final names = [for (final a in AgentProgram.values) a.name];
  final String out;
  final int? code;
  try {
    (out, code) = await sshExec(
      ssh,
      installedProgramsCommand(names),
      timeout,
      maxBytes: _maxBytes,
      allowMalformed: true,
    );
  } on TimeoutException {
    throw InstalledAgentsException(
      'the check of installed agents took longer than ${timeout.inSeconds} s',
    );
  } on SSHError catch (e) {
    throw InstalledAgentsException('the link to the PC failed: $e');
  }
  final found = parseInstalledPrograms(names, out, code);
  return AgentProgram.values.where((a) => found.contains(a.name)).toSet();
}

/// The check of a link over [ssh], whose answers [cache] keeps: null when
/// it failed (see [InstalledAgentsCheck]).
InstalledAgentsCheck sshInstalledAgentsCheck(
  SSHClient ssh, {
  required Duration timeout,
  required InstalledAgentsCache cache,
}) => () => cache
    .get(() => sshInstalledAgents(ssh, timeout: timeout))
    .then<Set<AgentProgram>?>((found) => found)
    .catchError(
      (Object _) => null,
      test: (e) => e is InstalledAgentsException,
    );

/// Keeps the last answer of a check for [maxAge], as the Herdr app does,
/// so that each menu does not cost a login shell. A failed check is not
/// kept, and calls while one runs share it.
class InstalledAgentsCache {
  InstalledAgentsCache({
    this.maxAge = const Duration(minutes: 1),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration maxAge;
  final DateTime Function() _now;

  Future<Set<AgentProgram>>? _running;
  (DateTime, Set<AgentProgram>)? _kept;

  /// The kept answer while it is younger than [maxAge], else the answer of
  /// [check], which is kept if it comes.
  Future<Set<AgentProgram>> get(Future<Set<AgentProgram>> Function() check) {
    if (_kept case (final at, final agents)
        when _now().difference(at) < maxAge) {
      return Future.value(agents);
    }
    if (_running case final running?) return running;
    return _running = check()
        .then((agents) {
          _kept = (_now(), agents);
          return agents;
        })
        .whenComplete(() => _running = null);
  }
}
