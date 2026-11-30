import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

import '../support/fake_transcripts.dart';

List<ChatItem> parse(Iterable<String> lines) {
  final t = Transcript(AgentKind.codex);
  lines.forEach(t.add);
  return t.items;
}

void main() {
  group('a Codex rollout', () {
    test('shows what the user typed, not what Codex adds', () {
      expect(
        parse([
          codexUser([
            ('<environment_context>x</environment_context>', 'harness'),
          ]),
          codexUser([('# AGENTS.md instructions for /a', 'agents_md')]),
          codexUser([('fix it', 'user'), ('<skill>…</skill>', 'harness')]),
          codexLine('response_item', {
            'type': 'message',
            'role': 'developer',
            'content': [
              {'type': 'input_text', 'text': 'permissions'},
            ],
          }),
        ]),
        const [ChatPrompt('fix it')],
      );
    });

    test('without provenance, drops the text Codex adds by how it starts', () {
      expect(
        parse([
          codexUser([
            ('<environment_context>x</environment_context>', ''),
          ], marked: false),
          codexUser([
            ('# AGENTS.md instructions for /a\n…', ''),
          ], marked: false),
          codexUser([('<turn_aborted>\n…</turn_aborted>', '')], marked: false),
          codexUser([('  hello ', '')], marked: false),
        ]),
        const [ChatPrompt('hello')],
      );
    });

    test('a user message of an image shows it', () {
      final line = codexLine('response_item', {
        'type': 'message',
        'role': 'user',
        'content': [
          {'type': 'input_text', 'text': 'look'},
          {'type': 'input_image', 'image_url': 'data:'},
        ],
      });
      expect(parse([line]), const [ChatPrompt('look\n[image]')]);
    });

    test('replies, reasoning, and an interrupt', () {
      expect(
        parse([
          codexLine('response_item', {
            'type': 'reasoning',
            'summary': [
              {'type': 'summary_text', 'text': '**Plan** one'},
              {'type': 'summary_text', 'text': 'two'},
            ],
            'encrypted_content': 'x',
          }),
          codexLine('response_item', {'type': 'reasoning', 'summary': []}),
          codexReply('  done  '),
          codexReply(' '),
          codexLine('event_msg', {
            'type': 'turn_aborted',
            'reason': 'interrupted',
          }),
          // The terminal's copies of the conversation.
          codexLine('event_msg', {'type': 'agent_message', 'message': 'done'}),
          codexLine('event_msg', {'type': 'user_message', 'message': 'hi'}),
          codexLine('compacted', {'message': 'summary'}),
        ]),
        const [
          ChatThinking('**Plan** one\n\ntwo'),
          ChatThinking(''),
          ChatReply('done'),
          ChatNote('Interrupted'),
          ChatNote('Earlier conversation was summarized.'),
        ],
      );
    });

    test('a call gets its output by its call id', () {
      final items = parse([
        codexCall('c1', 'exec_command', {
          'cmd': 'ls -la\npwd',
          'workdir': '/a',
        }),
        codexCall('c2', 'shell', {
          'command': ['bash', '-lc', 'make test'],
        }),
        codexCall('c3', 'shell', {
          'command': ['git', 'status'],
        }),
        codexOutput('c2', 'Process exited with code 2\nOutput:\nfail'),
        codexOutput(
          'c1',
          'Process exited with code 0\nOutput:\n\x1b[1mok\x1b[0m',
        ),
        codexOutput('c3', {'content': 'clean', 'success': false}),
      ]);
      expect(items, [
        const ChatTool(
          id: 'c1',
          name: 'exec_command',
          summary: 'ls -la',
          input: 'ls -la\npwd',
          result: ToolResult(
            'Process exited with code 0\nOutput:\nok',
            isError: false,
          ),
        ),
        const ChatTool(
          id: 'c2',
          name: 'shell',
          summary: 'make test',
          input: 'make test',
          result: ToolResult(
            'Process exited with code 2\nOutput:\nfail',
            isError: true,
          ),
        ),
        const ChatTool(
          id: 'c3',
          name: 'shell',
          summary: 'git status',
          input: 'git status',
          result: ToolResult('clean', isError: true),
        ),
      ]);
    });

    test('a custom tool call shows its input; a patch its first file', () {
      const patch =
          '*** Begin Patch\n*** Update File: lib/a.dart\n@@\n-x\n+y\n'
          '*** Add File: b.txt\n*** End Patch';
      final items = parse([
        codexLine('response_item', {
          'type': 'custom_tool_call',
          'call_id': 'p1',
          'name': 'apply_patch',
          'input': patch,
        }),
        codexLine('response_item', {
          'type': 'custom_tool_call_output',
          'call_id': 'p1',
          'output': 'Success.',
        }),
        codexCall('m1', 'mcp__x__find', {'query': 'needle'}),
        codexLine('response_item', {
          'type': 'function_call',
          'call_id': 'bad',
          'name': 'odd',
          'arguments': 'not json',
        }),
      ]);
      expect(items, [
        const ChatTool(
          id: 'p1',
          name: 'apply_patch',
          summary: 'lib/a.dart',
          input: patch,
          result: ToolResult('Success.', isError: false),
        ),
        ChatTool(
          id: 'm1',
          name: 'mcp__x__find',
          summary: 'needle',
          input: const JsonEncoder.withIndent('  ')
              .convert({'query': 'needle'}),
        ),
        const ChatTool(
          id: 'bad',
          name: 'odd',
          summary: 'not json',
          input: 'not json',
        ),
      ]);
    });

    test('drops a line that is no record it reads', () {
      expect(
        parse([
          '',
          'not json',
          '{"type":"response_item"',
          '[1]',
          codexLine('response_item', {
            'type': 'message',
            'role': 'user',
            'content': 'x',
          }),
          codexLine('response_item', {'type': 'function_call', 'name': 'x'}),
          codexLine('response_item', {
            'type': 'function_call_output',
            'output': 'x',
          }),
          codexLine('session_meta', {'id': 'x'}),
          codexLine('turn_context', {}),
          codexLine('response_item', {'type': 'web_search_call'}),
        ]),
        isEmpty,
      );
    });

    test('a record read again by its ordinal adds nothing; payload ids may '
        'repeat', () {
      final first = codexReply('one', ordinal: 3);
      expect(parse([first, codexReply('two', ordinal: 4), first]), const [
        ChatReply('one'),
        ChatReply('two'),
      ]);
    });

    test('a rewound rollout starts with a note', () {
      final base = {
        'thread_id': '01a22b93-5829-7cb0-9d96-7ab0d288c868',
        'end_ordinal_exclusive': 18,
        'end_byte_offset': 56587,
      };
      expect(
        parse([
          codexLine('session_meta', {
            'id': 'x',
            'history_mode': 'paginated',
            'history_base': base,
          }, ordinal: 18),
        ]),
        const [
          ChatNote('Conversation rewound; earlier messages are not shown.'),
        ],
      );
      // A rewind to the start keeps nothing.
      expect(
        parse([
          codexLine('session_meta', {'id': 'x', 'history_mode': 'paginated'}),
          codexLine('session_meta', {'id': 'x', 'history_base': null}),
        ]),
        isEmpty,
      );
    });

    test('the session_meta of a new session adds nothing', () {
      final line = File('test/herdr/fixtures/codex_rollout.jsonl')
          .readAsLinesSync()
          .first;
      expect(line, contains('"type":"session_meta"'));
      expect(parse([line]), isEmpty);
    });

    test('a failed turn shows its error', () {
      String failed(Object? error) => codexLine('event_msg', {
        'type': 'task_complete',
        'last_agent_message': null,
        'error': error,
      });
      expect(
        parse([
          failed({
            'message': jsonEncode({
              'error': {'message': ' Rejected. ', 'type': 'invalid_request'},
            }),
            'codex_error_info': 'other',
          }),
          failed({'message': '  \x1b[31mstream disconnected\x1b[0m\n'}),
          failed({'message': '{"error": "not an object"}'}),
          failed({
            'message': jsonEncode({
              'error': {'message': ' '},
            }),
          }),
          failed({'message': ' '}),
          failed({'message': 3}),
          failed({'codex_error_info': 'other'}),
          failed('text'),
          failed(null),
          codexLine('event_msg', {
            'type': 'task_complete',
            'last_agent_message': 'done',
          }),
        ]),
        const [
          ChatNote('Rejected.'),
          ChatNote('stream disconnected'),
          ChatNote('{"error": "not an object"}'),
          ChatNote('{"error":{"message":" "}}'),
        ],
      );
    });

    test('a long error is cut', () {
      final items = parse([
        codexLine('event_msg', {
          'type': 'task_complete',
          'error': {'message': 'e' * (toolTextCap + 10)},
        }),
      ]);
      final note = (items.single as ChatNote).text;
      expect(note, startsWith('e' * toolTextCap));
      expect(note, endsWith('(10 more characters)'));
    });

    test('a turn stopped for another reason than an interrupt says why', () {
      String aborted(Map<String, Object?> fields) =>
          codexLine('event_msg', {'type': 'turn_aborted', ...fields});
      expect(
        parse([
          aborted({'reason': 'interrupted'}),
          aborted({}),
          aborted({'reason': 'replaced'}),
          aborted({
            'reason': 'review_ended',
            'error': {'message': ' the review failed '},
          }),
          aborted({
            'reason': 'interrupted',
            'error': {'message': 'ignored'},
          }),
        ]),
        const [
          ChatNote('Interrupted'),
          ChatNote('Interrupted'),
          ChatNote('Stopped: replaced'),
          ChatNote('Stopped: review ended: the review failed'),
          ChatNote('Interrupted'),
        ],
      );
    });

    test('a long output is cut', () {
      final items = parse([
        codexCall('c', 'exec_command', {'cmd': 'yes'}),
        codexOutput('c', 'y' * (toolTextCap + 10)),
      ]);
      final result = (items.single as ChatTool).result!.text;
      expect(result, startsWith('y' * toolTextCap));
      expect(result, endsWith('(10 more characters)'));
    });
  });

  test('the scrubbed rewound rollout reads as the part it has', () {
    final lines = File('test/herdr/fixtures/codex_rewound_rollout.jsonl')
        .readAsLinesSync();
    expect(parse(lines), const [
      ChatNote('Conversation rewound; earlier messages are not shown.'),
      ChatPrompt('two edited'),
      ChatReply('A plain reply.'),
      ChatPrompt('please fail'),
      ChatNote('Your request was rejected by the fake server.'),
    ]);
  });

  group('the scrubbed real rollout', () {
    final lines = File('test/herdr/fixtures/codex_rollout.jsonl')
        .readAsLinesSync();

    test('reads as the conversation it was', () {
      expect(parse(lines), const [
        ChatPrompt('ask me to approve'),
        ChatThinking('**Planning** I will run a command.'),
        ChatReply('Running a command first.'),
        ChatTool(
          id: 'call_1',
          name: 'exec_command',
          summary: 'echo hello-tool',
          input: 'echo hello-tool',
          result: ToolResult(
            'Chunk ID: 15a6cf\nWall time: 0.0000 seconds\n'
            'Process exited with code 0\nOriginal token count: 3\n'
            'Output:\nhello-tool\n',
            isError: false,
          ),
        ),
        ChatReply('The command printed hello-tool.'),
        ChatPrompt('ask me to approve'),
        ChatTool(
          id: 'call_2',
          name: 'exec_command',
          summary: 'echo esc',
          input: 'echo esc',
          result: ToolResult(
            'Wall time: 15.3 seconds\naborted by user',
            isError: true,
          ),
        ),
        ChatNote('Interrupted'),
        ChatPrompt('use the custom tool'),
        ChatTool(
          id: 'call_3',
          name: 'exec',
          summary: 'console.log("hi from exec")',
          input: 'console.log("hi from exec")',
          result: ToolResult(
            'unsupported custom tool call: exec',
            isError: false,
          ),
        ),
        ChatReply('After the custom tool.'),
      ]);
    });

    test('read from any line, with the lines before put in front in random '
        'pieces, gives the same items and keeps keys apart', () {
      final all = parse(lines);
      for (var seed = 0; seed < 300; seed++) {
        final r = Random(seed);
        final cuts = {
          for (var i = r.nextInt(5); i > 0; i--) r.nextInt(lines.length + 1),
        }.toList()..sort();
        final bounds = [0, ...cuts, lines.length];
        final t = Transcript(AgentKind.codex);
        lines.skip(bounds[bounds.length - 2]).forEach(t.add);
        for (var i = bounds.length - 2; i > 0; i--) {
          t.prepend(lines.sublist(bounds[i - 1], bounds[i]));
          expect(t.keys.toSet(), hasLength(t.items.length), reason: '$seed');
        }
        expect(t.items, all, reason: 'seed $seed');
      }
    });

    test('reading any line again changes nothing', () {
      final all = parse(lines);
      for (var seed = 0; seed < 100; seed++) {
        final r = Random(seed);
        final replayed = <String>[];
        for (final (i, line) in lines.indexed) {
          replayed.add(line);
          if (r.nextInt(3) == 0) replayed.add(lines[r.nextInt(i + 1)]);
        }
        expect(parse(replayed), all, reason: 'seed $seed');
      }
    });
  });
}
