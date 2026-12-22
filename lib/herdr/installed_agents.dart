/// Which agents the PC can start, asked of the shell they start in.
///
/// The agents to ask about are the link's table (agent_programs.dart):
/// herdr's kinds, or the Herdr app's agents with the user's
/// `programs.json` over them, read from the PC beside the check of the
/// built-in ones ([sshKnownAgents]).
/// An agent counts as installed when the program its argv starts is.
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
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_exec.dart';
import 'agent_kind.dart';
import 'agent_programs.dart';
import 'server_api.dart' show hcAgentArgv;

/// The agents a link offers, in the order of its menus (null when the
/// list could not be read: the Herdr app's `programs.json`), and the ones
/// of them the PC can start: null when the check failed.
typedef KnownAgents = ({List<AgentProgram>? agents, Set<AgentProgram>? installed});

/// Gives the [KnownAgents] of a link. A failed check is no error: a dialog
/// that shows the answer listens a frame later, in another error zone,
/// where an error would count as uncaught.
typedef InstalledAgentsCheck = Future<KnownAgents> Function();

/// The check could not run or did not finish.
class InstalledAgentsException implements Exception {
  const InstalledAgentsException(this.message);

  final String message;

  @override
  String toString() => message;
}

const _complete = 'herdr-check-complete';
final _marker = RegExp(r'herdr-has:([0-9]+)$');
final _lineBreak = RegExp(r'\r?\n');

/// What the login shell runs for each program given, in POSIX sh and in
/// fish; the program names are arguments, never shell source. Neither
/// holds a quote or a backslash, so each goes inside single quotes as is.
/// Markers carry argument positions, not program names (which can have spaces).
/// The POSIX variables are namespaced because login profiles run before them.
const _posix =
    r'''shellherd_check_index=0; for shellherd_check_program; do shellherd_check_index=$((shellherd_check_index + 1)); unalias -- "$shellherd_check_program" 2>/dev/null; command -v "$shellherd_check_program" >/dev/null 2>&1 && echo "herdr-has:$shellherd_check_index"; done; echo; echo herdr-check-complete;''';
const _fish =
    r'''set -l i 0; for c in $argv[2..]; set i (math $i + 1); command -v $c >/dev/null 2>&1; and echo herdr-has:$i; end; echo; echo herdr-check-complete;''';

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
  final lines = out.split(_lineBreak);
  if (code != 0 || !lines.contains(_complete)) {
    throw InstalledAgentsException(
      'could not check installed agents (exit ${code ?? 'unknown'})',
    );
  }
  final found = {for (final line in lines) _marker.firstMatch(line)?[1]};
  return {
    for (final (i, p) in programs.indexed)
      if (found.contains('${i + 1}')) p,
  };
}

/// Checks over [ssh] which of [agents] the PC can start. A login shell
/// can be slow: [timeout] bounds the open and each silence (see [sshExec]).
Future<Set<AgentProgram>> sshInstalledAgents(
  SSHClient ssh,
  List<AgentProgram> agents, {
  required Duration timeout,
}) async {
  final found = await _sshInstalledPrograms(
    ssh,
    {for (final a in agents) a.program}.toList(),
    timeout: timeout,
  );
  return agents.where((a) => found.contains(a.program)).toSet();
}

/// Which of the programs [names] the PC has (see [sshInstalledAgents]).
Future<Set<String>> _sshInstalledPrograms(
  SSHClient ssh,
  List<String> names, {
  required Duration timeout,
}) async {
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
  return parseInstalledPrograms(names, out, code);
}

/// The largest `programs.json` the phone reads; a bigger one counts as
/// none. Small enough to parse on the UI isolate: the Herdr app's own
/// table of 124 programs is under a quarter of it.
const _maxTableBytes = 64 * 1024;

/// The command that prints the Herdr app's `programs.json` on the PC
/// (agent_programs.dart), at most one byte over [_maxTableBytes], and
/// nothing when there is none. `sh -c`, since the login shell that runs it
/// can be fish.
final herdrAppProgramsCommand = [
  'sh -c',
  shQuote(
    r'f="${HERDR_APP_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/herdr-app}/programs.json"; '
    '[ -f "\$f" ] || exit 0; head -c ${_maxTableBytes + 1} "\$f"',
  ),
].join(' ');

/// The Herdr app's agents on the PC over [ssh] ([herdrAppAgents]). A file
/// that is not UTF-8 counts as none, as in the Herdr app. Null when what
/// the file holds is not known: the link did not answer, or the file could
/// not be read or is too big (where the Herdr app would use none of it),
/// so that a list without the user's own agents is not offered as theirs.
Future<List<AgentProgram>?> sshHerdrAppAgents(
  SSHClient ssh, {
  required Duration timeout,
}) async {
  try {
    final (bytes, code) = await sshExecBytes(
      ssh,
      herdrAppProgramsCommand,
      timeout,
      maxBytes: _maxTableBytes + 1,
    );
    // A file over the cap is cut, so the read has no exit code.
    if (code != 0 || bytes.length > _maxTableBytes) return null;
    if (bytes.isEmpty) return builtInAgents;
    return herdrAppAgents(utf8.decode(bytes));
  } on TimeoutException {
    return null;
  } on SSHError {
    return null;
  } on FormatException {
    return builtInAgents;
  }
}

/// The agents of a link over [ssh] and which the PC can start: the Herdr
/// app's with [herdrApp], else herdr's.
///
/// For the Herdr app, the read of `programs.json` and the check of the
/// built-in agents' programs run at once, on two channels, so a menu costs
/// one round trip; only the programs the user's file adds are checked
/// after them. A read of `programs.json` that failed fails the check, with
/// no agents, so that the cache keeps no table the PC did not give.
Future<KnownAgents> sshKnownAgents(
  SSHClient ssh, {
  required Duration timeout,
  required bool herdrApp,
}) async {
  if (!herdrApp) {
    return (
      agents: herdrAgents,
      installed: await _orNull(
        sshInstalledAgents(ssh, herdrAgents, timeout: timeout),
      ),
    );
  }
  final builtIn = {for (final a in builtInAgents) a.program};
  final tableRead = sshHerdrAppAgents(ssh, timeout: timeout);
  final builtInCheck = _orNull(
    _sshInstalledPrograms(ssh, builtIn.toList(), timeout: timeout),
  );
  // Both run to their end; the first unexpected error is rethrown.
  await Future.wait([tableRead, builtInCheck]);
  final agents = await tableRead;
  if (agents == null) return (agents: null, installed: null);
  var found = await builtInCheck;
  final extra = {for (final a in agents) a.program}.difference(builtIn);
  if (found != null && extra.isNotEmpty) {
    final more = await _orNull(
      _sshInstalledPrograms(ssh, extra.toList(), timeout: timeout),
    );
    found = more == null ? null : {...found, ...more};
  }
  return (
    agents: agents,
    installed: found == null
        ? null
        : {for (final a in agents) if (found.contains(a.program)) a},
  );
}

/// What [check] found; null when it failed.
Future<T?> _orNull<T extends Object>(Future<T> check) async {
  try {
    return await check;
  } on InstalledAgentsException {
    return null;
  }
}

/// The check of a link over [ssh] (see [sshKnownAgents]), whose answers
/// [cache] keeps.
InstalledAgentsCheck sshInstalledAgentsCheck(
  SSHClient ssh, {
  required Duration timeout,
  required InstalledAgentsCache cache,
  required bool herdrApp,
}) =>
    () => cache.get(
      () => sshKnownAgents(ssh, timeout: timeout, herdrApp: herdrApp),
    );

/// Keeps the last answer of a check for [maxAge], as the Herdr app does,
/// so that each menu does not cost a login shell. A failed check (no
/// installed ones) is not kept, and calls while one runs share it.
class InstalledAgentsCache {
  InstalledAgentsCache({
    this.maxAge = const Duration(minutes: 1),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration maxAge;
  final DateTime Function() _now;

  Future<KnownAgents>? _running;
  (DateTime, KnownAgents)? _kept;

  /// The kept answer while it is younger than [maxAge], else the answer of
  /// [check], which is kept if it comes and its check did not fail.
  Future<KnownAgents> get(Future<KnownAgents> Function() check) {
    if (_kept case (final at, final agents)
        when _now().difference(at) < maxAge) {
      return Future.value(agents);
    }
    if (_running case final running?) return running;
    return _running = check()
        .then((agents) {
          if (agents.installed != null) _kept = (_now(), agents);
          return agents;
        })
        .whenComplete(() => _running = null);
  }
}
