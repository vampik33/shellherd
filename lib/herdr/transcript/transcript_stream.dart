import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../ssh/ssh_exec.dart';
import '../../timing.dart';
import '../agent_kind.dart';
import '../api/herdr_client.dart';
import '../earlier_load.dart';
import 'chat_items.dart';
import 'transcript.dart';

/// One running read of a transcript: its output is the header line, then
/// the end of the file and each line added to it.
typedef TranscriptChannel = ExecChannel;

/// Where a read stopped: the file, by its inode, and the last whole line
/// read, from [line], where it starts, to [offset], where it ends: the
/// first byte not read, which starts a line. Both are 0 before the first
/// line of a file.
typedef TranscriptMark = ({String inode, int line, int offset});

/// Starts a read of the transcript of [session] on the remote host: at the
/// line of [from] when it is still the file there and [from] is not too
/// far behind its end, else at its end. A read that goes
/// on sends the last line read again, so that the reader can check that
/// the file still has it there.
///
/// [readId] goes in the read's header line (see [transcriptHeader]): the
/// reader takes no other line for it.
typedef TranscriptOpener = Future<TranscriptChannel> Function(
  TranscriptSession session,
  TranscriptMark? from,
  String readId,
);

/// How much of the end of a transcript a read starts with, past the line
/// the cut falls in, and how far behind the end a read can go on from where
/// the last stopped. Transcripts grow to hundreds of megabytes.
const transcriptTail = 2 * 1024 * 1024;

/// How much of the end of a transcript the tail read of a read that starts
/// over brings (one byte more, the end of the line before, whose line is
/// dropped): less than [transcriptTail],
/// so that the chat shows sooner on a slow link. A chat too short to
/// fill the screen loads earlier messages by itself, as its earlier row
/// shows.
const transcriptFirstTail = 256 * 1024;

/// How many bytes of a tail read's lines are parsed before the UI gets a
/// turn.
const _tailSlice = 64 * 1024;

/// The first line of a read: the marker, the read's id, the size of the
/// file, the offset the read starts at, and the file's inode, `-` while
/// there is no file. Lines before it come from the remote shell's startup
/// files; the id, new for each read ([newTranscriptReadId]), keeps one
/// that prints a header line of its own from passing for the read's.
const transcriptHeader = 'shellherd-transcript ';

/// The ids of reads that a command takes: digits, so they need no quoting.
final transcriptReadId = RegExp(r'^[0-9]{1,20}$');

/// What the header line of the read [readId] starts with, in bytes: it is
/// all ASCII. A reader makes it once, for each line it looks at.
List<int> transcriptMarker(String readId) =>
    ascii.encode('$transcriptHeader$readId ');

final _secureRandom = Random.secure();

/// A new read's id: 18 random digits, which a startup file cannot guess.
String newTranscriptReadId() => [
  for (var i = 0; i < 3; i++)
    _secureRandom.nextInt(1000000).toString().padLeft(6, '0'),
].join();

/// What a header line says; null for any other line. [inode] is null while
/// there is no file.
typedef TranscriptStart = ({int size, int start, String? inode});

/// The inodes that a mark takes: the command gets them back.
final transcriptInode = RegExp(r'^[0-9]{1,20}$');

final _spaces = RegExp(r'\s+');

/// The most bytes after the marker and id in a header line: three numbers
/// of at most 20 digits and the spaces between them, with room to spare.
const maxHeaderFields = 64;

/// What the header that starts with [marker] ([transcriptMarker]) says, in
/// the bytes of [line] from [from] to [to]; null for any other line, also
/// a header of another read. A startup file can print text without a newline: it
/// then stands before the marker.
///
/// The output is untrusted, and a line before the header can be megabytes.
/// So the first marker is found in the bytes, and a line with more than
/// [maxHeaderFields] bytes after it is no header; only those bytes are
/// decoded. A line that is not a header is skipped, so a later one still
/// counts, but not for a marker of its own further on: startup text that
/// prints one cannot pass for the header that way.
TranscriptStart? transcriptStart(
  List<int> line,
  List<int> marker, [
  int from = 0,
  int? to,
]) {
  final end = to ?? line.length;
  final at = _indexOfBytes(line, marker, from, end);
  if (at < 0 || end - at - marker.length > maxHeaderFields) return null;
  final words = utf8
      .decode(line.sublist(at + marker.length, end), allowMalformed: true)
      .trim()
      .split(_spaces);
  if (words.length != 3) return null;
  final size = int.tryParse(words[0]);
  final start = int.tryParse(words[1]);
  if (size == null || start == null || start < 0) return null;
  final inode = words[2];
  return (
    size: size,
    start: start,
    inode: transcriptInode.hasMatch(inode) ? inode : null,
  );
}

/// Where [needle] first starts in [bytes] from [from] to [to], or -1.
/// Nothing past [to] is read: the body parsers call this once per line of
/// the whole output, so a search to its end would make many short lines
/// quadratic.
int _indexOfBytes(List<int> bytes, List<int> needle, int from, int to) {
  final last = to - needle.length;
  for (var at = from; at <= last; at++) {
    if (bytes[at] != needle[0]) continue;
    var i = 1;
    while (i < needle.length && bytes[at + i] == needle[i]) {
      i++;
    }
    if (i == needle.length) return at;
  }
  return -1;
}

/// The wait before the next read after [failures] reads in a row that
/// brought nothing new: [first], doubled for each failure after the
/// first, up to [most].
Duration retryWait(int failures, Duration first, Duration most) {
  if (failures <= 1) return first;
  final wait = first * (1 << min(failures - 1, 20));
  return wait > most ? most : wait;
}

/// The longest transcript line that is kept, in bytes, without its
/// newline. A longer one, such as a record with a large inline image, is
/// dropped: the phone would hold it several times over.
const maxTranscriptLine = 8 * 1024 * 1024;

/// Transcript lines of at least this many bytes are parsed on another
/// isolate: a record can be megabytes, and its parse would stall the UI.
/// The others, most lines, are parsed in place, which costs less than an
/// isolate.
const offIsolateLine = 256 * 1024;

/// Runs [parse], a parse of transcript lines, by default on another
/// isolate (see [offIsolateLine]).
typedef TranscriptParseRunner = Future<List<ParsedLine?>> Function(
  List<ParsedLine?> Function() parse,
);

Future<List<ParsedLine?>> _onIsolate(List<ParsedLine?> Function() parse) =>
    Isolate.run(parse);

/// The parse of [lines] of [kind]'s transcript, by a closure that holds
/// only its input: one made in the stream would hold the stream, which no
/// isolate message can carry.
List<ParsedLine?> Function() _parseLines(
  AgentKind kind,
  List<List<int>> lines,
) => () {
  final parse = transcriptParser(kind);
  return [for (final l in lines) parse(utf8.decode(l, allowMalformed: true))];
};

/// A line that [ByteLines] split off: its bytes without the newline, null
/// for a line that was dropped, and how many bytes it took with the
/// newline.
typedef ByteLine = ({List<int>? bytes, int size});

/// Splits bytes into lines at each newline, keeping a line's bytes until it
/// ends, so that a reader knows how many bytes each line took. A line
/// longer than [maxLine] is dropped through its newline.
class ByteLines {
  ByteLines({this.maxLine = maxTranscriptLine});

  final int maxLine;

  /// One byte per byte; a list of ints would take eight.
  final _partial = BytesBuilder(copy: false);

  /// The bytes so far of a line being dropped; null while none is.
  int? _dropped;

  /// The bytes of the line that has not ended yet, kept or dropped.
  int get pending => _dropped ?? _partial.length;

  /// The lines that [chunk] completes.
  List<ByteLine> add(List<int> chunk) {
    final lines = <ByteLine>[];
    var from = 0;
    for (var i = 0; i < chunk.length; i++) {
      if (chunk[i] != 0x0a) continue;
      _take(chunk, from, i);
      lines.add(
        _dropped == null
            ? (size: _partial.length + 1, bytes: _partial.takeBytes())
            : (bytes: null, size: _dropped! + 1),
      );
      _partial.clear();
      _dropped = null;
      from = i + 1;
    }
    _take(chunk, from, chunk.length);
    return lines;
  }

  void _take(List<int> chunk, int from, int to) {
    final dropped = _dropped;
    if (dropped != null) {
      _dropped = dropped + to - from;
    } else if (_partial.length + to - from > maxLine) {
      _dropped = _partial.length + to - from;
      _partial.clear();
    } else {
      if (to > from) _partial.add(chunk.sublist(from, to));
    }
  }
}

/// The bytes of a transcript from [from] to [to], in the file with
/// [inode].
typedef TranscriptRange = ({String inode, int from, int to});

/// Reads the bytes [TranscriptRange.from] to [TranscriptRange.to] of the
/// transcript of [session] on the remote host. Throws
/// when the file is not the one with the range's inode any more, or is
/// shorter than its end.
typedef TranscriptRangeReader = Future<List<int>> Function(
  TranscriptSession session,
  TranscriptRange range,
);

/// The end of a transcript, as a new read starts with it: the file's size
/// and inode, and its bytes from [start] to [size]. Past the start of the
/// file, [start] falls inside a line, which the reader drops.
typedef TranscriptTail = ({int size, int start, String inode, List<int> bytes});

/// Reads the end of the newest transcript of [session] on the remote host
/// in one go, smaller on the wire than a [TranscriptOpener]'s read; null
/// while the session has none. Throws when the read fails.
typedef TranscriptTailReader = Future<TranscriptTail?> Function(
  TranscriptSession session,
);

/// A range read did not bring the bytes asked for.
class TranscriptRangeFailed implements Exception {
  const TranscriptRangeFailed(this.why, {this.changed = false});
  final String why;

  /// The file is not the one with the range's inode any more, or is
  /// shorter than its end: a new read must start over.
  final bool changed;

  @override
  String toString() => 'TranscriptRangeFailed: $why';
}

/// How much more than the first read the chat loads
/// when the user scrolls up: the phone keeps all of it. No load starts
/// once this much came; the last one can bring more, up to [transcriptTail]
/// or the line it ends in.
const maxEarlierBytes = 18 * 1024 * 1024;

/// What a read of the bytes before the part of a transcript held gave.
typedef EarlierLines = ({
  /// The whole lines, oldest first, without their newlines.
  List<List<int>> lines,

  /// Where the part held starts now.
  int start,

  /// [start] lies inside a line that is too long to keep; the bytes
  /// before it up to that line's start are dropped.
  bool inLine,
});

/// The lines of [bytes], the bytes of a transcript from [readFrom] to
/// where the part held starts. That is the start of a line, or with
/// [inLine] a place in a line longer than [maxLine], which is dropped.
///
/// Past the start of the file, the bytes start one byte before the first
/// line they may hold: the line they start in is cut, and dropped. Lines
/// longer than [maxLine] are dropped, as [ByteLines] does.
///
/// Null when [bytes] lie inside one line that may be short enough to keep:
/// a read of more must find its start.
EarlierLines? earlierLines(
  List<int> bytes, {
  required int readFrom,
  required bool inLine,
  int maxLine = maxTranscriptLine,
}) {
  // Without [inLine], the bytes end with the newline of the line before
  // the part held.
  if (bytes.isEmpty || (!inLine && bytes.last != 0x0a)) {
    throw ArgumentError.value(bytes, 'bytes', 'do not end a line');
  }
  final newlines = [
    for (var i = 0; i < bytes.length; i++)
      if (bytes[i] == 0x0a) i,
  ];
  if (newlines.isEmpty) {
    // All of it lies inside the line being dropped.
    if (readFrom == 0) return (lines: const [], start: 0, inLine: false);
    if (!inLine && bytes.length - 1 <= maxLine) return null;
    return (lines: const [], start: readFrom + 1, inLine: true);
  }
  if (readFrom > 0 && !inLine && newlines.length == 1) {
    // One line, up to the part held: its start is further back.
    if (bytes.length - 1 <= maxLine) return null;
    return (lines: const [], start: readFrom + 1, inLine: true);
  }
  final lines = <List<int>>[];
  var lineStart = 0;
  for (final end in newlines) {
    if (lineStart > 0 || readFrom == 0) {
      if (end - lineStart <= maxLine) lines.add(bytes.sublist(lineStart, end));
    }
    lineStart = end + 1;
  }
  // Past the start of the file, the first line was cut: the part held
  // starts after it.
  return (
    lines: lines,
    start: readFrom == 0 ? 0 : readFrom + newlines.first + 1,
    inLine: false,
  );
}

/// Reads the lines before [start] with [read], [chunk] bytes at first and
/// twice as many while they lie inside one line that may be short enough
/// to keep. [read] gets the range of bytes to read, from and to; each read
/// after the first gets only the bytes before the last.
Future<EarlierLines> readEarlier(
  Future<List<int>> Function(int from, int to) read, {
  required int start,
  required bool inLine,
  int chunk = transcriptTail,
  int maxLine = maxTranscriptLine,
}) async {
  if (start <= 0) throw ArgumentError.value(start, 'start', 'nothing before');
  var size = chunk;
  var readFrom = start;
  var bytes = const <int>[];
  while (true) {
    final from = max(0, start - size);
    // One byte before, to know whether a line starts at [from].
    final before = from == 0 ? 0 : from - 1;
    final more = await read(before, readFrom);
    if (more.length != readFrom - before) {
      throw StateError('read ${more.length} bytes of ${readFrom - before}');
    }
    bytes =
        (BytesBuilder(copy: false)
              ..add(more)
              ..add(bytes))
            .takeBytes();
    readFrom = before;
    final found = earlierLines(
      bytes,
      readFrom: readFrom,
      inLine: inLine,
      maxLine: maxLine,
    );
    if (found != null) return found;
    size = min(size * 2, maxLine + 1);
  }
}

/// What the pane screen reads a chat from: [TranscriptStream] for Claude
/// Code's and Codex's files, OpenCodeStream for OpenCode's server.
abstract interface class ChatFeed {
  ValueListenable<TranscriptView> get view;

  /// True while [view] shows the conversation as it is now.
  ValueListenable<bool> get live;

  /// True after a read of the current link and session failed: the pane
  /// shows its text then.
  ValueListenable<bool> get unavailable;

  /// Why, while [unavailable]: one line, for the user.
  String? get whyUnavailable;

  /// Whether reads should run: while the chat is on the screen.
  set running(bool value);

  /// Whether a read can start now.
  bool get canRead;

  /// Whether [loadEarlier] can load anything over the current link.
  bool get canLoadEarlier;

  /// Loads the messages before those [view] shows.
  Future<void> loadEarlier();

  void dispose();
}

/// What the app knows of a transcript.
class TranscriptView {
  const TranscriptView({
    this.items,
    this.startsCut = false,
    this.keys,
    this.earlier = EarlierLoad.idle,
  });

  /// Oldest first; null until a read started.
  final List<ChatItem>? items;

  /// The read began after the start of the file: older messages are not
  /// shown.
  final bool startsCut;

  /// A key for each of [items] that stays with it while earlier ones load
  /// (see [Transcript.keys]); null with [items].
  final List<Object>? keys;

  /// How loading the messages before [items] goes.
  final EarlierLoad earlier;
}

/// The conversation of the agent session (Claude Code or Codex) in one
/// pane, read from its transcript: the last [transcriptFirstTail] bytes
/// first from a tail read where the link has one, else the last
/// [transcriptTail] bytes with the rest, then each record as the agent
/// adds it. A new read of the same session, after a new link or
/// while the chat was hidden, goes on where the last one stopped. When the
/// line it starts with is not the last line read, the file changed under
/// it: it ends, and the next read starts over.
///
/// A new opener (a new link) or a new session (after `/clear`) starts a
/// new read. When a read fails before its header, for example because the
/// open timed out or the agent has no directory of transcripts before its
/// first one, [unavailable] turns true: the pane shows its text then. It
/// is tried again, whether the chat runs or not, after [retryDelay],
/// doubled for each failure in a row, up to [maxRetryDelay], and
/// [unavailable] turns false once a try has its header. Only a read whose
/// command cannot be made for the session stays failed until the next
/// link or session. A read that ends after its header, because the link
/// stalled, starts again after the same waits, counted in reads in a row
/// that brought nothing new.
class TranscriptStream implements ChatFeed {
  TranscriptStream(
    this._opener,
    this._session, {
    required this.changes,
    this._ranges,
    this._tails,
    this.openTimeout = const Duration(seconds: 15),
    this.retryDelay = const Duration(seconds: 1),
    this.maxRetryDelay = const Duration(seconds: 30),
    this._parseRunner = _onIsolate,
  }) {
    changes.addListener(_follow);
    _lastOpener = _opener();
    _lastSession = _session();
  }

  /// The opener of the current link; null without one.
  final TranscriptOpener? Function() _opener;

  /// The session of the pane whose transcript the chat reads; null while
  /// it has none.
  final TranscriptSession? Function() _session;

  /// The range reads of the current link, for [loadEarlier]; null without
  /// a link, or where it has none.
  final TranscriptRangeReader? Function()? _ranges;

  /// The tail reads of the current link, for a read that starts over: it
  /// takes the end of the file from one, then follows the file from its
  /// last line. Null without a link, or where it has none: the read then
  /// takes the end of the file with the rest.
  final TranscriptTailReader? Function()? _tails;

  /// When the opener or the session can have changed.
  final Listenable changes;

  /// The longest wait for a read to start and send its header.
  final Duration openTimeout;

  final Duration retryDelay;
  final Duration maxRetryDelay;

  /// Parses the lines of [offIsolateLine] bytes or more, and the earlier
  /// lines that [loadEarlier] reads.
  final TranscriptParseRunner _parseRunner;

  @override
  final ValueNotifier<TranscriptView> view = ValueNotifier(
    const TranscriptView(),
  );

  /// True while a read runs and [view] shows all that the file had when it
  /// started, and each line added since: the chat is current.
  @override
  final ValueNotifier<bool> live = ValueNotifier(false);

  /// True after a read of the current link and session failed before its
  /// header.
  @override
  final ValueNotifier<bool> unavailable = ValueNotifier(false);

  /// Why the read failed, while [unavailable]: the first line of the
  /// error, for the user.
  @override
  String? get whyUnavailable => _why;
  String? _why;

  TranscriptOpener? _lastOpener;
  TranscriptSession? _lastSession;

  /// What the reads of the session made so far.
  _Kept? _kept;

  /// Reads in a row that ended without bringing anything new.
  var _failures = 0;

  /// Bumped when a read must stop; a run that sees another number is over.
  var _run = 0;

  /// Bumped when the link changes; a [loadEarlier] that sees another number
  /// is over.
  var _link = 0;
  var _reading = false;
  TranscriptChannel? _channel;
  Timer? _retry;

  /// The next try of a read that failed before its header: it runs while
  /// the chat does not, as the pane screen stops it while [unavailable].
  Timer? _heal;

  /// Shows the records that came in one turn of the event loop at once.
  Timer? _publish;
  var _running = false;
  var _closed = false;

  /// Whether a read should run: while the chat is on the screen.
  @override
  set running(bool value) {
    if (value == _running) return;
    _running = value;
    if (value) {
      _start();
    } else if (!unavailable.value) {
      // While [unavailable], the only read is a try, which runs whether
      // the chat does or not, and ends at its header: see [_heal].
      _stop();
    }
  }

  /// Whether a read can start: the link has an opener, the pane a
  /// session, and the read is not [unavailable].
  @override
  bool get canRead =>
      !unavailable.value && _opener() != null && _session() != null;

  /// The link reads ranges of transcripts.
  @override
  bool get canLoadEarlier => _ranges?.call() != null;

  @override
  void dispose() {
    _closed = true;
    changes.removeListener(_follow);
    _heal?.cancel();
    _stop();
    view.dispose();
    unavailable.dispose();
    live.dispose();
  }

  /// Loads the lines before those [view] shows, [transcriptTail] bytes at a
  /// time, and puts their items in front, while the read [startsCut] and
  /// less than [maxEarlierBytes] more came so far. [TranscriptView.earlier]
  /// says how it goes. Does nothing while a load runs, or before a read
  /// showed what it started with.
  ///
  /// A load that ends after the session or the link changed, or after a
  /// read started over, is dropped. A new link can load at once: the load
  /// of the last one may never end, and would put its lines in front again
  /// after the new link's.
  @override
  Future<void> loadEarlier() async {
    final kept = _kept;
    final ranges = _ranges?.call();
    final session = _session();
    if (_closed || kept == null || !kept.shown || ranges == null) return;
    final inode = kept.inode;
    final start = kept.start;
    if (session == null || inode == null || start == null || start == 0) {
      return;
    }
    if (kept.earlier == EarlierLoad.loading) return;
    if (kept.earlierBytes >= maxEarlierBytes) {
      kept.earlier = EarlierLoad.capped;
      _show(kept);
      return;
    }
    kept.earlier = EarlierLoad.loading;
    _show(kept);
    final link = _link;
    bool current() => !_closed && identical(_kept, kept) && link == _link;
    try {
      final found = await readEarlier(
        (from, to) => ranges(session, (inode: inode, from: from, to: to)),
        start: start,
        inLine: kept.inLine,
      );
      if (!current()) return;
      final parsed = found.lines.isEmpty
          ? const <ParsedLine?>[]
          : await _parseRunner(_parseLines(session.kind, found.lines));
      if (!current()) return;
      kept.transcript.prependParsed(parsed);
      kept.earlierBytes += start - found.start;
      kept.start = found.start;
      kept.inLine = found.inLine;
      kept.cut = found.start > 0;
      kept.earlier = kept.cut && kept.earlierBytes >= maxEarlierBytes
          ? EarlierLoad.capped
          : EarlierLoad.idle;
    } catch (e) {
      if (!current()) return;
      debugPrint('shellherd: cannot load earlier messages of $session: $e');
      if (e is TranscriptRangeFailed && e.changed) {
        // The read holds a file that is not there any more: a new one
        // starts from its end.
        _kept = null;
        _stop();
        _start();
        return;
      }
      kept.earlier = EarlierLoad.failed;
    }
    if (!kept.cut || kept.earlier == EarlierLoad.capped) {
      // Nothing more goes in front.
      kept.transcript.dropRecords();
    }
    _show(kept);
  }

  /// Shows what [kept] holds.
  void _show(_Kept kept) {
    kept.shown = true;
    view.value = TranscriptView(
      items: kept.transcript.items,
      startsCut: kept.cut,
      keys: kept.transcript.keys,
      earlier:
          kept.start == null || kept.inode == null || _ranges?.call() == null
          ? EarlierLoad.none
          : kept.earlier,
    );
  }

  void _follow() {
    if (_closed) return;
    final opener = _opener();
    final session = _session();
    if (session != _lastSession) {
      _lastSession = session;
      // Another conversation: the old one must not stay on the screen.
      view.value = const TranscriptView();
      _reset();
      _kept = null;
    } else if (opener != _lastOpener) {
      _reset();
      _link++;
      if (_kept case final kept? when kept.earlier == EarlierLoad.loading) {
        kept.earlier = EarlierLoad.idle;
        _show(kept);
      }
    }
    _lastOpener = opener;
    _start();
  }

  void _reset() {
    // Stopped first: clearing [unavailable] can start a read at once.
    _stop();
    _noTails = null;
    _heal?.cancel();
    _heal = null;
    _why = null;
    _failures = 0;
    unavailable.value = false;
  }

  void _stop() {
    _run++;
    _retry?.cancel();
    _retry = null;
    _publish?.cancel();
    _publish = null;
    _release();
  }

  void _release() {
    _channel?.close();
    _channel = null;
    _reading = false;
    live.value = false;
  }

  void _start() {
    if (!_running || _closed || !canRead) return;
    if (_reading || _retry != null) return;
    _reading = true;
    unawaited(_read(_opener()!, _session()!, ++_run));
  }

  /// The end of the transcript of [session] from a tail read; null where
  /// the link has none, the session has no file yet, or the read failed:
  /// the read then takes the end of the file with the rest.
  ///
  /// A read that stops and starts again while one is on its way, as when
  /// the chat is hidden and shown, waits for that one: a tail read cannot
  /// be stopped, and a second would share the link with it.
  Future<TranscriptTail?> _readTail(TranscriptSession session) {
    final tails = _tails?.call();
    if (tails == null || _noTails == session) return Future.value();
    if (_tailOnItsWay case (:final reader, session: final asked, :final tail)
        when identical(reader, tails) && asked == session) {
      return tail;
    }
    final tail = () async {
      try {
        return await tails(session);
      } catch (e) {
        debugPrint(
          'shellherd: cannot read the end of the transcript of $session: $e',
        );
        return null;
      }
    }();
    _tailOnItsWay = (reader: tails, session: session, tail: tail);
    // Callbacks of a future run after it completes, never at once.
    unawaited(
      tail.whenComplete(() {
        if (identical(_tailOnItsWay?.tail, tail)) _tailOnItsWay = null;
      }),
    );
    return tail;
  }

  /// The session of a tail read that brought no line to go on from (no
  /// file yet, a failure, a last record longer than the tail): its reads
  /// take the end with the rest until the session or the link changes, or
  /// a read that waited for the file gets a line of it, so that a retry
  /// costs one exec, not two.
  TranscriptSession? _noTails;

  /// The tail read on its way, see [_readTail].
  ({
    TranscriptTailReader reader,
    TranscriptSession session,
    Future<TranscriptTail?> tail,
  })?
  _tailOnItsWay;

  /// Tries the read again after it failed before its header, though it
  /// does not run: see [_heal].
  void _tryAgain() {
    _heal = null;
    final opener = _opener();
    final session = _session();
    if (_closed || _reading || opener == null || session == null) return;
    _reading = true;
    unawaited(_read(opener, session, ++_run));
  }

  Future<void> _read(
    TranscriptOpener opener,
    TranscriptSession session,
    int run,
  ) async {
    bool current() => run == _run && !_closed;
    var kept = _kept;
    var from = kept?.mark;
    late Transcript transcript;
    var header = false;
    // The first line of a read that starts past the start of the file and
    // not where the last one stopped is the end of a cut record.
    var dropFirst = false;
    // The first line of a read that goes on must be the last line read;
    // when it is not, the file changed under the mark.
    var check = false;
    var changed = false;
    var start = 0;
    String? inode;
    // The bytes of the file that the read starts with, and how many of
    // them came: the chat shows once all did, so that a new read does not
    // show half of what the last one showed.
    var initial = 0;
    var received = 0;
    Object? failure;
    Timer? firstLine;
    final watch = Stopwatch()..start();
    var backlogLogged = false;
    void publish() {
      _publish = null;
      _show(kept!);
      // After the read ended, what it brought shows, but nothing follows.
      live.value = current() && _channel != null;
    }

    /// Starts a new transcript of the file with [inode], read from [start].
    void begin() {
      // The command starts a cut one byte early, so that the
      // first line, dropped, ends where a whole record starts.
      dropFirst = start > 0;
      // Only a cut read can get earlier lines in front.
      transcript = Transcript(session.kind, keepRecords: dropFirst);
      final k = kept = _kept = _Kept(transcript, cut: dropFirst, inode: inode);
      // A cut read holds from the end of its first line.
      if (!dropFirst) k.start = start;
      if (!dropFirst && inode != null) {
        k.mark = (inode: inode, line: start, offset: start);
      }
    }

    /// Takes a line of the file that took [length] bytes, and with [add]
    /// adds it to the chat; [bytes] is null for one that was dropped. False
    /// once the read is over.
    Future<bool> take(List<int>? bytes, int length, {bool add = true}) async {
      if (add && bytes != null && (received > 0 || !dropFirst)) {
        if (bytes.length < offIsolateLine) {
          transcript.add(utf8.decode(bytes, allowMalformed: true));
        } else {
          // Awaited here, which pauses the read: no later line
          // overtakes it.
          final [parsed] = await _parseRunner(
            _parseLines(session.kind, [bytes]),
          );
          if (!current()) return false;
          transcript.addParsed(parsed);
        }
      }
      final lineStart = start + received;
      received += length;
      if (dropFirst && lineStart == start) kept!.start = start + received;
      // Only whole lines count: the next read starts a line. A dropped
      // line cannot be checked: the next one sets the mark again.
      if (inode != null) {
        kept!
          ..mark = bytes == null
              ? null
              : (inode: inode, line: lineStart, offset: start + received)
          ..line = bytes ?? const [];
      } else if (bytes != null && _noTails == session) {
        // The read waited for the file, which is there now: a read that
        // starts over can take its end from a tail read again.
        _noTails = null;
      }
      // Awaiting this lets other work run: a stop, too.
      return current();
    }

    try {
      // A read that waited for the file showed all of it, with no mark to go
      // on from: the next reads it all again, where a tail read would cut
      // what the chat shows.
      if (from == null && (kept == null || kept?.inode != null)) {
        // A read that starts over takes the end of the file from a tail
        // read, smaller on the wire, and then goes on from its last line.
        final tail = await _readTail(session);
        if (!current()) return;
        if (tail == null && _tails?.call() != null) _noTails = session;
        if (tail != null) {
          start = tail.start;
          inode = tail.inode;
          begin();
          var sinceYield = 0;
          for (final (:bytes, size: length) in ByteLines().add(tail.bytes)) {
            if (!await take(bytes, length)) return;
            // Megabytes of lines at once: the UI gets its frames between
            // slices of them, as between the chunks of a read.
            if ((sinceYield += length) >= _tailSlice) {
              sinceYield = 0;
              await Future<void>.delayed(Duration.zero);
              if (!current()) return;
            }
          }
          logTiming('transcript tail (${tail.size - tail.start} bytes)', watch);
          publish();
          // Without a whole line read, the read starts over with the rest.
          from = kept!.mark;
          if (from == null) _noTails = session;
          received = 0;
        }
      }
      final readId = newTranscriptReadId();
      final marker = transcriptMarker(readId);
      final channel = await openWithin(
        opener(session, from, readId),
        openTimeout,
        (late) => late.close(),
        'transcript read',
      );
      if (!current()) {
        channel.close();
        return;
      }
      _channel = channel;
      firstLine = Timer(openTimeout, () {
        if (!header) channel.close();
      });
      final splitter = ByteLines();
      read:
      await for (final chunk in channel.output) {
        if (!current()) return;
        for (final (:bytes, size: length) in splitter.add(chunk)) {
          if (!header) {
            if (bytes == null) continue;
            final at = transcriptStart(bytes, marker);
            if (at == null) continue;
            header = true;
            logTiming('transcript header', watch);
            if (unavailable.value) {
              // A try after a failure: the read works again. The pane
              // screen runs the chat now, if it shows it.
              _why = null;
              _failures = 0;
              unavailable.value = false;
              if (!current()) return;
              if (!_running) {
                _stop();
                return;
              }
            }
            start = at.start;
            inode = at.inode;
            initial = at.size - start;
            final mark = from;
            if (mark != null && inode == mark.inode && start == mark.line) {
              transcript = kept!.transcript;
              // It goes on from a whole line: nothing of it is dropped,
              // and where the chat starts stays where it was.
              dropFirst = false;
              check = mark.line < mark.offset;
            } else {
              begin();
            }
            continue;
          }
          if (check) {
            check = false;
            if (bytes == null || !listEquals(bytes, kept!.line)) {
              changed = true;
              break read;
            }
            // Already in the transcript.
            if (!await take(bytes, length, add: false)) return;
          } else if (!await take(bytes, length)) {
            return;
          }
        }
        // The last record of the file may not have ended yet: its bytes
        // count, so that the records before it show.
        if (header && !check && received + splitter.pending >= initial) {
          if (!backlogLogged) {
            backlogLogged = true;
            logTiming('transcript backlog ($initial bytes)', watch);
          }
          _publish ??= Timer(Duration.zero, publish);
        }
      }
    } catch (e) {
      failure = e;
    } finally {
      firstLine?.cancel();
      if (run == _run) _release();
    }
    if (!current()) return;
    // What came and is not shown yet; or the read ended early: what came.
    final unshown = _publish != null;
    _publish?.cancel();
    _publish = null;
    if (changed) {
      // What the reads made is not the file any more: the next read
      // starts over.
      _kept = null;
    } else if (unshown ||
        (header && received < initial && view.value.items == null)) {
      publish();
    }
    if (!header) {
      final why = '${failure ?? 'no transcript header'}';
      debugPrint('shellherd: no transcript for session $session: $why');
      _why = why.trim().split('\n').first;
      unavailable.value = true;
      // Only a command that cannot be made for the session fails for
      // good; anything else, a link too slow or a transcript directory
      // not made yet, can heal.
      if (failure is! ArgumentError) {
        _failures++;
        _heal?.cancel();
        _heal = Timer(
          retryWait(_failures, retryDelay, maxRetryDelay),
          _tryAgain,
        );
      }
      return;
    }
    _failures = received > initial ? 0 : _failures + 1;
    _retry = Timer(retryWait(_failures, retryDelay, maxRetryDelay), () {
      _retry = null;
      _start();
    });
  }
}

/// What the reads of a session made so far, for the next read to go on
/// with.
class _Kept {
  _Kept(this.transcript, {required this.cut, required this.inode});

  final Transcript transcript;

  /// The transcript starts after the start of the file.
  bool cut;

  /// The file read; null while there was none.
  final String? inode;

  /// Where the first line of [transcript] starts in the file; null until
  /// the read found it.
  int? start;

  /// [start] lies inside a line too long to keep: see [EarlierLines].
  bool inLine = false;

  /// The bytes [loadEarlier] put in front so far.
  int earlierBytes = 0;

  EarlierLoad earlier = EarlierLoad.idle;

  /// The view showed it: what the read started with all came.
  bool shown = false;

  /// Where the last read stopped; null while a read cannot go on from it.
  /// While it is set, [transcript] holds exactly the lines before its
  /// offset, and [line] the bytes of its line, without the newline.
  TranscriptMark? mark;
  List<int> line = const [];
}
