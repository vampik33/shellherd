import 'dart:convert';

import 'chat_items.dart';
import 'transcript.dart';

// Reads the lines of a Codex rollout (`$CODEX_HOME/sessions/…/rollout-*.jsonl`)
// for [Transcript].
//
// The format is Codex's own: only the shapes read here are kept and
// anything else is dropped. The conversation is in the `response_item`
// records; the `event_msg` records repeat it for the terminal, so only a
// turn that failed (`task_complete` with an `error`) or was stopped
// (`turn_aborted`) is read from them. Payload ids repeat within a rollout,
// so a record is keyed by its `ordinal`.
//
// A rewind writes a new rollout, whose `session_meta` names the part of
// the older one it keeps (`history_base`); only a note says so.

/// What [line], a line of a Codex rollout, says; null for a line that is no
/// record this reads.
ParsedLine? parseCodexLine(String line) {
  if (!line.startsWith('{')) return null;
  final Object? json;
  try {
    json = jsonDecode(line);
  } on FormatException {
    return null;
  }
  if (json is! Map<String, Object?>) return null;
  final payload = json['payload'];
  final events = <TranscriptEvent>[];
  switch (json['type']) {
    case 'response_item' when payload is Map<String, Object?>:
      _responseItem(payload, events);
    case 'session_meta' when payload is Map<String, Object?>:
      if (payload['history_base'] is Map<String, Object?>) {
        events.add(
          const ItemEvent(
            ChatNote('Conversation rewound; earlier messages are not shown.'),
          ),
        );
      }
    case 'event_msg' when payload is Map<String, Object?>:
      if (_turnNote(payload) case final note?) {
        events.add(ItemEvent(ChatNote(note)));
      }
    case 'compacted':
      events.add(
        const ItemEvent(ChatNote('Earlier conversation was summarized.')),
      );
  }
  final ordinal = json['ordinal'];
  final key = ordinal is int ? 'o$ordinal' : null;
  if (key == null && events.isEmpty) return null;
  return (uuid: key, events: events);
}

/// The note for an [event] that ends a turn that failed or was stopped;
/// null for any other.
String? _turnNote(Map<String, Object?> event) {
  switch (event['type']) {
    case 'task_complete':
      return _errorMessage(event['error']);
    case 'turn_aborted':
      final reason = event['reason'];
      if (reason is! String || reason.isEmpty || reason == 'interrupted') {
        return 'Interrupted';
      }
      final stopped = 'Stopped: ${reason.replaceAll('_', ' ')}';
      return switch (_errorMessage(event['error'])) {
        final message? => '$stopped: $message',
        null => stopped,
      };
  }
  return null;
}

/// The message of an [error] (`{message, …}`); null without one. A
/// message that is a JSON error body (`{"error": {"message": …}}`) gives
/// the message in it.
String? _errorMessage(Object? error) {
  if (error is! Map<String, Object?>) return null;
  final message = error['message'];
  if (message is! String) return null;
  var text = stripAnsi(message).trim();
  if (text.isEmpty) return null;
  if (_jsonObject(text) case {'error': {'message': final String inner}}) {
    final shown = stripAnsi(inner).trim();
    if (shown.isNotEmpty) text = shown;
  }
  return capToolText(text);
}

void _responseItem(Map<String, Object?> item, List<TranscriptEvent> events) {
  switch (item['type']) {
    case 'message':
      switch (item['role']) {
        case 'user':
          if (_userText(item) case final text?) {
            events.add(ItemEvent(ChatPrompt(text)));
          }
        case 'assistant':
          final text = _text(item['content'], 'output_text');
          if (text.isNotEmpty) events.add(ItemEvent(ChatReply(text)));
      }
    case 'reasoning':
      final summary = switch (item['summary']) {
        final List<Object?> parts => [
          for (final p in parts.whereType<Map<String, Object?>>())
            if (p['text'] case final String t) t,
        ].join('\n\n'),
        _ => '',
      };
      events.add(ItemEvent(ChatThinking(summary.trim())));
    case 'function_call' || 'custom_tool_call' || 'local_shell_call':
      if (_tool(item) case final tool?) events.add(ToolEvent(tool));
    case 'function_call_output' || 'custom_tool_call_output':
      final id = item['call_id'];
      if (id is! String) return;
      final output = _outputText(item['output']);
      events.add(
        ResultEvent(
          id,
          ToolResult(
            capToolText(stripAnsi(output.text)),
            isError: output.isError,
          ),
        ),
      );
  }
}

/// The text of a user message that the user wrote; null when it has none.
///
/// Codex adds its own text as user messages too (the environment, AGENTS.md,
/// a note that the turn was interrupted). Where it marks each content item
/// with where it came from, only those of the user count; older versions
/// mark none, and their own text is told by how it starts.
String? _userText(Map<String, Object?> item) {
  final content = item['content'];
  if (content is! List<Object?>) return null;
  final meta = switch (item['internal_chat_message_metadata_passthrough']) {
    {'content_item_metadata': final List<Object?> m} => m,
    _ => null,
  };
  final parts = <String>[];
  for (final (i, block) in content.indexed) {
    if (block is! Map<String, Object?>) continue;
    if (meta != null) {
      final from = switch (i < meta.length ? meta[i] : null) {
        {'provenance': {'type': final String type}} => type,
        _ => null,
      };
      if (from != 'user') continue;
    }
    switch (block['type']) {
      case 'input_text':
        if (block['text'] case final String t) {
          if (meta == null && _codexText(t)) continue;
          parts.add(t);
        }
      case 'input_image':
        parts.add('[image]');
    }
  }
  final text = parts.join('\n').trim();
  return text.isEmpty ? null : text;
}

/// Text Codex adds as a user message, for versions that do not mark it.
bool _codexText(String text) {
  final t = text.trimLeft();
  return t.startsWith('<environment_context>') ||
      t.startsWith('# AGENTS.md instructions') ||
      t.startsWith('<user_instructions>') ||
      t.startsWith('<turn_aborted>');
}

/// The text of the content items of type [type], joined.
String _text(Object? content, String type) => switch (content) {
  final List<Object?> blocks => [
    for (final b in blocks.whereType<Map<String, Object?>>())
      if (b['text'] case final String t when b['type'] == type) t,
  ].join('\n').trim(),
  _ => '',
};

ChatTool? _tool(Map<String, Object?> item) {
  final id = item['call_id'];
  if (id is! String) return null;
  final type = item['type'];
  final name = switch (item['name']) {
    final String n => n,
    _ when type == 'local_shell_call' => 'shell',
    _ => null,
  };
  if (name == null) return null;
  final Map<String, Object?> input;
  final String raw;
  switch (type) {
    case 'function_call':
      raw = switch (item['arguments']) {
        final String s => s,
        _ => '',
      };
      input = _jsonObject(raw);
    case 'local_shell_call':
      input = switch (item['action']) {
        final Map<String, Object?> a => a,
        _ => const {},
      };
      raw = '';
    default:
      raw = switch (item['input']) {
        final String s => s,
        _ => '',
      };
      input = const {};
  }
  final command = _command(input);
  return ChatTool(
    id: id,
    name: name,
    summary: _summary(name, input, raw, command),
    input: capToolText(
      command ??
          (input.isEmpty
              ? raw
              : const JsonEncoder.withIndent('  ').convert(input)),
    ),
  );
}

/// The command of a shell tool's input: a string, or a list of arguments.
String? _command(Map<String, Object?> input) =>
    switch (input['cmd'] ?? input['command']) {
      final String s when s.trim().isNotEmpty => s.trim(),
      final List<Object?> argv when argv.isNotEmpty => _unwrapShell([
        for (final a in argv) '$a',
      ]),
      _ => null,
    };

/// `bash -lc 'cmd'` as `cmd`; other arguments joined with spaces.
String _unwrapShell(List<String> argv) {
  if (argv.length == 3 &&
      (argv[1] == '-lc' || argv[1] == '-c') &&
      RegExp(r'(^|/)(ba|z|da)?sh$').hasMatch(argv[0])) {
    return argv[2];
  }
  return argv.join(' ');
}

String _summary(
  String name,
  Map<String, Object?> input,
  String raw,
  String? command,
) {
  final line =
      switch (name) {
        _ when command != null => command,
        'apply_patch' => RegExp(
          r'^\*\*\* (?:Add|Update|Delete) File: (.+)$',
          multiLine: true,
        ).firstMatch(raw)?[1],
        _ => null,
      } ??
      input.values
          .whereType<String>()
          .where((s) => s.trim().isNotEmpty)
          .firstOrNull ??
      raw;
  return line.trim().split('\n').first;
}

Map<String, Object?> _jsonObject(String text) {
  try {
    final json = jsonDecode(text);
    if (json is Map<String, Object?>) return json;
  } on FormatException {
    // Not JSON: the input shows as it is.
  }
  return const {};
}

/// The text of a tool's output, and whether it failed: a string, or an
/// object with its `content` (text or items) and `success`.
({String text, bool isError}) _outputText(Object? output) {
  switch (output) {
    case final String s:
      return (text: s, isError: _failed(s));
    case final Map<String, Object?> m:
      final text = switch (m['content']) {
        final String s => s,
        final List<Object?> items => [
          for (final b in items.whereType<Map<String, Object?>>())
            if (b['text'] case final String t)
              t
            else if (b['type'] == 'input_image')
              '[image]',
        ].join('\n'),
        _ => '',
      };
      return (text: text, isError: m['success'] == false || _failed(text));
  }
  return (text: '', isError: false);
}

/// Whether the output of a command says it failed: a non-zero exit, or an
/// abort.
bool _failed(String output) =>
    RegExp(
      r'^Process exited with code [1-9]',
      multiLine: true,
    ).hasMatch(output) ||
    RegExp(r'^aborted by user$', multiLine: true).hasMatch(output);
