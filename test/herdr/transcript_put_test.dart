import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

/// Version [v] of message [m]: a reply, and from version 1 on a tool call
/// that gets its result from version 2 on.
ParsedLine version(int m, int v) => (
  uuid: 'm$m',
  events: [
    ItemEvent(ChatReply('m$m v$v')),
    if (v >= 1)
      ToolEvent(
        ChatTool(id: 't$m', name: 'read', summary: 's', input: 'i'),
      ),
    if (v >= 2) ResultEvent('t$m', ToolResult('r$v', isError: false)),
  ],
);

/// The oracle: each message in its last version, in the order they first
/// came, read into a new transcript.
Transcript fresh(List<(int, int)> puts) {
  final last = <int, int>{};
  for (final (m, v) in puts) {
    last[m] = v;
  }
  final t = Transcript(AgentKind.opencode);
  for (final MapEntry(key: m, value: v) in last.entries) {
    t.addParsed(version(m, v));
  }
  return t;
}

void main() {
  test('a message read again takes the place of the one before', () {
    final t = Transcript(AgentKind.opencode)
      ..putParsed(version(1, 0))
      ..putParsed(version(2, 0));
    final before = t.keys;
    t.putParsed(version(1, 2));
    expect(t.items, [
      const ChatReply('m1 v2'),
      const ChatTool(
        id: 't1',
        name: 'read',
        summary: 's',
        input: 'i',
        result: ToolResult('r2', isError: false),
      ),
      const ChatReply('m2 v0'),
    ]);
    expect(t.keys.first, before.first, reason: 'its first item keeps its key');
    expect(t.keys.last, before.last, reason: 'another keeps its key');
  });

  test('a message read again after earlier ones went in front', () {
    final t = Transcript(AgentKind.opencode)..putParsed(version(3, 0));
    t.prependParsed([version(1, 0), version(2, 0)]);
    t.putParsed(version(2, 1));
    expect(t.items.whereType<ChatReply>(), [
      const ChatReply('m1 v0'),
      const ChatReply('m2 v1'),
      const ChatReply('m3 v0'),
    ]);
  });

  test('without the records kept it cannot replace', () {
    final t = Transcript(AgentKind.opencode)..dropRecords();
    expect(() => t.putParsed(version(1, 0)), throwsStateError);
  });

  test('any order of versions gives the transcript of the last ones', () {
    final random = Random(5);
    for (var run = 0; run < 400; run++) {
      final puts = [
        for (var i = random.nextInt(30); i > 0; i--)
          (random.nextInt(6), random.nextInt(3)),
      ];
      final t = Transcript(AgentKind.opencode);
      for (final (m, v) in puts) {
        t.putParsed(version(m, v));
      }
      final oracle = fresh(puts);
      expect(t.items, oracle.items, reason: '$puts');
      expect(t.keys, oracle.keys, reason: '$puts');
      // Idempotent: the same versions again change nothing.
      final items = t.items;
      for (final (m, v) in puts.reversed.toSet().toList().reversed) {
        if (puts.lastWhere((p) => p.$1 == m) == (m, v)) {
          t.putParsed(version(m, v));
        }
      }
      expect(t.items, items, reason: '$puts');
    }
  });
}
