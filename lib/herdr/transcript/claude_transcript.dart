import 'dart:convert';

import 'chat_items.dart';
import 'transcript.dart';

// Reads the lines of a Claude Code transcript for [Transcript].
//
// The format is Claude Code's own and undocumented, so only the shapes read
// here are kept and anything else is dropped: a new kind of record can hide
// itself, never break the chat. Each content block of a reply is its own
// record, sharing the reply's message id; they come in order, so each
// becomes the next item. A record is keyed by its uuid; a subagent's
// records (`isSidechain`) and the text Claude Code adds for the model
// (`isMeta`) are dropped.

/// What [line], a line of a Claude Code transcript, says; null for a line
/// that is no record this reads.
ParsedLine? parseClaudeLine(String line) {
  if (!line.startsWith('{')) return null;
  final Object? json;
  try {
    json = jsonDecode(line);
  } on FormatException {
    return null;
  }
  if (json is! Map<String, Object?>) return null;
  if (json['isSidechain'] == true || json['isMeta'] == true) return null;
  final type = json['type'];
  if (type != 'user' && type != 'assistant') return null;
  final message = json['message'];
  if (message is! Map<String, Object?>) return null;
  final uuid = json['uuid'];
  final content = message['content'];
  final events = <TranscriptEvent>[];
  if (type == 'assistant') {
    _assistant(content, events, apiError: json['isApiErrorMessage'] == true);
  } else if (json['isCompactSummary'] == true) {
    events.add(
      const ItemEvent(ChatNote('Earlier conversation was summarized.')),
    );
  } else {
    _user(content, events);
  }
  // A record without items still counts as seen by its uuid.
  if (uuid is! String && events.isEmpty) return null;
  return (uuid: uuid is String ? uuid : null, events: events);
}

void _user(Object? content, List<TranscriptEvent> events) {
  if (content is String) return _userText(content, events);
  if (content is! List<Object?>) return;
  final text = <String>[];
  for (final block in content.whereType<Map<String, Object?>>()) {
    switch (block['type']) {
      case 'text':
        if (block['text'] case final String t) text.add(t);
      case 'image':
        text.add('[image]');
      case 'tool_result':
        _toolResult(block, events);
    }
  }
  if (text.isNotEmpty) _userText(text.join('\n'), events);
}

void _userText(String text, List<TranscriptEvent> events) {
  final item = _userItem(text);
  if (item != null) events.add(ItemEvent(item));
}

ChatItem? _userItem(String text) {
  if (text.trim().isEmpty) return null;
  if (text.startsWith('[Request interrupted by user')) {
    return const ChatNote('Interrupted');
  }
  // Claude Code's own records start with its tags; a typed prompt that
  // only mentions one is a prompt.
  switch (_leadTag.firstMatch(text.trimLeft())?[1]) {
    case 'command-name' || 'command-message':
      if (_tag(text, 'command-name') case final name?) {
        final args = _tag(text, 'command-args') ?? '';
        return ChatPrompt('$name $args'.trim());
      }
    case 'local-command-stdout':
      if (_tag(text, 'local-command-stdout') case final out?) {
        return _note(out);
      }
    case 'local-command-caveat':
      if (_tag(text, 'local-command-caveat') != null) return null;
    case 'bash-input':
      if (_tag(text, 'bash-input') case final command?) {
        return ChatPrompt('! $command');
      }
    case 'bash-stdout' || 'bash-stderr':
      final stdout = _tag(text, 'bash-stdout');
      final stderr = _tag(text, 'bash-stderr');
      if (stdout != null || stderr != null) {
        return _note(
          [?stdout, ?stderr].where((s) => s.trim().isNotEmpty).join('\n'),
        );
      }
  }
  return ChatPrompt(text.trim());
}

/// A note of command output; null when it is empty.
ChatNote? _note(String output) {
  final shown = stripAnsi(output).trim();
  return shown.isEmpty ? null : ChatNote(shown);
}

void _toolResult(Map<String, Object?> block, List<TranscriptEvent> events) {
  final id = block['tool_use_id'];
  if (id is! String) return;
  events.add(
    ResultEvent(
      id,
      ToolResult(
        capToolText(stripAnsi(_resultText(block['content']))),
        isError: block['is_error'] == true,
      ),
    ),
  );
}

void _assistant(
  Object? content,
  List<TranscriptEvent> events, {
  required bool apiError,
}) {
  if (content is! List<Object?>) return;
  for (final block in content.whereType<Map<String, Object?>>()) {
    switch (block['type']) {
      case 'text':
        final text = block['text'];
        if (text is! String || text.trim().isEmpty) continue;
        events.add(
          ItemEvent(apiError ? ChatNote(text.trim()) : ChatReply(text.trim())),
        );
      case 'thinking':
        final text = block['thinking'];
        events.add(ItemEvent(ChatThinking(text is String ? text.trim() : '')));
      case 'redacted_thinking':
        events.add(const ItemEvent(ChatThinking('')));
      case 'tool_use':
        final id = block['id'];
        final name = block['name'];
        if (id is! String || name is! String) continue;
        final input = switch (block['input']) {
          final Map<String, Object?> m => m,
          _ => const <String, Object?>{},
        };
        events.add(
          ToolEvent(
            ChatTool(
              id: id,
              name: name,
              summary: toolSummary(name, input),
              input: capToolText(_inputText(name, input)),
            ),
          ),
        );
    }
  }
}

/// The text of a tool result: a string, or a list of text and image blocks.
String _resultText(Object? content) => switch (content) {
  final String s => s,
  final List<Object?> blocks => [
    for (final b in blocks.whereType<Map<String, Object?>>())
      if (b['text'] case final String text when b['type'] == 'text')
        text
      else if (b['type'] == 'image')
        '[image]',
  ].join('\n'),
  _ => '',
};

String _inputText(String name, Map<String, Object?> input) {
  if (name == 'Bash' && input['command'] is String) {
    return input['command']! as String;
  }
  return const JsonEncoder.withIndent('  ').convert(input);
}

/// One line that says what a call of tool [name] with [input] does.
String toolSummary(String name, Map<String, Object?> input) {
  String? field(String key) => switch (input[key]) {
    final String s when s.trim().isNotEmpty => s.trim(),
    _ => null,
  };
  final summary = switch (name) {
    'Bash' => field('description') ?? field('command'),
    'Read' || 'Write' || 'Edit' || 'MultiEdit' => field('file_path'),
    'NotebookEdit' => field('notebook_path'),
    'Grep' || 'Glob' => field('pattern'),
    'WebFetch' => field('url'),
    'WebSearch' => field('query'),
    'Task' || 'Agent' => field('description'),
    'AskUserQuestion' => switch (input['questions']) {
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

/// The text of [tag] in [text], between its first open and close; null
/// when it has none.
String? _tag(String text, String tag) {
  final open = text.indexOf('<$tag>');
  if (open < 0) return null;
  final start = open + tag.length + 2;
  final close = text.indexOf('</$tag>', start);
  return close < 0 ? null : text.substring(start, close);
}

/// The tag a text starts with, such as `bash-input`.
final _leadTag = RegExp(r'^<([a-z-]+)>');
