import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../../ssh/ssh_exec.dart';
import 'agent_sessions.dart';
import 'transcript_command.dart';

/// Marks each line of [claudeSessionsCommand]'s output. Lines before it
/// come from the remote shell's startup files.
const claudeSessionMarker = 'shellherd-claude-session ';

/// The longest session file that is read; Claude Code's are under 1 KiB.
const _maxSessionFile = 64 * 1024;

/// Prints, for each process in [pids] that has a Claude Code session file
/// (`<config>/sessions/<pid>.json`, the config directory in
/// CLAUDE_CONFIG_DIR or `~/.claude`), one line: [claudeSessionMarker], the
/// pid and the file's JSON with its newlines dropped. Claude Code writes
/// that file for each interactive session and rewrites it when `/clear`
/// or `/resume` changes the session. The file is internal to Claude
/// Code: where it is missing, the pane shows its text.
///
/// Through `sh`, because the login shell can be fish.
String claudeSessionsCommand(List<int> pids) {
  if (pids.isEmpty || pids.any((p) => p <= 0)) {
    throw ArgumentError.value(pids, 'pids', 'not process ids');
  }
  final inner = [
    'd="$claudeConfigDir/sessions"',
    'for p in ${pids.join(' ')}; do',
    '  f="\$d/\$p.json"',
    '  [ -r "\$f" ] || continue',
    '  printf "%s%s " "$claudeSessionMarker" "\$p"',
    "  head -c $_maxSessionFile \"\$f\" | tr -d '\\n\\r'",
    '  echo',
    'done',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// The sessions in [output] of [claudeSessionsCommand] for [pids]. A line
/// counts only for a pid that was asked for, whose file is a JSON object
/// that names the same pid and a session id that [agentSessionId] takes.
Map<int, String> parseClaudeSessions(String output, Iterable<int> pids) {
  final asked = pids.toSet();
  final sessions = <int, String>{};
  for (final line in const LineSplitter().convert(output)) {
    final at = line.indexOf(claudeSessionMarker);
    if (at < 0) continue;
    final rest = line.substring(at + claudeSessionMarker.length);
    final space = rest.indexOf(' ');
    if (space < 0) continue;
    final pid = int.tryParse(rest.substring(0, space));
    if (pid == null || !asked.contains(pid)) continue;
    final Object? json;
    try {
      json = jsonDecode(rest.substring(space + 1));
    } on FormatException {
      continue;
    }
    if (json is! Map<String, Object?> || json['pid'] != pid) continue;
    final session = json['sessionId'];
    if (session is String && agentSessionId.hasMatch(session)) {
      sessions[pid] = session;
    }
  }
  return sessions;
}

/// An [AgentSessionLookup] that runs [claudeSessionsCommand] on the remote
/// host, on its own bounded exec channel.
AgentSessionLookup sshClaudeSessionLookup(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
}) => (pids) async {
  final (out, code) = await sshExec(ssh, claudeSessionsCommand(pids), timeout);
  if (code != 0) {
    throw ExecFailed('Claude Code session lookup', code ?? -1, out.trim());
  }
  return parseClaudeSessions(out, pids);
};
