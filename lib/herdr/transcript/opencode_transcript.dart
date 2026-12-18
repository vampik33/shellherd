import 'dart:convert';

import 'chat_items.dart';
import 'transcript.dart';

/// Reads one message of an OpenCode session, as its server lists them
/// (`GET /api/session/<id>/message`, checked against OpenCode 2.2.0 and
/// 2.5.1): a JSON object with its `id` (`msg_…`) and `type`. The id is
/// the record's key, so a message read again replaces the one read before
/// ([Transcript.putParsed]): OpenCode adds the parts of a reply, and
/// completes its tool calls, in place.
///
/// - `user`: the prompt.
/// - `shell`: a `!` command and its output.
/// - `assistant`: its `content` parts in order: `text` a reply,
///   `reasoning` thinking, `tool` a call, with its result once its state
///   is `completed` or `error`; and an `error` of the reply as a note.
/// - `compaction`: a note once the summary is done or failed.
/// - `skill`: a note.
///
/// Other types (`synthetic`, `system`, `idle`, the `*-switched` ones) add
/// nothing, and so do parts and fields it does not know: the API is
/// marked experimental. A line that is no object with an id is no record.
ParsedLine? parseOpenCodeLine(String line) => switch (decodeRecord(line)) {
  final json? => parseOpenCodeMessage(json),
  null => null,
};

/// [parseOpenCodeLine] of a message already decoded.
ParsedLine? parseOpenCodeMessage(Map<String, Object?> m) {
  final id = m['id'];
  if (id is! String || id.isEmpty) return null;
  final events = <TranscriptEvent>[];
  void note(String text) {
    final t = text.trim();
    if (t.isNotEmpty) events.add(ItemEvent(ChatNote(capToolText(t))));
  }

  switch (m['type']) {
    case 'user':
      if (_text(m['text']) case final text?) {
        events.add(ItemEvent(ChatPrompt(text)));
      }
    case 'shell':
      if (_text(m['command']) case final command?) {
        events.add(ItemEvent(ChatPrompt('! $command')));
      }
      if (m['output'] case {'output': final String output}) {
        note(stripAnsi(output));
      }
    case 'assistant':
      if (m['content'] case final List<Object?> parts) {
        for (final part in parts) {
          if (part is Map<String, Object?>) _part(id, part, events);
        }
      }
      if (_error(m['error']) case final error?) note(error);
    case 'compaction':
      switch (m['status']) {
        case 'completed':
          events.add(const ItemEvent(summarizedNote));
        case 'failed':
          note('Summarizing failed: ${_error(m['error']) ?? 'no reason given'}');
      }
    case 'skill':
      if (_text(m['name']) case final name?) note('Skill: $name');
  }
  return (uuid: id, events: events);
}

/// Adds what the part [part] of the assistant message [message] shows.
void _part(
  String message,
  Map<String, Object?> part,
  List<TranscriptEvent> events,
) {
  switch (part['type']) {
    case 'text':
      if (_text(part['text']) case final text?) {
        events.add(ItemEvent(ChatReply(text)));
      }
    case 'reasoning':
      if (_text(part['text']) case final text?) {
        events.add(ItemEvent(ChatThinking(text)));
      }
    case 'tool':
      final name = part['name'];
      final call = part['id'];
      if (name is! String || name.isEmpty || call is! String) return;
      // Call ids come from the model's provider: the message makes them
      // unique in the session.
      final id = '$message/$call';
      final state = part['state'];
      final input = state is Map<String, Object?> ? state['input'] : null;
      events.add(
        ToolEvent(
          ChatTool(
            id: id,
            name: name,
            summary: openCodeToolSummary(name, input),
            input: capToolText(_inputText(input)),
          ),
        ),
      );
      if (state is! Map<String, Object?>) return;
      switch (state['status']) {
        case 'completed':
          events.add(
            ResultEvent(
              id,
              ToolResult(
                capToolText(stripAnsi(_contentText(state['content']))),
                isError: false,
              ),
            ),
          );
        case 'error':
          final text = [
            ?_error(state['error']),
            _contentText(state['content']),
          ].where((s) => s.trim().isNotEmpty).join('\n');
          events.add(
            ResultEvent(id, ToolResult(capToolText(stripAnsi(text)), isError: true)),
          );
      }
  }
}

/// One line that says what the call of OpenCode's tool [name] does, from
/// its [input]: the file, command, pattern, address or question; else the
/// first text of the input.
String openCodeToolSummary(String name, Object? input) {
  if (input is String) return input.trim().split('\n').first;
  if (input is! Map<String, Object?>) return '';
  String? field(String key) => switch (input[key]) {
    final String s when s.trim().isNotEmpty => s.trim(),
    _ => null,
  };
  final summary = switch (name) {
    'read' || 'write' || 'edit' => field('path') ?? field('filePath'),
    'shell' => field('description') ?? field('command'),
    'glob' || 'grep' => field('pattern'),
    'webfetch' => field('url'),
    'websearch' => field('query'),
    'subagent' => field('description') ?? field('prompt'),
    'question' => switch (input['questions']) {
      [{'question': final String q}, ...] => q,
      _ => null,
    },
    _ => null,
  };
  final line =
      summary ??
      input.values
          .whereType<String>()
          .where((s) => s.trim().isNotEmpty)
          .firstOrNull
          ?.trim() ??
      '';
  return line.split('\n').first;
}

/// The whole input of a call, for the expanded row: a command as it is,
/// else the JSON. A call whose input still streams has it as text.
String _inputText(Object? input) => switch (input) {
  null => '',
  final String s => s,
  {'command': final String command} when command.trim().isNotEmpty => command,
  _ => const JsonEncoder.withIndent('  ').convert(input),
};

/// The text of a tool's result content: its text parts, one after the
/// other; another part by its type.
String _contentText(Object? content) => switch (content) {
  final List<Object?> parts => [
    for (final part in parts)
      switch (part) {
        {'type': 'text', 'text': final String text} => text,
        {'type': final String type} => '[$type]',
        _ => '',
      },
  ].where((s) => s.isNotEmpty).join('\n'),
  final String s => s,
  _ => '',
};

/// The message of a structured error.
String? _error(Object? error) => switch (error) {
  {'message': final String message} when message.trim().isNotEmpty =>
    message.trim(),
  _ => null,
};

/// [value], trimmed, when it is text that is not empty.
String? _text(Object? value) => switch (value) {
  final String s when s.trim().isNotEmpty => s.trim(),
  _ => null,
};
