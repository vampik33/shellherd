import 'package:dartssh2/dartssh2.dart';

import '../../ssh/ssh_exec.dart';
import 'agent_sessions.dart';
import 'transcript_command.dart';

/// Marks each line of [codexSessionsCommand]'s output. Lines before it
/// come from the remote shell's startup files.
const codexSessionMarker = 'shellherd-codex-session ';

/// Prints, for each process in [pids], what Codex holds open of its
/// sessions, one line each, after [codexSessionMarker] and the pid asked
/// for. Codex is the first process that holds a thread's lock, of the
/// process and those under it in breadth-first order: the process itself,
/// or the native Codex under node in an npm install. The files of every
/// other process are left out, as a tool's `tail -f` of another rollout or
/// a Codex run by a tool, which holds its own lock; with no lock held,
/// nothing is printed for the process. The lines are:
///
/// - `lock <id>` for a thread's lock (`thread-writer-locks/<id>.lock`),
///   held from the thread's start;
/// - `rollout <mtime> <fields>` for a rollout
///   (`sessions/YYYY/MM/DD/rollout-*.jsonl`), held from the first
///   message: the seconds of its last change, and the `id`, `session_id`
///   (a subagent's names the thread that started it) and `thread_source`
///   fields and a subagent `source` of its first line.
///
/// Only Codex run without its background server (`codex --no-daemon`, or
/// with `daemon_auto_start` off) holds them itself: the server holds those
/// of all its terminals. The open files come from `/proc/<pid>/fd`, or
/// from `lsof` where there is no `/proc` (macOS). Through `sh`, because
/// the login shell can be fish.
String codexSessionsCommand(List<int> pids) {
  if (pids.isEmpty || pids.any((p) => p <= 0)) {
    throw ArgumentError.value(pids, 'pids', 'not process ids');
  }
  final inner = [
    r'procs=$(ps -A -o pid= -o ppid= 2>/dev/null)',
    // The pid $1 and those under it, breadth first: each pass adds the
    // children of those the pass before added.
    'tree() {',
    r'''  printf '%s\n' "$procs" | awk -v r="$1" '{ p[NR] = $1; q[NR] = $2 }''',
    r'''    END { s[r] = 1; print r; n = 1; f[1] = r''',
    r'''      while (n) { m = 0; for (j = 1; j <= n; j++) for (i = 1; i <= NR; i++)''',
    r'''        if (q[i] == f[j] && !(p[i] in s)) { s[p[i]] = 1; print p[i]; g[++m] = p[i] }''',
    r'''        n = m; for (j = 1; j <= n; j++) f[j] = g[j] } }' ''',
    '}',
    // The files open by the pid $1.
    'files() {',
    '  if [ -d /proc/self/fd ]; then',
    r'''    for l in /proc/"$1"/fd/*; do readlink "$l"; done 2>/dev/null''',
    '  else',
    r'''    lsof -n -P -w -a -p "$1" -Fn 2>/dev/null | sed -n 's/^n//p' ''',
    '  fi',
    '}',
    'for r in ${pids.join(' ')}; do',
    // Only the files of the first that holds a thread's lock.
    r'''  for p in $(tree "$r"); do''',
    r'''    fs=$(files "$p" | sort -u)''',
    r'''    printf '%s\n' "$fs" | grep -q '/thread-writer-locks/.*\.lock$' || continue''',
    r'''    printf '%s\n' "$fs" | while IFS= read -r f; do''',
    r'''      case $f in''',
    '        */thread-writer-locks/*.lock)',
    r'''          n=${f##*/}''',
    '          printf "%s%s lock %s\\n" "$codexSessionMarker" "\$r" "\${n%.lock}" ;;',
    '        */sessions/*/*/*/rollout-*.jsonl)',
    r'''          [ -r "$f" ] || continue''',
    r'''          m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)''',
    r'''          h=$(head -n 1 "$f" | grep -o -E '"(id|session_id|thread_source)":"[^"]*"|"source":[{]"subagent"' | head -n 8 | tr '\n' ' ')''',
    '          printf "%s%s rollout %s %s\\n" "$codexSessionMarker" "\$r" "\${m:-0}" "\$h" ;;',
    '      esac',
    '    done',
    '    break',
    '  done',
    'done',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// The session of each of [pids] in [output] of [codexSessionsCommand]: of
/// the threads a process holds, the one most recently active, by the last
/// change of its rollouts or those of its subagents, or by when it started
/// (after `/new`, a thread with no message yet has only its lock; see
/// [_lockOnlyMargin]). A rollout counts only with the lock of its thread
/// (the `id` of its first line, also after a rewind): Codex holds the lock
/// of each thread it writes. A subagent's thread counts for the thread that
/// started it, or for none when its rollout does not name that thread. A
/// thread resumed with `/resume` shows once it changes: the threads before
/// it stay open.
Map<int, String> parseCodexSessions(String output, Iterable<int> pids) {
  final asked = pids.toSet();
  final locks = <int, Set<String>>{};
  final rollouts = <int, List<_Rollout>>{};
  for (final line in output.split('\n')) {
    final at = line.indexOf(codexSessionMarker);
    if (at < 0) continue;
    final parts = line.substring(at + codexSessionMarker.length).split(' ');
    final pid = int.tryParse(parts.first);
    if (pid == null || !asked.contains(pid) || parts.length < 3) continue;
    switch (parts[1]) {
      case 'lock' when parts.length == 3 && agentSessionId.hasMatch(parts[2]):
        (locks[pid] ??= {}).add(parts[2]);
      case 'rollout':
        if (_rollout(parts[2], parts.skip(3).join(' ')) case final r?) {
          (rollouts[pid] ??= []).add(r);
        }
    }
  }
  return {
    for (final MapEntry(key: pid, value: held) in locks.entries)
      pid: ?_mostActive(held, [
        for (final r in rollouts[pid] ?? const <_Rollout>[])
          if (held.contains(r.id)) r,
      ]),
  };
}

/// A rollout a process holds: its thread, the thread it counts for (null
/// for none), and its last change, in ms since the epoch.
typedef _Rollout = ({String id, String? root, int changed});

/// The rollout of [changed] (seconds) and [fields] (see
/// [codexSessionsCommand]); null without a thread id.
_Rollout? _rollout(String changed, String fields) {
  final seconds = int.tryParse(changed);
  final found = <String, String>{};
  for (final m in _field.allMatches(fields)) {
    found.putIfAbsent(m[1] ?? 'subagent', () => m[2] ?? '');
  }
  final id = found['id'];
  if (seconds == null || id == null || !agentSessionId.hasMatch(id)) {
    return null;
  }
  final subagent =
      found['thread_source'] == 'subagent' || found.containsKey('subagent');
  final root = switch (found['session_id']) {
    final s? when agentSessionId.hasMatch(s) && !(subagent && s == id) => s,
    null when !subagent => id,
    _ => null,
  };
  return (id: id, root: root, changed: seconds * 1000);
}

final _field = RegExp(
  r'"(id|session_id|thread_source)":"([^"]*)"|"source":\{"subagent"',
);

/// Of the threads of [locks] and [rollouts], the one that counts (see
/// [parseCodexSessions]) most recently active; of two, the later id.
String? _mostActive(Set<String> locks, List<_Rollout> rollouts) {
  final rootOf = {for (final r in rollouts) r.id: r.root};
  final active = <String, int>{};
  void seen(String? root, int at) {
    if (root == null) return;
    if (at > (active[root] ?? at - 1)) active[root] = at;
  }

  for (final r in rollouts) {
    seen(r.root, r.changed);
    seen(r.root, _started(r.id));
  }
  for (final id in locks) {
    if (!rootOf.containsKey(id)) seen(id, _started(id) - _lockOnlyMargin);
  }
  String? best;
  for (final MapEntry(key: id, value: at) in active.entries) {
    final was = best == null ? null : active[best]!;
    if (was == null || at > was || (at == was && id.compareTo(best!) > 0)) {
      best = id;
    }
  }
  return best;
}

/// How much earlier than its start a thread seen only by its lock counts,
/// in ms. A subagent's lock can show before its rollout, so before it
/// names the thread that started it; but spawning it first writes the
/// spawn call to that thread's rollout, whose last change has whole
/// seconds only. A thread started with `/new` comes later, when the user
/// asks for it.
const _lockOnlyMargin = 3000;

final _uuidV7 = RegExp(r'^([0-9a-f]{8})-([0-9a-f]{4})-7[0-9a-f]{3}-');

/// When the thread [id] started, in ms since the epoch: Codex's thread ids
/// are UUIDv7, which start with it. 0 for an id that is not one.
int _started(String id) => switch (_uuidV7.firstMatch(id)) {
  final m? => int.parse('${m[1]}${m[2]}', radix: 16),
  null => 0,
};

/// An [AgentSessionLookup] that runs [codexSessionsCommand] on the remote
/// host, on its own bounded exec channel.
AgentSessionLookup sshCodexSessionLookup(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
}) => (pids) async {
  final (out, code) = await sshExec(ssh, codexSessionsCommand(pids), timeout);
  if (code != 0) {
    throw ExecFailed('Codex session lookup', code ?? -1, out.trim());
  }
  return parseCodexSessions(out, pids);
};
