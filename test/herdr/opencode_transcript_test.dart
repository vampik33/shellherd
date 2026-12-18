import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/opencode_transcript.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

/// The messages of a page as OpenCode 2.5.1 sent it: the newest first.
List<Map<String, Object?>> fixture(String name) =>
    ((jsonDecode(File('test/herdr/fixtures/$name').readAsStringSync())
                as Map<String, Object?>)['data']!
            as List)
        .cast<Map<String, Object?>>();

/// The chat of [newestFirst], read oldest first.
List<ChatItem> chatOf(List<Map<String, Object?>> newestFirst) {
  final t = Transcript(AgentKind.opencode);
  for (final m in newestFirst.reversed) {
    t.add(jsonEncode(m));
  }
  return t.items;
}

List<ChatItem> itemsOf(Map<String, Object?> message) => [
  for (final e in parseOpenCodeMessage(message)!.events)
    switch (e) {
      ItemEvent(:final item) => item,
      ToolEvent(:final tool) => tool,
      ResultEvent(:final id, :final result) => ChatNote('result $id: $result'),
    },
];

Map<String, Object?> assistant(List<Object?> content, {Object? error}) => {
  'id': 'msg_1',
  'type': 'assistant',
  'content': content,
  'error': ?error,
};

void main() {
  group('a turn OpenCode 2.5.1 stored', () {
    test('the prompt, the tool call with its result, and the reply', () {
      expect(chatOf(fixture('opencode_messages.json')), [
        const ChatPrompt('read the note'),
        const ChatTool(
          id: 'msg_2882bf05b001HF06YteZH4YMz4/call_e338b590',
          name: 'read',
          summary: '/tmp/oc-spike/work/note.txt',
          input: '{\n  "path": "/tmp/oc-spike/work/note.txt"\n}',
          result: ToolResult(
            'Read file /tmp/oc-spike/work/note.txt, lines 1-1\n1: spike file',
            isError: false,
          ),
        ),
        const ChatReply('Stub reply: done.'),
      ]);
    });

    test('a question it waits on is a call without a result', () {
      final messages = fixture('opencode_blocked.json');
      final items = chatOf(messages);
      final question = items.last as ChatTool;
      expect(question.name, 'question');
      expect(question.summary, 'Pick one?');
      expect(question.result, isNull);
      expect(
        items.whereType<ChatPrompt>().length,
        messages.where((m) => m['type'] == 'user').length,
      );
      expect(items.whereType<ChatNote>(), isEmpty, reason: 'idle is no note');
    });
  });

  group('parseOpenCodeMessage', () {
    test('a prompt, and one without text', () {
      expect(itemsOf({'id': 'm', 'type': 'user', 'text': ' hi \n'}), [
        const ChatPrompt('hi'),
      ]);
      final empty = parseOpenCodeMessage({'id': 'm', 'type': 'user'})!;
      expect(empty.uuid, 'm');
      expect(empty.events, isEmpty);
    });

    test('a ! command and its output', () {
      expect(
        itemsOf({
          'id': 'm',
          'type': 'shell',
          'command': 'ls',
          'status': 'exited',
          'output': {'output': '\x1b[1ma\x1b[0m\nb\n', 'cursor': 0},
        }),
        [const ChatPrompt('! ls'), const ChatNote('a\nb')],
      );
    });

    test('thinking and text in their order', () {
      expect(
        itemsOf(
          assistant([
            {'type': 'reasoning', 'text': 'hmm'},
            {'type': 'text', 'text': 'done'},
            {'type': 'reasoning', 'text': '  '},
          ]),
        ),
        [const ChatThinking('hmm'), const ChatReply('done')],
      );
    });

    test('a failed call has its error, and a failed reply a note', () {
      expect(
        itemsOf(
          assistant(
            [
              {
                'type': 'tool',
                'id': 'c1',
                'name': 'shell',
                'state': {
                  'status': 'error',
                  'input': {'command': 'false', 'description': 'Fail'},
                  'error': {'type': 'x', 'message': 'exit 1'},
                  'content': [
                    {'type': 'text', 'text': 'out'},
                  ],
                },
              },
            ],
            error: {'type': 'api', 'message': 'rate limited'},
          ),
        ),
        [
          const ChatTool(id: 'msg_1/c1', name: 'shell', summary: 'Fail', input: 'false'),
          ChatNote(
            'result msg_1/c1: ${const ToolResult('exit 1\nout', isError: true)}',
          ),
          const ChatNote('rate limited'),
        ],
      );
    });

    test('a call whose input still streams shows it as text', () {
      expect(
        itemsOf(
          assistant([
            {
              'type': 'tool',
              'id': 'c1',
              'name': 'write',
              'state': {'status': 'streaming', 'input': '{"path": "a'},
            },
          ]),
        ),
        [
          const ChatTool(
            id: 'msg_1/c1',
            name: 'write',
            summary: '{"path": "a',
            input: '{"path": "a',
          ),
        ],
      );
    });

    test('a summary once done or failed, nothing while it runs', () {
      Map<String, Object?> compaction(String status) => {
        'id': 'm',
        'type': 'compaction',
        'status': status,
        'reason': 'auto',
        'error': {'type': 'x', 'message': 'too long'},
      };
      expect(itemsOf(compaction('completed')), [summarizedNote]);
      expect(itemsOf(compaction('running')), isEmpty);
      expect(itemsOf(compaction('failed')), [
        const ChatNote('Summarizing failed: too long'),
      ]);
    });

    test('what it does not know adds nothing', () {
      for (final type in ['idle', 'synthetic', 'system', 'agent-switched', 'x']) {
        expect(itemsOf({'id': 'm', 'type': type, 'text': 'secret'}), isEmpty);
      }
      expect(
        itemsOf(
          assistant([
            {'type': 'image', 'url': 'x'},
            {'type': 'tool', 'id': 'c', 'state': {}},
            'not a part',
          ]),
        ),
        isEmpty,
      );
    });

    test('a line that is no message with an id is no record', () {
      for (final line in ['', 'x', '[]', '{"type":"user"}', '{"id":3}', '{"id":""}']) {
        expect(parseOpenCodeLine(line), isNull, reason: line);
      }
    });

    test('a long result is cut', () {
      final [_, result as ChatNote] = itemsOf(
        assistant([
          {
            'type': 'tool',
            'id': 'c',
            'name': 'read',
            'state': {
              'status': 'completed',
              'input': {'path': 'f'},
              'content': [
                {'type': 'text', 'text': 'x' * (toolTextCap * 2)},
              ],
            },
          },
        ]),
      );
      expect(result.text.length, lessThan(toolTextCap + 100));
    });

    test('any JSON reads without a throw, keyed by its id when it has one', () {
      final random = Random(11);
      Object? value(int depth) => switch (random.nextInt(depth > 3 ? 5 : 8)) {
        0 => null,
        1 => random.nextBool(),
        2 => random.nextInt(100) - 50,
        3 => ['', 'x', 'msg_1', 'text', 'tool', 'completed', 'error'][random.nextInt(7)],
        4 => random.nextDouble(),
        5 => [for (var i = random.nextInt(4); i > 0; i--) value(depth + 1)],
        _ => {
          for (var i = random.nextInt(5); i > 0; i--)
            ['id', 'type', 'content', 'state', 'text', 'name', 'input', 'status',
                'output', 'error', 'message', 'command'][random.nextInt(12)]:
                value(depth + 1),
        },
      };
      for (var i = 0; i < 3000; i++) {
        final message = {
          'id': random.nextBool() ? 'msg_$i' : value(3),
          'type': ['user', 'assistant', 'shell', 'compaction', 'skill', 'x'][random.nextInt(6)],
          for (var j = random.nextInt(5); j > 0; j--)
            ['content', 'text', 'command', 'output', 'error', 'status', 'name'][random.nextInt(7)]:
                value(1),
        };
        final parsed = parseOpenCodeLine(jsonEncode(message));
        final id = message['id'];
        if (id is String && id.isNotEmpty) {
          expect(parsed?.uuid, id, reason: '$message');
        } else {
          expect(parsed, isNull, reason: '$message');
        }
      }
    });
  });

  group('openCodeToolSummary', () {
    test('the field that says what the call does', () {
      expect(openCodeToolSummary('read', {'path': 'a.txt', 'limit': 3}), 'a.txt');
      expect(openCodeToolSummary('shell', {'command': 'ls\n-l'}), 'ls');
      expect(openCodeToolSummary('grep', {'pattern': 'x', 'path': 'p'}), 'x');
      expect(openCodeToolSummary('other', {'n': 3, 'q': ' first '}), 'first');
      expect(openCodeToolSummary('other', null), '');
    });
  });
}
