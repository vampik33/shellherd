/// The chat reads Claude Code's transcript, or Codex's rollout
/// (`$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*-<id>.jsonl`, or after a rewind
/// the newest `rollout-*-<id>_*.jsonl`), over an SSH exec (`transcriptCommand`
/// in transcript_command.dart); this file is the shared reader, with a line
/// parser per agent. herdr's Codex hook reports only the session id. herdr
/// keeps only the session id its Claude hook reports, not the path; it replaces
/// the id only for a SessionStart of `clear` or `resume`, and sends no event
/// for it, so a new session shows at the next snapshot refresh (15 s). Claude
/// Code writes the transcript with the first message, so the read waits for it;
/// until then the pane shows its text. A read starts with the last 256 KiB, in
/// one exec that ends (`transcriptTailCommand`), then follows the file from the
/// last line of those in another (`transcriptCommand`), which can go on from up
/// to 2 MiB behind the end. Scrolling up, or a chat too short to fill the
/// screen, loads the 2 MiB before (`transcriptRangeCommand`; more reads only
/// to find the start of a longer line), until about 18 MiB more have come.
/// Both come gzipped where the PC has gzip (JSONL shrinks to a fifth or
/// less): the app sees no SSH compression.
///
/// OpenCode keeps its sessions in a database, not a file: its chat reads
/// them through OpenCode's own API instead (opencode_session.dart), one
/// message a record ([parseOpenCodeLine]), and a message read again
/// replaces the one before ([Transcript.putParsed]).
library;

import 'dart:convert';

import '../agent_kind.dart';
import 'chat_items.dart';
import 'claude_transcript.dart';
import 'codex_transcript.dart';
import 'opencode_transcript.dart';

/// What one line of a transcript says: a key that marks the record as seen
/// (a line read again with it adds nothing), and what it adds to the chat,
/// in order. Null for a line that is no record the parser reads.
typedef ParsedLine = ({String? uuid, List<TranscriptEvent> events});

/// Reads one line of an agent's transcript.
typedef TranscriptParser = ParsedLine? Function(String line);

/// The parser of [kind]'s transcript lines.
TranscriptParser transcriptParser(AgentKind kind) => switch (kind) {
  AgentKind.claude => parseClaudeLine,
  AgentKind.codex => parseCodexLine,
  AgentKind.opencode => parseOpenCodeLine,
};

/// Turns the lines of an agent's transcript (JSONL, one record a line) into
/// [ChatItem]s, one line at a time, with the parser of its agent
/// ([parseClaudeLine], [parseCodexLine]).
///
/// A record seen twice (by its key) is dropped. Each tool call becomes one
/// item, which a later result of the call fills in.
///
/// It keeps what each record says, so that [prepend] can put earlier lines
/// in front. Each item has a key ([keys]) that stays with it as earlier
/// lines go in front: a tool call's id, or the record's key (a number for
/// a record without one) and where the item stands in it.
class Transcript {
  /// Keeps what each line read says for [prepend] with [keepRecords],
  /// until [dropRecords].
  Transcript(AgentKind kind, {bool keepRecords = true})
    : this._withParser(transcriptParser(kind), keepRecords: keepRecords);

  Transcript._withParser(this._parse, {bool keepRecords = true})
    : _records = keepRecords ? [] : null,
      _id = _transcripts++;

  /// The items of lines in front of those of [_id], on their own.
  Transcript._front(this._parse, this._id) : _records = null;

  final TranscriptParser _parse;

  /// What each line read said, oldest first; null once nothing goes in
  /// front.
  List<_Record>? _records;

  /// Drops what it kept for [prepend]: nothing more goes in front.
  void dropRecords() => _records = null;

  final _items = <ChatItem>[];
  final _keys = <Object>[];

  /// The numbers of the records without a uuid: the next one added, and
  /// the first one in front. With [_id], their keys are unlike those of
  /// another transcript.
  var _next = 0;
  var _first = 0;
  final int _id;
  static var _transcripts = 0;

  /// Where each tool call stands in [_items], by its id.
  final _toolAt = <String, int>{};
  final _seen = <String>{};

  /// The last result of each call not read, by its id: a call that comes
  /// in front gets it.
  final _waiting = <String, ToolResult>{};

  /// The items so far, oldest first.
  List<ChatItem> get items => List.unmodifiable(_items);

  /// A key for each of [items], none twice.
  List<Object> get keys => List.unmodifiable(_keys);

  /// Reads one line. A line that is no record, such as a cut-off one, is
  /// dropped.
  void add(String line) => addParsed(_parse(line));

  /// Takes [parsed] as [addParsed] does, but a record whose key was read
  /// before takes the place of that record, and all the records are read
  /// again: the items are then those of the records read so far, each in
  /// its last version. For a conversation whose records change in place,
  /// such as OpenCode's messages. Throws [StateError] without the records
  /// kept.
  void putParsed(ParsedLine parsed) {
    final records = _records;
    if (records == null) throw StateError('no records kept to replace in');
    final uuid = parsed.uuid;
    final at = uuid == null ? -1 : records.indexWhere((r) => r.uuid == uuid);
    if (at < 0) return addParsed(parsed);
    records[at] = (uuid: uuid, number: records[at].number, events: parsed.events);
    _replay(records, 0);
  }

  /// Takes a line as [add] does, as [transcriptParser] of its agent read
  /// it, maybe on another isolate.
  void addParsed(ParsedLine? parsed) {
    if (parsed == null) return;
    final record = (uuid: parsed.uuid, number: _next++, events: parsed.events);
    _records?.add(record);
    _apply(record);
  }

  /// Reads [lines], the lines of the file just before those read so far,
  /// oldest first. The items are then the same as if [lines] had been read
  /// first. Returns how many items come before those of the lines read
  /// before. Throws [StateError] without the records kept.
  ///
  /// Lines that share no record and no tool call with those read go in
  /// front as they are; others read all the records again.
  int prepend(Iterable<String> lines) =>
      prependParsed([for (final line in lines) _parse(line)]);

  /// Takes lines as [prepend] does, as [transcriptParser] of its agent
  /// read them, maybe on another isolate.
  int prependParsed(List<ParsedLine?> lines) {
    final records = _records;
    if (records == null) throw StateError('no records kept to prepend to');
    final parsed = [for (final line in lines) ?line];
    if (parsed.isEmpty) return 0;
    _first -= parsed.length;
    final earlier = [
      for (final (i, p) in parsed.indexed)
        (uuid: p.uuid, number: _first + i, events: p.events),
    ];
    records.insertAll(0, earlier);
    final front = Transcript._front(_parse, _id);
    earlier.forEach(front._apply);
    if (front._seen.any(_seen.contains) ||
        front._toolAt.keys.any(_toolAt.containsKey)) {
      return _replay(records, earlier.length);
    }
    for (final MapEntry(key: id, value: result) in [..._waiting.entries]) {
      final at = front._toolAt[id];
      if (at == null) continue;
      front._items[at] = (front._items[at] as ChatTool).withResult(result);
      _waiting.remove(id);
    }
    final before = front._items.length;
    _items.insertAll(0, front._items);
    _keys.insertAll(0, front._keys);
    final later = {
      for (final MapEntry(:key, :value) in _toolAt.entries) key: value + before,
    };
    _toolAt
      ..clear()
      ..addAll(front._toolAt)
      ..addAll(later);
    _seen.addAll(front._seen);
    // A result read later is the last of its call.
    for (final MapEntry(:key, :value) in front._waiting.entries) {
      _waiting.putIfAbsent(key, () => value);
    }
    return before;
  }

  /// Reads all of [records] again, of which the first [front] are new;
  /// returns how many items those give.
  int _replay(List<_Record> records, int front) {
    _items.clear();
    _keys.clear();
    _toolAt.clear();
    _seen.clear();
    _waiting.clear();
    for (final record in records.take(front)) {
      _apply(record);
    }
    final before = _items.length;
    for (final record in records.skip(front)) {
      _apply(record);
    }
    return before;
  }

  void _apply(_Record record) {
    final uuid = record.uuid;
    if (uuid != null && !_seen.add(uuid)) return;
    for (final (at, event) in record.events.indexed) {
      switch (event) {
        case ItemEvent(:final item):
          _items.add(item);
          _keys.add(uuid != null ? (uuid, at) : (_id, record.number, at));
        case ToolEvent(:final tool):
          if (_toolAt.containsKey(tool.id)) continue;
          _toolAt[tool.id] = _items.length;
          _items.add(tool);
          _keys.add(('tool', tool.id));
        case ResultEvent(:final id, :final result):
          final at = _toolAt[id];
          // The call was before the part of the transcript that was read.
          if (at == null) {
            _waiting[id] = result;
            continue;
          }
          _items[at] = (_items[at] as ChatTool).withResult(result);
      }
    }
  }
}

/// A line read, with its number among the lines read.
typedef _Record = ({String? uuid, int number, List<TranscriptEvent> events});

/// What a record adds to the chat.
sealed class TranscriptEvent {
  const TranscriptEvent();
}

/// An item that is not a tool call.
class ItemEvent extends TranscriptEvent {
  const ItemEvent(this.item);
  final ChatItem item;
}

/// A tool call, unless one with its id came before.
class ToolEvent extends TranscriptEvent {
  const ToolEvent(this.tool);
  final ChatTool tool;
}

/// The result of the tool call [id], if that call was read.
class ResultEvent extends TranscriptEvent {
  const ResultEvent(this.id, this.result);
  final String id;
  final ToolResult result;
}

/// The note for a record of a conversation summarized to go on.
const summarizedNote = ChatNote('Earlier conversation was summarized.');

/// [line] as the JSON object a transcript record is; null for a line that
/// is none, such as a cut-off one.
Map<String, Object?>? decodeRecord(String line) {
  if (!line.startsWith('{')) return null;
  try {
    return switch (jsonDecode(line)) {
      final Map<String, Object?> json => json,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}

/// The longest text a tool row keeps of an input or a result.
const toolTextCap = 4000;

/// [text], cut to [toolTextCap] characters.
String capToolText(String text) => text.length <= toolTextCap
    ? text
    : '${text.substring(0, toolTextCap)}\n… (${text.length - toolTextCap} '
          'more characters)';

final _ansi = RegExp(r'\x1b\[[0-9;:<=>?]*[ -/]*[@-~]|\x1b');

/// [text] without terminal escape sequences.
String stripAnsi(String text) => text.replaceAll(_ansi, '');
