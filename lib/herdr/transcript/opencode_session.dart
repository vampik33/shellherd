/// The chat of an OpenCode agent. OpenCode keeps its sessions in a
/// database, which a PC may have no tool to read: the chat asks OpenCode
/// itself, over an SSH exec, for a page of the session's messages
/// (`opencode api GET /api/session/<id>/message`, the newest first;
/// checked against OpenCode 2.2.0 and 2.5.1). It asks OpenCode's background
/// service when `opencode service status` finds one running, which only
/// looks; else `--standalone` runs a private server for that one call,
/// about 0.7 s of the PC's time. A bare `opencode api` would start the
/// service, which the read leaves to the user: only a service that stops
/// between the two calls is started again.
///
/// Which session a pane shows: in herdr, herdr's OpenCode integration
/// reports it (`herdr integration install opencode`); in the Herdr app,
/// OpenCode's status reports to herdr-core name each working or blocked
/// session by its id (`status.records`), and the app keeps the last one
/// of each terminal ([openCodeSessionIn]), also across a reconnect, while
/// the same agent runs there. Both learn of a session only
/// once it runs: after `/new`, or after switching to an older session that
/// is idle, the chat shows the session before until the next prompt.
///
/// [OpenCodeStream] reads the newest page when the chat opens, then again
/// every few seconds while the agent works or is blocked, and once more
/// when it stops: OpenCode stores each part of a reply once it ends, and
/// a message read again replaces the one before. Scrolling up loads the
/// pages before. A page that shares no message with those read, or lacks
/// one that should be in its range (OpenCode's undo removes them), starts
/// the chat over from the newest page. A read on its way when the agent
/// stops, or when the chat leaves the screen (Android may freeze the app
/// then), is dropped: one started after it counts.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../../ssh/ssh_exec.dart';
import '../agent_kind.dart';
import '../api/models.dart';
import '../earlier_load.dart';
import 'opencode_transcript.dart';
import 'transcript.dart';
import 'transcript_command.dart';
import 'transcript_stream.dart';

/// OpenCode's session ids, as `opencode` makes them. Only these reach the
/// command.
final openCodeSessionId = RegExp(r'^ses_[A-Za-z0-9]{1,64}$');

/// OpenCode's page cursors are base64url.
final _cursor = RegExp(r'^[A-Za-z0-9_=-]{1,1024}$');

/// Marks the line in front of a page: OpenCode's exit code, the size of
/// what it printed, and `gzip` or `plain`. Lines before it come from the
/// remote shell's startup files.
const openCodeMarker = 'shellherd-opencode ';

/// The most of a page that is read; a larger one fails as too large, and
/// the stream asks for fewer messages.
const maxOpenCodePage = 8 * 1024 * 1024;

/// Prints [openCodeMarker]'s line, then the reply of OpenCode to a read of
/// [limit] messages of [session], the newest first, or those before
/// [cursor]: at most [maxOpenCodePage] bytes, gzipped where the host has
/// gzip. It finds `opencode` on the PATH, else in `~/.opencode/bin`, where
/// its installer puts it; without one, the exit code is 127. It runs in
/// the temporary directory, as it needs no project, without OpenCode's
/// update check, on OpenCode's background service when one runs, else on
/// a private server (see the library doc). Through `sh`, because the login
/// shell can be fish. Throws [ArgumentError] for a session, limit or cursor
/// it does not take.
String openCodeMessagesCommand(
  String session, {
  required int limit,
  String? cursor,
}) {
  if (!openCodeSessionId.hasMatch(session)) {
    throw ArgumentError.value(session, 'session', 'not an OpenCode session');
  }
  if (limit < 1 || limit > 500) {
    throw ArgumentError.value(limit, 'limit', 'not 1 to 500');
  }
  if (cursor != null && !_cursor.hasMatch(cursor)) {
    throw ArgumentError.value(cursor, 'cursor', 'not a page cursor');
  }
  final path =
      '/api/session/$session/message?limit=$limit'
      '${cursor == null ? '' : '&cursor=$cursor'}';
  final inner = [
    ...findOpenCode('${openCodeMarker}127 0 plain'),
    r'cd "${TMPDIR:-/tmp}" || exit 70',
    r'f=$(mktemp) || exit 70',
    r'g=$(mktemp) || { rm -f "$f"; exit 70; }',
    r'''trap 'rm -f "$f" "$g"' EXIT''',
    // `service status` prints the service's URL, or `stopped`.
    r'case $(OPENCODE_DISABLE_AUTOUPDATE=1 "$o" service status 2>/dev/null) in',
    '  http*) set -- ;;',
    '  *) set -- --standalone ;;',
    'esac',
    // One byte over the cap says the page is too large: no more lands in
    // the file.
    '{ OPENCODE_DISABLE_AUTOUPDATE=1 "\$o" api "\$@" GET '
        '${shQuote(path)} 2>&1; echo \$? >"\$g"; } '
        '| head -c ${maxOpenCodePage + 1} >"\$f"',
    r'c=$(cat "$g")',
    r'[ -n "$c" ] || c=70',
    r's=$(wc -c <"$f" | tr -d " ")',
    'if command -v gzip >/dev/null 2>&1; then',
    '  echo "$openCodeMarker\$c \$s gzip"',
    '  head -c $maxOpenCodePage "\$f" | gzip -c',
    'else',
    '  echo "$openCodeMarker\$c \$s plain"',
    '  head -c $maxOpenCodePage "\$f"',
    'fi',
  ].join('\n');
  return 'sh -c ${shQuote(inner)}';
}

/// Shell lines that set `o` to `opencode` on the PATH, else in
/// `~/.opencode/bin`, where its installer puts it. Without one, they print
/// [header], then why, and exit 0.
List<String> findOpenCode(String header) => [
  'o=',
  r'for c in opencode "$HOME/.opencode/bin/opencode"; do',
  r'  if command -v "$c" >/dev/null 2>&1; then o=$c; break; fi',
  'done',
  r'if [ -z "$o" ]; then',
  '  echo "$header"',
  '  echo "opencode is not on the PATH or in ~/.opencode/bin"',
  '  exit 0',
  'fi',
];

/// A read of OpenCode's messages failed: [message] says why, for the
/// user. With [tooLarge], the page was over [maxOpenCodePage].
class OpenCodeReadFailed implements Exception {
  const OpenCodeReadFailed(this.message, {this.tooLarge = false});

  final String message;
  final bool tooLarge;

  @override
  String toString() => message;
}

/// One message of a page: its id, its JSON as read, to tell a message
/// that changed, and what it shows.
typedef OpenCodeMessage = ({String id, String json, ParsedLine parsed});

/// A page of messages, the newest first, and the cursor of the page before
/// them: null where OpenCode gave none. [sent] counts the messages OpenCode
/// sent, also those left out, to tell a full page.
typedef OpenCodePage = ({
  List<OpenCodeMessage> messages,
  String? older,
  int sent,
});

/// Reads [limit] messages of [session], the newest first, or those before
/// [cursor].
typedef OpenCodeReader =
    Future<OpenCodePage> Function(
      String session, {
      required int limit,
      String? cursor,
    });

/// An [OpenCodeReader] that runs [openCodeMessagesCommand] on the remote
/// host and reads its output on another isolate. Silence for [timeout]
/// ends the read, or [readTimeout] in all.
OpenCodeReader sshOpenCodeReader(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
  Duration readTimeout = const Duration(minutes: 2),
}) => (session, {required limit, cursor}) async {
  final (out, code) = await sshExecBytes(
    ssh,
    openCodeMessagesCommand(session, limit: limit, cursor: cursor),
    timeout,
    readTimeout: readTimeout,
    maxBytes: maxOpenCodePage + maxShellNoise,
  );
  if (code != 0) {
    throw OpenCodeReadFailed('the read exited ${code ?? 'without a code'}');
  }
  return _pageOffIsolate(out);
};

/// [openCodePageOf] on another isolate: up to 8 MiB to gunzip and decode.
/// Top level, so that the closure holds only [out], not the SSH client.
Future<OpenCodePage> _pageOffIsolate(List<int> out) =>
    Isolate.run(() => openCodePageOf(out));

/// The page in [output], the output of [openCodeMessagesCommand]. Throws
/// [OpenCodeReadFailed] when OpenCode failed, with the first line it
/// printed; when the page was too large; or when the reply is no page. A
/// message that is no object with an id, or does not parse, is left out.
OpenCodePage openCodePageOf(List<int> output) {
  var at = 0;
  String? header;
  while (at < output.length) {
    var end = output.indexOf(0x0a, at);
    if (end < 0) end = output.length;
    final line = utf8.decode(output.sublist(at, end), allowMalformed: true);
    at = end + 1;
    if (line.startsWith(openCodeMarker)) {
      header = line.substring(openCodeMarker.length);
      break;
    }
  }
  final fields = header?.split(' ') ?? const <String>[];
  final code = fields.isNotEmpty ? int.tryParse(fields[0]) : null;
  final size = fields.length > 1 ? int.tryParse(fields[1]) : null;
  final mode = fields.length > 2 ? fields[2] : null;
  if (code == null || size == null || (mode != 'gzip' && mode != 'plain')) {
    throw const OpenCodeReadFailed('no reply from the read');
  }
  final rest = at >= output.length ? const <int>[] : output.sublist(at);
  final List<int> body;
  try {
    body = mode == 'gzip' ? gunzipAtMost(rest, maxOpenCodePage) : rest;
  } on TranscriptRangeFailed catch (e) {
    throw OpenCodeReadFailed('the reply does not read: ${e.why}');
  }
  // Cut short, OpenCode's exit says nothing: the cut ended it.
  if (size > maxOpenCodePage) {
    throw const OpenCodeReadFailed('the page is too large', tooLarge: true);
  }
  final text = utf8.decode(body, allowMalformed: true);
  if (code != 0) {
    final said = text
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    throw OpenCodeReadFailed(
      said.isEmpty
          ? 'opencode exited $code'
          : said.substring(0, min(said.length, 200)),
    );
  }
  final Object? json;
  try {
    json = jsonDecode(text);
  } on FormatException {
    throw const OpenCodeReadFailed('OpenCode did not reply with messages');
  }
  if (json case {'data': final List<Object?> data}) {
    final older = switch (json['cursor']) {
      {'next': final String next} when _cursor.hasMatch(next) => next,
      _ => null,
    };
    return (
      messages: [
        for (final m in data)
          if (m is Map<String, Object?>) ?_messageOf(m),
      ],
      older: older,
      sent: data.length,
    );
  }
  throw const OpenCodeReadFailed('OpenCode did not reply with messages');
}

/// The message [m] is, or null where it is none: one that does not parse
/// or encode is left out, not the page.
OpenCodeMessage? _messageOf(Map<String, Object?> m) {
  try {
    if (parseOpenCodeMessage(m) case final parsed?) {
      return (id: parsed.uuid!, json: jsonEncode(m), parsed: parsed);
    }
  } on Object catch (e) {
    debugPrint('shellherd: an OpenCode message left out: ${e.runtimeType}');
  }
  return null;
}

/// The OpenCode session of each terminal of a herdr-core, by its address,
/// with the pid of the agent it is of: what [openCodeSessionIn] gave.
typedef OpenCodeSessions = Map<String, ({int pid, String id})>;

/// The session of an OpenCode agent in the Herdr app's terminal whose
/// status records have the keys [recordKeys], given [last], the one known
/// before: OpenCode reports each working or blocked session it shows by
/// its id (its `program-status.ts`, OpenCode 2.5.1), and the session stays
/// the one shown while none runs. Of several, [last] if it is one, else
/// the newest: OpenCode's ids sort newest first.
String? openCodeSessionIn(Iterable<String> recordKeys, String? last) {
  final ids = recordKeys.where(openCodeSessionId.hasMatch).toList()..sort();
  if (ids.isEmpty) return last;
  if (last != null && ids.contains(last)) return last;
  return ids.first;
}

/// The conversation of the OpenCode session in one pane (see the library
/// doc). [running] says whether the chat is on the screen; reads run only
/// then, apart from the tries of a first read that failed, which run
/// after [retryDelay], doubled for each failure in a row, up to
/// [maxRetryDelay], so that the pane can turn to the chat once one works.
/// A read that comes back after the session or the link changed is
/// dropped.
class OpenCodeStream implements ChatFeed {
  OpenCodeStream(
    this._reader,
    this._session,
    this._status, {
    required this.changes,
    this.pollEvery = const Duration(seconds: 3),
    this.retryDelay = const Duration(seconds: 1),
    this.maxRetryDelay = const Duration(seconds: 30),
    this.pageSize = 40,
  }) {
    changes.addListener(_follow);
    _lastReader = _reader();
    _lastSession = _session();
    _lastStatus = _status();
  }

  /// The reader of the current link; null without one.
  final OpenCodeReader? Function() _reader;

  /// The OpenCode session of the pane; null while it has none.
  final TranscriptSession? Function() _session;

  /// The state of the pane's agent.
  final AgentStatus? Function() _status;

  /// When the reader, the session or the status can have changed.
  final Listenable changes;

  /// How often the chat reads while the agent works or is blocked.
  final Duration pollEvery;
  final Duration retryDelay;
  final Duration maxRetryDelay;

  /// How many messages a read asks for, at first.
  final int pageSize;

  @override
  final ValueNotifier<TranscriptView> view = ValueNotifier(
    const TranscriptView(),
  );

  @override
  final ValueNotifier<bool> live = ValueNotifier(false);

  @override
  final ValueNotifier<bool> unavailable = ValueNotifier(false);

  @override
  String? get whyUnavailable => _why;
  String? _why;

  OpenCodeReader? _lastReader;
  TranscriptSession? _lastSession;
  AgentStatus? _lastStatus;

  /// What the reads of the session made: the transcript, each message's
  /// JSON by its id, and the ids of the newest and the oldest message.
  Transcript? _transcript;
  final _json = <String, String>{};
  String? _newest;
  String? _oldest;

  /// The cursor of the page before the oldest message read; null when
  /// there is none.
  String? _older;
  var _earlier = EarlierLoad.idle;

  /// Halvings of [pageSize] after pages that were too large.
  var _shrink = 0;
  int get _limit => max(1, pageSize >> _shrink);

  /// Bumped when the session or the link changes: a read of another
  /// number is over.
  var _gen = 0;
  var _reading = false;

  /// What the chat shows may be behind: read again.
  var _dirty = false;
  var _failures = 0;

  /// The next read while the agent runs, or after one that failed.
  Timer? _next;

  /// The next try of a first read that failed.
  Timer? _heal;
  var _running = false;
  var _closed = false;

  static bool _busy(AgentStatus? s) =>
      s == AgentStatus.working || s == AgentStatus.blocked;

  @override
  set running(bool value) {
    if (value == _running) return;
    _running = value;
    if (value) {
      // It may have changed while the chat was not on the screen.
      _dirty = true;
    } else {
      // Android may freeze the app now: a deadline of a read on its way
      // would run out while frozen and count as a failure.
      _fence();
      _dirty = true;
      live.value = false;
      _show();
    }
    _tick();
  }

  @override
  bool get canRead =>
      !unavailable.value && _reader() != null && _session() != null;

  @override
  bool get canLoadEarlier => _reader() != null;

  @override
  void dispose() {
    _closed = true;
    _gen++;
    changes.removeListener(_follow);
    _next?.cancel();
    _heal?.cancel();
    view.dispose();
    live.dispose();
    unavailable.dispose();
  }

  void _follow() {
    if (_closed) return;
    final reader = _reader();
    final session = _session();
    final status = _status();
    if (session != _lastSession) {
      _lastSession = session;
      _restart();
      _transcript = null;
      _json.clear();
      _newest = _oldest = _older = null;
      _earlier = EarlierLoad.idle;
      _shrink = 0;
      // Another conversation: the old one must not stay on the screen.
      view.value = const TranscriptView();
    } else if (!identical(reader, _lastReader)) {
      _restart();
      _dirty = true;
      _show();
    }
    _lastReader = reader;
    // Once the agent stops, its last parts are stored: read them. Until
    // that read is in, the chat is not current.
    // A read on its way may have started before it stopped: drop it.
    if (_busy(_lastStatus) && !_busy(status)) {
      _fence();
      _dirty = true;
      live.value = false;
      _show();
    }
    _lastStatus = status;
    _tick();
  }

  /// Drops the reads on their way, of the newest page and of an earlier
  /// one, and the next read planned.
  void _fence() {
    _gen++;
    _reading = false;
    _next?.cancel();
    _next = null;
    if (_earlier == EarlierLoad.loading) _earlier = EarlierLoad.idle;
  }

  /// Drops the reads on their way and the failures counted.
  void _restart() {
    _fence();
    _heal?.cancel();
    _heal = null;
    _failures = 0;
    _why = null;
    live.value = false;
    unavailable.value = false;
  }

  /// Starts a read when one is due, or waits for the next.
  void _tick() {
    if (_closed || !_running || !canRead || _reading) return;
    if (_next != null) return;
    if (_transcript == null || _dirty) {
      unawaited(_read());
    } else if (_busy(_status())) {
      _next = Timer(pollEvery, () {
        _next = null;
        _dirty = true;
        _tick();
      });
    }
  }

  /// Reads the newest page. With [heal], as a try after a first read
  /// failed, also while the chat is not on the screen.
  Future<void> _read({bool heal = false}) async {
    final reader = _reader();
    final session = _session();
    if (reader == null || session == null) return;
    final gen = _gen;
    final limit = _limit;
    _reading = true;
    _dirty = false;
    try {
      final page = await reader(session.id, limit: limit);
      if (gen != _gen || _closed) return;
      _take(page, limit);
      _failures = 0;
      _why = null;
      unavailable.value = false;
      live.value = _running;
      _show();
    } catch (e) {
      if (gen != _gen || _closed) return;
      debugPrint('shellherd: cannot read OpenCode session ${session.id}: $e');
      if (e is OpenCodeReadFailed && e.tooLarge && limit > 1) {
        _shrink++;
        _dirty = true;
      } else {
        _failures++;
        _failed(e);
      }
    } finally {
      if (gen == _gen) _reading = false;
    }
    if (gen == _gen && !_closed) _tick();
  }

  /// After a read failed: a first read makes the chat [unavailable] and
  /// tries again; a later one waits and reads again. A read whose command
  /// cannot be made for the session ([ArgumentError]) fails until the
  /// session or the link changes.
  void _failed(Object e) {
    final wait = retryWait(_failures, retryDelay, maxRetryDelay);
    live.value = false;
    _dirty = true;
    if (_transcript == null || e is ArgumentError) {
      _why = '$e'.trim().split('\n').first;
      unavailable.value = true;
      _heal?.cancel();
      if (e is ArgumentError) return;
      _heal = Timer(wait, () {
        _heal = null;
        if (!_closed) unawaited(_read(heal: true));
      });
    } else {
      _next = Timer(wait, () {
        _next = null;
        _tick();
      });
    }
  }

  /// Takes the newest page, of [limit] messages at most.
  void _take(OpenCodePage page, int limit) {
    final messages = page.messages;
    final transcript = _transcript;
    if (transcript == null || !_fits(page, limit)) {
      _startOver(page, limit);
      return;
    }
    for (final m in messages.reversed) {
      if (_json[m.id] == m.json) continue;
      if (!_json.containsKey(m.id) && m.id.compareTo(_newest!) < 0) continue;
      _json[m.id] = m.json;
      transcript.putParsed(m.parsed);
      if (m.id.compareTo(_newest!) > 0) _newest = m.id;
    }
  }

  /// Whether the newest [page] goes on from what was read: it
  /// shares a message with it, or brings all that is new; and it has each
  /// message read that falls in its range.
  bool _fits(OpenCodePage page, int limit) {
    final messages = page.messages;
    final newest = _newest;
    if (newest == null || messages.isEmpty) return messages.isEmpty;
    final ids = {for (final m in messages) m.id};
    final shares = ids.any(_json.containsKey);
    if (!shares && page.sent >= limit) return false;
    final from = messages.last.id;
    return _json.keys.every((id) => id.compareTo(from) < 0 || ids.contains(id));
  }

  void _startOver(OpenCodePage page, int limit) {
    final transcript = Transcript(AgentKind.opencode);
    _json.clear();
    for (final m in page.messages.reversed) {
      _json[m.id] = m.json;
      transcript.addParsed(m.parsed);
    }
    _transcript = transcript;
    _newest = page.messages.firstOrNull?.id;
    _oldest = page.messages.lastOrNull?.id;
    _older = page.sent >= limit ? page.older : null;
    _earlier = EarlierLoad.idle;
  }

  /// Loads the page before the oldest message read, and puts it in front.
  /// [TranscriptView.earlier] says how it goes.
  @override
  Future<void> loadEarlier() async {
    final transcript = _transcript;
    final older = _older;
    final reader = _reader();
    final session = _session();
    if (_closed || transcript == null || older == null) return;
    if (reader == null || session == null) return;
    if (_earlier == EarlierLoad.loading) return;
    _earlier = EarlierLoad.loading;
    _show();
    final gen = _gen;
    final limit = _limit;
    bool current() =>
        gen == _gen && !_closed && identical(_transcript, transcript);
    try {
      final page = await reader(session.id, limit: limit, cursor: older);
      if (!current()) return;
      final oldest = _oldest;
      final earlier = [
        for (final m in page.messages.reversed)
          if (!_json.containsKey(m.id) &&
              (oldest == null || m.id.compareTo(oldest) < 0))
            m,
      ];
      for (final m in earlier) {
        _json[m.id] = m.json;
      }
      transcript.prependParsed([for (final m in earlier) m.parsed]);
      if (earlier.isNotEmpty) _oldest = earlier.first.id;
      _older = page.sent >= limit ? page.older : null;
      _earlier = EarlierLoad.idle;
    } catch (e) {
      if (!current()) return;
      debugPrint('shellherd: cannot load earlier OpenCode messages: $e');
      if (e is OpenCodeReadFailed && e.tooLarge && limit > 1) _shrink++;
      _earlier = EarlierLoad.failed;
    }
    _show();
  }

  void _show() {
    final transcript = _transcript;
    if (transcript == null) return;
    view.value = TranscriptView(
      items: transcript.items,
      startsCut: _older != null,
      keys: transcript.keys,
      earlier: _older == null ? EarlierLoad.none : _earlier,
    );
  }
}
