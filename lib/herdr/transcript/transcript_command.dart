import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../../ssh/ssh_exec.dart';
import '../agent_kind.dart';
import 'transcript_stream.dart';

/// A [TranscriptOpener] that runs [transcriptCommand] on the remote host,
/// each read on its own exec channel.
TranscriptOpener sshTranscriptOpener(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
}) =>
    (session, from, readId) async => SshExecChannel(
      await openExec(
        ssh,
        transcriptCommand(session, readId: readId, from: from),
        timeout,
      ),
      'transcript read',
    );

/// Claude Code and Codex session ids are UUIDs. Only these characters
/// reach the command: a quote or a backslash would also break the quoting for
/// fish, which reads both inside single quotes.
final agentSessionId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// Throws [ArgumentError] for a read id that a command does not take.
void _checkReadId(String readId) {
  if (!transcriptReadId.hasMatch(readId)) {
    throw ArgumentError.value(readId, 'readId', 'not a read id');
  }
}

/// Finds the transcript of [session] on the remote host (see
/// [_transcripts]; the newest if there are several), and prints a header line ([transcriptHeader]), then the file from where
/// the read starts, and each line added to it, until stdin ends.
///
/// The read starts at the line of [from] when the file has its inode, is
/// not shorter than its offset, and grew by at most [transcriptTail] past
/// it: the reader has the lines before the offset, and checks that the
/// file still has the line before it. Otherwise at the last
/// [transcriptTail] bytes and the one before them, or at the start of a
/// smaller file.
///
/// The agent writes the file with the first message, after herdr learns
/// of the session: until the file is there, the header says 0 and the
/// command waits for it, then reads it from the start. A file of more than
/// [transcriptTail] and one bytes by then, as one moved into place, ends
/// the read instead, sending none of it: the next read starts near its
/// end, as above. Without the
/// directory of its transcripts, the agent keeps them elsewhere: it exits
/// 66 then.
///
/// The file is opened once, and the header and the read are of what was
/// opened, not of the path: a file renamed over it does not join the
/// read. The read ends, within 2 s, once the newest transcript of the
/// session is another file (a rewound Codex session writes a new one) or
/// there is none: the next read starts over.
///
/// Its stderr, from finding and opening the file as from the read, is
/// capped on the PC ([untilStdinEnds]).
///
/// Through `sh`, because the login shell can be fish. Throws
/// [ArgumentError] for an id or a mark it does not take.
String transcriptCommand(
  TranscriptSession session, {
  required String readId,
  TranscriptMark? from,
}) {
  if (!agentSessionId.hasMatch(session.id)) {
    throw ArgumentError.value(session, 'session', 'not a session id');
  }
  _checkReadId(readId);
  if (from != null &&
      (!transcriptInode.hasMatch(from.inode) ||
          from.line < 0 ||
          from.line > from.offset)) {
    throw ArgumentError.value(from, 'from', 'not a transcript mark');
  }
  const cut = transcriptTail + 1;
  // Under the read's stderr cap too: the exit-66 message names the
  // directory, as long as CLAUDE_CONFIG_DIR or CODEX_HOME make it.
  final setup = [
    ..._findTranscript(session),
    ..._openTranscript,
    'start=0',
    'if [ -n "\$f" ]; then',
    for (final line in _sizeAndInode(4)) '  $line',
    '  if [ "\$size" -gt $cut ]; then start=\$((size - $cut)); fi',
    if (from != null) ...[
      '  if [ "\$ino" = ${from.inode} ] && [ "\$size" -ge ${from.offset} ] &&',
      '    [ \$((size - ${from.offset})) -le $transcriptTail ]; then',
      '    start=${from.line}',
      '  fi',
    ],
    '  echo "$transcriptHeader$readId \$size \$start \${ino:--}"',
    'else',
    '  echo "$transcriptHeader$readId 0 0 -"',
    'fi',
  ];
  final inner = untilStdinEnds(
    '{ if [ -z "\$f" ]; then while [ -z "\$f" ]; do sleep 1; find_f; open_f; done; '
    '${_sizeAndInode(4).first}; [ "\$size" -gt $cut ] && exit 0; fi; '
    'tail -c +\$((start + 1)) -f /dev/fd/4 & t=\$!; '
    'trap \'kill \$t 2>/dev/null; exit 143\' TERM; '
    'while kill -0 \$t 2>/dev/null; do sleep 2; '
    'find_f; [ "\$f" -ef /dev/fd/4 ] || { kill \$t; exit 0; }; done; }',
    first: setup,
  ).join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// Lines of `sh` that define `open_f`, which opens `f` on fd 4 (fd 3 is
/// for [untilStdinEnds]) or empties it where it cannot, and run it.
/// `command` keeps a failed open from ending `sh`.
const _openTranscript = [
  'open_f() { [ -z "\$f" ] || command exec 4< "\$f" || f=; }',
  'open_f',
];

/// Lines of `sh` that set `d` to the directory of the transcripts of
/// [session]'s agent, or exit 66 without one, and the pattern, under `d`,
/// of its transcript files:
///
/// - Claude Code: `<config>/projects/<project>/<id>.jsonl`, with the config
///   directory in CLAUDE_CONFIG_DIR or `~/.claude`;
/// - Codex: `<home>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl`, and
///   `rollout-<time>-<id>_<rollout id>.jsonl` for each rewind, with its
///   home in CODEX_HOME or `~/.codex`.
({List<String> dir, String files}) _transcripts(TranscriptSession session) {
  final (dir, name, files) = switch (session.kind) {
    AgentKind.claude => (
      '$claudeConfigDir/projects',
      'Claude Code',
      ['*/${session.id}.jsonl'],
    ),
    AgentKind.codex => (
      '$codexHome/sessions',
      'Codex',
      [
        '*/*/*/rollout-*-${session.id}.jsonl',
        '*/*/*/rollout-*-${session.id}_*.jsonl',
      ],
    ),
    // Its chat reads OpenCode's API (opencode_session.dart).
    AgentKind.opencode => throw ArgumentError.value(
      session,
      'session',
      'OpenCode keeps no transcript file',
    ),
  };
  return (
    dir: [
      'd="$dir"',
      '[ -d "\$d" ] || { echo "no $name transcripts in \$d" >&2; exit 66; }',
    ],
    files: [for (final f in files) '"\$d"/$f'].join(' '),
  );
}

/// Lines of `sh` that set `f` to the transcript of [session] (see
/// [transcriptCommand]), empty while there is none, and define `find_f`
/// to look again. Without the directory of its transcripts they exit 66.
List<String> _findTranscript(TranscriptSession session) {
  final (:dir, :files) = _transcripts(session);
  return [
    ...dir,
    'find_f() {',
    '  f=',
    '  for g in $files; do',
    '    [ -r "\$g" ] || continue',
    '    { [ -z "\$f" ] || [ "\$g" -nt "\$f" ]; } && f=\$g',
    '  done',
    '}',
    'find_f',
  ];
}

/// Lines of `sh` that set `size` and `ino` for the file open on [fd]:
/// the one read, whatever the path names by then. Both come from its
/// metadata: on macOS, a read through `/dev/fd` moves the offset of [fd].
List<String> _sizeAndInode(int fd) => [
  'size=\$((\$(${_sizeOf('/dev/fd/$fd')})))',
  'ino=\$(${_inodeOf('/dev/fd/$fd')})',
];

/// `sh` that prints the size of the file at [path], following links, in
/// bytes whatever block size GNU ls is told to use.
String _sizeOf(String path) =>
    'unset LS_BLOCK_SIZE BLOCK_SIZE; '
    'ls -lnL -- $path | { read -r _ _ _ _ s _; echo "\$s"; }';

/// `sh` that prints the inode of the file at [path], following links.
String _inodeOf(String path) =>
    'ls -iL -- $path 2>/dev/null | { read -r i _; echo "\$i"; }';

/// Claude Code's config directory, in `sh`.
const claudeConfigDir = r'${CLAUDE_CONFIG_DIR:-$HOME/.claude}';

/// Codex's home directory, in `sh`.
const codexHome = r'${CODEX_HOME:-$HOME/.codex}';

/// The line in front of the bytes of a range or a tail read: `gzip` when
/// they come gzipped, `plain` when the remote host has no gzip.
const transcriptBodyHeader = 'shellherd-body ';

/// Lines of `sh` that print [transcriptBodyHeader] and then the [length]
/// bytes from [from] of the file open on fd 3, gzipped where the host has
/// gzip. Both are `sh` arithmetic. JSONL shrinks to a fifth or less: the
/// first read of a chat is up to 256 KiB, and each earlier load 2 MiB.
List<String> _body(String from, String length) => [
  'if command -v gzip >/dev/null 2>&1; then',
  '  echo "${transcriptBodyHeader}gzip"',
  '  tail -c +\$(($from + 1)) <&3 | head -c \$(($length)) | gzip -c',
  'else',
  '  echo "${transcriptBodyHeader}plain"',
  '  tail -c +\$(($from + 1)) <&3 | head -c \$(($length))',
  'fi',
];

/// The [length] bytes that [output], the output of a range or a tail read
/// past its header line, holds: the [transcriptBodyHeader] line and then
/// the bytes, gzipped or plain. Throws [TranscriptRangeFailed] when that
/// line is missing, the gzip does not read, or the bytes are not [length]:
/// a gzip that unpacks to more stops there, so that it cannot fill the
/// phone's memory.
List<int> transcriptBody(List<int> output, int length) {
  final end = output.indexOf(0x0a);
  final mode = end < 0
      ? null
      : utf8.decode(output.sublist(0, end), allowMalformed: true);
  final rest = end < 0 ? const <int>[] : output.sublist(end + 1);
  final List<int> body;
  switch (mode) {
    case '${transcriptBodyHeader}plain':
      body = rest;
    case '${transcriptBodyHeader}gzip':
      body = _gunzip(rest, length);
    default:
      throw const TranscriptRangeFailed('no body header');
  }
  if (body.length != length) {
    throw TranscriptRangeFailed('read ${body.length} bytes of $length');
  }
  return body;
}

/// [data] gunzipped, or [TranscriptRangeFailed] when it does not read or
/// unpacks to more than [max] bytes: for the OpenCode reads too.
List<int> gunzipAtMost(List<int> data, int max) => _gunzip(data, max);

/// [data] gunzipped, or [TranscriptRangeFailed] when it does not read or
/// unpacks to more than [max] bytes.
List<int> _gunzip(List<int> data, int max) {
  final out = _CappedSink(max);
  try {
    final sink = gzip.decoder.startChunkedConversion(out);
    // In slices, so that a gzip that unpacks to far more stops early.
    const slice = 64 * 1024;
    for (var at = 0; at < data.length; at += slice) {
      sink.add(
        data.sublist(at, at + slice > data.length ? data.length : at + slice),
      );
    }
    sink.close();
  } on TranscriptRangeFailed {
    rethrow;
  } catch (e) {
    throw TranscriptRangeFailed('the gzip does not read: $e');
  }
  return out.bytes.takeBytes();
}

/// Keeps what a gzip unpacks to, and fails past [max] bytes.
class _CappedSink implements Sink<List<int>> {
  _CappedSink(this.max);

  final int max;
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (bytes.length + data.length > max) {
      throw TranscriptRangeFailed('the gzip unpacks to more than $max bytes');
    }
    bytes.add(data);
  }

  @override
  void close() {}
}

/// A [TranscriptRangeReader] that runs [transcriptRangeCommand] on the
/// remote host. A range can take a while over a slow link: silence for
/// [timeout] ends the read, or [readTimeout] in all, which is room for
/// 2 MiB at 64 kbit/s.
TranscriptRangeReader sshTranscriptRangeReader(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
  Duration readTimeout = const Duration(minutes: 5),
}) => (session, range) async {
  final readId = newTranscriptReadId();
  final (out, code) = await sshExecBytes(
    ssh,
    transcriptRangeCommand(session, range, readId: readId),
    timeout,
    readTimeout: readTimeout,
    maxBytes: range.to - range.from + maxShellNoise,
  );
  if (code == 65) {
    throw const TranscriptRangeFailed('no such transcript', changed: true);
  }
  if (code != 0) {
    throw TranscriptRangeFailed('the read exited ${code ?? 'without a code'}');
  }
  return _rangeBodyOffIsolate(out, range, readId);
};

/// [transcriptRangeBody] on another isolate, as [_tailBodyOffIsolate].
Future<List<int>> _rangeBodyOffIsolate(
  List<int> out,
  TranscriptRange range,
  String readId,
) => Isolate.run(() => transcriptRangeBody(out, range, readId));

/// How much a remote shell's startup files may print before the header of
/// a read, and room for gzip's own bytes.
const maxShellNoise = 64 * 1024;

/// A [TranscriptTailReader] that runs [transcriptTailCommand] on the
/// remote host, with the waits of [sshTranscriptRangeReader].
TranscriptTailReader sshTranscriptTailReader(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
  Duration readTimeout = const Duration(minutes: 5),
}) => (session) async {
  final readId = newTranscriptReadId();
  final (out, code) = await sshExecBytes(
    ssh,
    transcriptTailCommand(session, readId: readId),
    timeout,
    readTimeout: readTimeout,
    maxBytes: transcriptFirstTail + 1 + maxShellNoise,
  );
  if (code != 0) {
    throw TranscriptRangeFailed('the read exited ${code ?? 'without a code'}');
  }
  return _tailBodyOffIsolate(out, readId);
};

/// [transcriptTailBody] on another isolate: up to 256 KiB to gunzip. Top
/// level, so that the closure holds only [out], not the SSH client.
Future<TranscriptTail?> _tailBodyOffIsolate(List<int> out, String readId) =>
    Isolate.run(() => transcriptTailBody(out, readId));

/// Prints a header line as [transcriptCommand] does for a new read, of the
/// newest transcript of [session], then the bytes from where the read
/// starts to the end of the file as it was then, gzipped where the host
/// has gzip (see [transcriptBody]); [transcriptTailBody] reads them. The
/// header says 0 and no inode while the session has no transcript. Exits
/// 66 without the directory of its transcripts.
///
/// Unlike [transcriptCommand] it ends there: a gzip can only end. The
/// chat goes on with a [transcriptCommand] read from the last line. Its
/// stderr is capped on the PC ([cappedStderr]).
///
/// Throws [ArgumentError] for an id it does not take.
String transcriptTailCommand(
  TranscriptSession session, {
  required String readId,
}) {
  if (!agentSessionId.hasMatch(session.id)) {
    throw ArgumentError.value(session, 'session', 'not a session id');
  }
  _checkReadId(readId);
  const cut = transcriptFirstTail + 1;
  final inner = cappedStderr([
    ..._findTranscript(session),
    'none() { echo "$transcriptHeader$readId 0 0 -"; exit 0; }',
    '[ -n "\$f" ] || none',
    // Opened once, as transcriptCommand does. `command` keeps a failed
    // open from ending sh.
    'command exec 3< "\$f" || none',
    ..._sizeAndInode(3),
    '[ -n "\$ino" ] || none',
    'start=0',
    'if [ "\$size" -gt $cut ]; then start=\$((size - $cut)); fi',
    'echo "$transcriptHeader$readId \$size \$start \$ino"',
    ..._body(r'start', r'size - start'),
  ]).join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// What [output], the output of [transcriptTailCommand], says: null while
/// the session has no transcript. Throws [TranscriptRangeFailed] when its
/// header is missing or the bytes are not all there (see
/// [transcriptBody]).
TranscriptTail? transcriptTailBody(List<int> output, String readId) {
  final marker = transcriptMarker(readId);
  var lineStart = 0;
  while (lineStart < output.length) {
    var end = output.indexOf(0x0a, lineStart);
    if (end < 0) end = output.length;
    final at = transcriptStart(output, marker, lineStart, end);
    lineStart = end + 1;
    if (at == null) continue;
    final inode = at.inode;
    if (inode == null) return null;
    if (at.size < at.start) {
      throw const TranscriptRangeFailed('a start past the end');
    }
    // The gzip's cap comes from this header: no more than the command reads.
    if (at.size - at.start > transcriptFirstTail + 1) {
      throw const TranscriptRangeFailed('a tail longer than the first read');
    }
    return (
      size: at.size,
      start: at.start,
      inode: inode,
      bytes: transcriptBody(
        lineStart >= output.length ? const <int>[] : output.sublist(lineStart),
        at.size - at.start,
      ),
    );
  }
  throw const TranscriptRangeFailed('no transcript header');
}

/// Prints a header line ([transcriptHeader], with the size of the
/// transcript of [session] that has the inode of
/// [range], the start of [range] and that inode), then the bytes of [range]
/// when the file reaches its end, gzipped where the host has gzip (see
/// [transcriptBody]); [transcriptRangeBody] checks. The file is
/// the one a [transcriptCommand] read, even where another of the session
/// is newer now, and the bytes are those of the file checked, opened once.
/// Exits 65 without one, 66 without the directory of its transcripts. Its
/// stderr is capped on the PC ([cappedStderr]).
///
/// Throws [ArgumentError] for an id or a range it does not take.
String transcriptRangeCommand(
  TranscriptSession session,
  TranscriptRange range, {
  required String readId,
}) {
  if (!agentSessionId.hasMatch(session.id)) {
    throw ArgumentError.value(session, 'session', 'not a session id');
  }
  _checkReadId(readId);
  if (!transcriptInode.hasMatch(range.inode) ||
      range.from < 0 ||
      range.to <= range.from) {
    throw ArgumentError.value(range, 'range', 'not a transcript range');
  }
  final (:dir, :files) = _transcripts(session);
  final inner = cappedStderr([
    ...dir,
    'f=',
    'for g in $files; do',
    '  [ -r "\$g" ] || continue',
    '  i=\$(${_inodeOf('"\$g"')})',
    '  [ "\$i" = ${range.inode} ] && { f=\$g; break; }',
    'done',
    '[ -n "\$f" ] || { echo "no transcript of session ${session.id} with inode ${range.inode}" >&2; exit 65; }',
    // Opened once: an inode that matches after the open is that of fd 3,
    // whatever is renamed over the path then. `command` keeps a failed
    // open from ending sh before the exit.
    'command exec 3< "\$f" || exit 65',
    ..._sizeAndInode(3),
    'echo "$transcriptHeader$readId \$size ${range.from} \${ino:--}"',
    '[ "\$ino" = ${range.inode} ] && [ "\$size" -ge ${range.to} ] || exit 0',
    ..._body('${range.from}', '${range.to - range.from}'),
  ]).join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// The bytes of [range] in [output], the output of
/// [transcriptRangeCommand]. Throws [TranscriptRangeFailed] when its header
/// is missing, when the file is not the one of the range any more or is
/// shorter, or when the bytes are not all there (see [transcriptBody]).
List<int> transcriptRangeBody(
  List<int> output,
  TranscriptRange range,
  String readId,
) {
  final marker = transcriptMarker(readId);
  var lineStart = 0;
  while (lineStart < output.length) {
    var end = output.indexOf(0x0a, lineStart);
    if (end < 0) end = output.length;
    final at = transcriptStart(output, marker, lineStart, end);
    lineStart = end + 1;
    if (at == null) continue;
    if (at.inode != range.inode || at.size < range.to) {
      throw const TranscriptRangeFailed(
        'the transcript changed',
        changed: true,
      );
    }
    return transcriptBody(
      lineStart >= output.length ? const <int>[] : output.sublist(lineStart),
      range.to - range.from,
    );
  }
  throw const TranscriptRangeFailed('no transcript header');
}
