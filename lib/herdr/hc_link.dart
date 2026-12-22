import 'package:dartssh2/dartssh2.dart';

import 'api/hc_client.dart';
import 'herdr_link.dart';

/// Finds the herdr-core socket of [session] (the default session if null)
/// on the remote host and says hello. [socketPath] skips the lookup.
///
/// It only dials the socket: `hc connect` would start a core when none
/// runs, and a core started over SSH lacks the desktop session.
///
/// Throws as [HerdrLink.connect] does; a missing socket is a
/// [HerdrNoSocketException]. Without [socketPath], throws [ArgumentError]
/// when [session] cannot be an hc session name.
Future<HcClient> connectHc(
  SSHClient ssh, {
  String? session,
  String? socketPath,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final path =
      socketPath ??
      (await hcSocketLookup(ssh, session: session, timeout: timeout)).path;
  return withSocketPath(
    path,
    () => HcClient.connect(sshDialer(ssh, path), timeout: timeout),
  );
}

/// A herdr-core socket that [hcSocketLookup] found: [named] when
/// `HC_SOCKET` named it, so it can be any session's.
typedef HcSocket = ({String path, bool named});

/// Finds the herdr-core socket of [session] (the default session if null)
/// on the remote host, as [connectHc] does without a path. Throws as
/// [remoteValue] does, and [ArgumentError], before the lookup, when
/// [session] cannot be an hc session name.
Future<HcSocket> hcSocketLookup(
  SSHClient ssh, {
  String? session,
  required Duration timeout,
}) {
  final name = hcSessionName(session);
  return remoteValue(
    ssh,
    hcSocketBase,
    (base) => hcSocket(base, name),
    what: 'socket dir lookup',
    timeout: timeout,
  );
}

/// Where herdr-core puts its sockets, as hc decides it on Linux and macOS
/// (herdr-core `paths.rs` at 74d904e, hc 0.1.21): `socket <path>` for a
/// non-empty `HC_SOCKET`, the socket of every session; else `run <dir>`
/// for a non-empty `$XDG_RUNTIME_DIR`, else for `/run/user/<uid>` if it
/// exists; else `state <dir>` for the state home.
///
/// `HC_SOCKET` counts only where the SSH shell sees it: exported in a file
/// a non-interactive shell reads, such as `~/.bashrc`, `~/.zshenv` or
/// fish's `config.fish`. hc's next choice, `socket` in herdr-core's
/// `config.toml`, is not read: that needs a TOML parse.
///
/// One with a newline or a carriage return, which the line that brings the
/// value back would cut, or longer than a socket path can be (107 bytes on
/// Linux, fewer on macOS), gives `socket` alone: no path, never a cut one.
/// That also bounds the output on the PC. The case patterns open with `(`
/// for macOS's bash 3.2, which misreads a bare `)` inside `$(...)`.
const hcSocketBase =
    r'$(if [ -n "$HC_SOCKET" ]; then n="$(printf "\n\r.")"; n="${n%.}"; '
    r'case $HC_SOCKET in (*[$n]*) printf "socket";; '
    r'(*) if [ ${#HC_SOCKET} -le 107 ]; then printf "socket %s" "$HC_SOCKET"; '
    r'else printf "socket"; fi;; esac; '
    r'elif [ -n "$XDG_RUNTIME_DIR" ]; then printf "run %s" "$XDG_RUNTIME_DIR"; '
    r'elif [ -d "/run/user/$(id -u)" ]; then printf "run /run/user/%s" "$(id -u)"; '
    r'else printf "state %s" "${XDG_STATE_HOME:-$HOME/.local/state}"; fi)';

/// The socket of hc session [name] from what [hcSocketBase] gave:
/// `HC_SOCKET` itself, whatever the session, as hc does;
/// `<run>/herdr-core/<name>.sock`, or
/// `<state>/herdr-core/<name>/<name>.sock`. Null for anything else, such
/// as a relative `HC_SOCKET`: hc reads it from its own working folder,
/// which is not known for the desktop's core.
String? hcSocketPath(String base, String name) {
  const socket = 'socket ', run = 'run ', state = 'state ';
  if (base.startsWith('$socket/')) return base.substring(socket.length);
  if (base.startsWith('$run/')) {
    return '${base.substring(run.length)}/herdr-core/$name.sock';
  }
  if (base.startsWith('$state/')) {
    return '${base.substring(state.length)}/herdr-core/$name/$name.sock';
  }
  return null;
}

/// [hcSocketPath] of [base] and [name], and whether `HC_SOCKET` named it.
HcSocket? hcSocket(String base, String name) {
  final path = hcSocketPath(base, name);
  if (path == null) return null;
  return (path: path, named: base.startsWith('socket '));
}

/// The hc session name that [session] stands for, by the rules of hc:
/// spaces around it dropped, empty or null for `default`, and no name that
/// cannot be a folder name. Throws [ArgumentError] for such a name.
String hcSessionName(String? session) {
  final name = session?.trim() ?? '';
  if (name.isEmpty) return 'default';
  if (name == '.' ||
      name == '..' ||
      name.runes.any((c) => c < 0x20 || (c >= 0x7f && c < 0xa0)) ||
      name.contains(RegExp(r'[/\\:*?"<>|]'))) {
    throw ArgumentError.value(session, 'session', 'not an hc session name');
  }
  return name;
}
