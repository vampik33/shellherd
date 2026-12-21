import 'dart:async';
import 'dart:convert';

import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/transcript_stream.dart';

/// A [TranscriptOpener] whose reads the test drives: it hands out a
/// [FakeTranscriptChannel] per open and keeps them in [opened].
class FakeTranscripts {
  final opened = <FakeTranscriptChannel>[];

  /// When each read in [opened] opened.
  final openedAt = <DateTime>[];

  /// When set, the next open throws it.
  Object? failOpen;

  /// When set, opens wait for it.
  Completer<void>? holdOpen;

  FakeTranscriptChannel get last => opened.last;

  late final TranscriptOpener open = _open;

  Future<TranscriptChannel> _open(
    TranscriptSession session,
    TranscriptMark? from,
    String readId,
  ) async {
    if (failOpen case final error?) {
      failOpen = null;
      throw error;
    }
    await holdOpen?.future;
    final channel = FakeTranscriptChannel(session, from, readId);
    opened.add(channel);
    openedAt.add(DateTime.now());
    return channel;
  }
}

/// One read: the test writes what the remote command prints.
class FakeTranscriptChannel implements TranscriptChannel {
  FakeTranscriptChannel(this.session, this.from, this.readId);

  /// The session whose transcript this reads.
  final TranscriptSession session;

  /// Where the stream asked the read to go on.
  final TranscriptMark? from;

  /// The id the stream gave the read, which its header line carries.
  final String readId;

  /// What the read's header line starts with.
  String get marker => '$transcriptHeader$readId ';

  final _output = StreamController<List<int>>();
  var closed = false;

  @override
  Stream<List<int>> get output => _output.stream;

  @override
  void close() {
    closed = true;
    if (!_output.isClosed) unawaited(_output.close());
  }

  void bytes(List<int> data) {
    if (!_output.isClosed) _output.add(data);
  }

  void text(String data) => bytes(utf8.encode(data));

  /// The header for a file of [size] bytes with [inode] (`-`: no file),
  /// read from [start]: by default as the command starts a new read.
  void header(int size, {int? start, String inode = '1'}) {
    start ??= size > transcriptTail + 1 ? size - transcriptTail - 1 : 0;
    text('$marker$size $start $inode\n');
  }

  /// What `transcriptCommand` prints for [file] with [inode]: from the
  /// line of [from] when the read can go on there, else from where a new
  /// read starts.
  void serve(List<int> file, {String inode = '1'}) {
    var start = tailStart(file.length);
    if (from case final m?
        when m.inode == inode &&
            file.length >= m.offset &&
            file.length - m.offset <= transcriptTail) {
      start = m.line;
    }
    header(file.length, start: start, inode: inode);
    bytes(file.sublist(start));
  }

  /// A header for exactly [lines], then the lines: a whole small file.
  void file(List<String> lines) {
    final body = lines.map((l) => '$l\n').join();
    header(utf8.encode(body).length);
    text(body);
  }

  /// The read fails, as a non-zero exit does.
  void fail(Object error) {
    if (_output.isClosed) return;
    _output.addError(error);
    unawaited(_output.close());
  }
}

/// Where a new read of a file of [size] bytes starts, as
/// `transcriptCommand` decides it.
int tailStart(int size) =>
    size > transcriptTail + 1 ? size - transcriptTail - 1 : 0;

/// Where a tail read of a file of [size] bytes starts, as
/// `transcriptTailCommand` decides it.
int firstTailStart(int size) =>
    size > transcriptFirstTail + 1 ? size - transcriptFirstTail - 1 : 0;

/// A [TranscriptTailReader] over the transcripts in [files], by session id,
/// as `transcriptTailCommand` reads them; a session not in it has none
/// yet. The test can fail or hold its reads.
class FakeTranscriptTails {
  final files = <String, List<int>>{};
  String inode = '1';

  /// Where the reads start, in place of [firstTailStart]: a small file can then
  /// start cut.
  int? start;

  /// Each read asked for, in order.
  final asked = <TranscriptSession>[];

  /// When set, the next read throws it.
  Object? failNext;

  /// When set, reads wait for it.
  Completer<void>? hold;

  late final TranscriptTailReader read = _read;

  Future<TranscriptTail?> _read(TranscriptSession session) async {
    asked.add(session);
    await hold?.future;
    if (failNext case final error?) {
      failNext = null;
      throw error;
    }
    final file = files[session.id];
    if (file == null) return null;
    final at = start ?? firstTailStart(file.length);
    return (
      size: file.length,
      start: at,
      inode: inode,
      bytes: file.sublist(at),
    );
  }
}

/// A [TranscriptRangeReader] over [file], whose reads the test can fail
/// or hold.
class FakeTranscriptRanges {
  /// The transcript, and its inode.
  List<int> file = const [];
  String inode = '1';

  /// Each read asked for, in order.
  final asked = <(TranscriptSession, TranscriptRange)>[];

  /// When set, the next read throws it.
  Object? failNext;

  /// When set, reads wait for it.
  Completer<void>? hold;

  late final TranscriptRangeReader read = _read;

  Future<List<int>> _read(
    TranscriptSession session,
    TranscriptRange range,
  ) async {
    asked.add((session, range));
    await hold?.future;
    if (failNext case final error?) {
      failNext = null;
      throw error;
    }
    if (range.inode != inode || range.to > file.length) {
      throw const TranscriptRangeFailed(
        'the transcript changed',
        changed: true,
      );
    }
    return file.sublist(range.from, range.to);
  }
}

/// The Claude Code session [id].
TranscriptSession claudeSession(String id) => (kind: AgentKind.claude, id: id);

/// The bytes of a transcript of [lines].
List<int> transcriptFile(List<String> lines) =>
    utf8.encode(lines.map((l) => '$l\n').join());

/// Lines of a Claude Code transcript, for tests.
String claudeUser(
  Object content, {
  String? uuid,
  Map<String, Object?> extra = const {},
}) => jsonEncode({
  'type': 'user',
  'uuid': ?uuid,
  'message': {'role': 'user', 'content': content},
  ...extra,
});

String claudeAssistant(
  List<Map<String, Object?>> blocks, {
  String id = 'msg_1',
  String? uuid,
  Map<String, Object?> extra = const {},
}) => jsonEncode({
  'type': 'assistant',
  'uuid': ?uuid,
  'message': {'id': id, 'role': 'assistant', 'content': blocks},
  ...extra,
});

Map<String, Object?> claudeText(String text) => {'type': 'text', 'text': text};

Map<String, Object?> claudeToolUse(
  String id,
  String name,
  Map<String, Object?> input,
) => {'type': 'tool_use', 'id': id, 'name': name, 'input': input};

Map<String, Object?> claudeToolResult(
  String id,
  Object content, {
  bool isError = false,
}) => {
  'type': 'tool_result',
  'tool_use_id': id,
  'content': content,
  'is_error': isError,
};

/// The Codex session [id].
TranscriptSession codexSession(String id) => (kind: AgentKind.codex, id: id);

/// A line of a Codex rollout: a record of [type] with [payload], with
/// [ordinal] when given.
String codexLine(String type, Map<String, Object?> payload, {int? ordinal}) =>
    jsonEncode({
      'timestamp': '2026-11-30T07:40:20.000Z',
      'ordinal': ?ordinal,
      'type': type,
      'payload': payload,
    });

/// A user message whose content items come from [items], each `(text,
/// provenance)`; without [marked], with no provenance, as older Codex
/// versions write.
String codexUser(
  List<(String, String)> items, {
  int? ordinal,
  bool marked = true,
}) => codexLine('response_item', {
  'type': 'message',
  'role': 'user',
  'content': [
    for (final (text, _) in items) {'type': 'input_text', 'text': text},
  ],
  if (marked)
    'internal_chat_message_metadata_passthrough': {
      'content_item_metadata': [
        for (final (_, from) in items)
          {
            'provenance': {'type': from},
          },
      ],
    },
}, ordinal: ordinal);

String codexReply(String text, {int? ordinal, String id = 'msg_a'}) =>
    codexLine('response_item', {
      'type': 'message',
      'id': id,
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': text},
      ],
    }, ordinal: ordinal);

String codexCall(
  String callId,
  String name,
  Map<String, Object?> arguments, {
  int? ordinal,
}) => codexLine('response_item', {
  'type': 'function_call',
  'id': 'fc_1',
  'name': name,
  'arguments': jsonEncode(arguments),
  'call_id': callId,
}, ordinal: ordinal);

String codexOutput(String callId, Object output, {int? ordinal}) => codexLine(
  'response_item',
  {'type': 'function_call_output', 'call_id': callId, 'output': output},
  ordinal: ordinal,
);
