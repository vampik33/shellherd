/// The shared transcript core, reading Claude Code's lines, against the
/// ClaudeTranscript it replaced (test/support/claude_transcript_oracle.dart).
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

import '../support/claude_transcript_oracle.dart';
import '../support/fake_transcripts.dart';

/// [keys] with the number of their transcript, in the keys of records
/// without a uuid, left out: it differs between two transcripts.
List<Object> _keys(List<Object> keys) => [
  for (final key in keys)
    if (key case (int _, final int number, final int at)) (number, at) else key,
];

void main() {
  final fixture = File('test/herdr/fixtures/claude_transcript.jsonl')
      .readAsLinesSync();

  /// A random line: fixture lines, records that repeat, results of calls
  /// made or not, and lines that are no record.
  String randomLine(Random r) => switch (r.nextInt(8)) {
    0 => fixture[r.nextInt(fixture.length)],
    1 => claudeUser(
      'p${r.nextInt(9)}',
      uuid: r.nextBool() ? 'u${r.nextInt(20)}' : null,
    ),
    2 => claudeAssistant([
      claudeToolUse('t${r.nextInt(12)}', 'Bash', {'command': 'c'}),
    ], uuid: r.nextBool() ? 'a${r.nextInt(20)}' : null),
    3 => claudeUser([
      claudeToolResult('t${r.nextInt(12)}', 'out${r.nextInt(3)}'),
    ], uuid: r.nextBool() ? 'r${r.nextInt(20)}' : null),
    4 => claudeAssistant([claudeText('reply ${r.nextInt(5)}')]),
    5 => claudeUser('[Request interrupted by user]'),
    6 => 'not a record',
    _ => fixture[fixture.length - 1 - r.nextInt(min(5, fixture.length))],
  };

  test('the fixture reads the same, items and keys', () {
    final want = ClaudeTranscriptOracle();
    final got = Transcript(AgentKind.claude);
    fixture.forEach(want.add);
    fixture.forEach(got.add);
    expect(got.items, want.items);
    expect(_keys(got.keys), _keys(want.keys));
  });

  test('random lines, added and put in front in random pieces, read the '
      'same', () {
    for (var seed = 0; seed < 1000; seed++) {
      final r = Random(seed);
      final lines = [for (var i = r.nextInt(50); i > 0; i--) randomLine(r)];
      final cuts = {
        for (var i = r.nextInt(4); i > 0; i--) r.nextInt(lines.length + 1),
      }.toList()..sort();
      final bounds = [0, ...cuts, lines.length];
      final want = ClaudeTranscriptOracle();
      final got = Transcript(AgentKind.claude);
      final last = lines.skip(bounds[bounds.length - 2]);
      last.forEach(want.add);
      last.forEach(got.add);
      for (var i = bounds.length - 2; i > 0; i--) {
        final piece = lines.sublist(bounds[i - 1], bounds[i]);
        expect(got.prepend(piece), want.prepend(piece), reason: '$seed');
        expect(got.items, want.items, reason: 'seed $seed');
        expect(_keys(got.keys), _keys(want.keys), reason: 'seed $seed');
      }
    }
  });
}
