import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/agent_programs.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';

void main() {
  test('herdr kinds and herdr-core app names map to their kind', () {
    expect(AgentKind.of('claude'), AgentKind.claude);
    expect(AgentKind.of(claudeCodeApp), AgentKind.claude);
    expect(AgentKind.of('codex'), AgentKind.codex);
    expect(AgentKind.of(openCodeApp), AgentKind.opencode);
  });

  test('any other agent, or none, has no kind', () {
    for (final agent in [
      null,
      '',
      'pi',
      'OpenCode',
      'Claude',
      'CODEX',
      'claude-code-x',
      ' codex',
    ]) {
      expect(AgentKind.of(agent), isNull, reason: '$agent');
    }
  });

  test('each kind with a chat has an agent of its name in both tables, '
      'started by the program of its name', () {
    for (final kind in AgentKind.values) {
      for (final table in [builtInAgents, herdrAgents]) {
        final agent = table.singleWhere((a) => a.key == kind.name);
        expect(agent.program, kind.name);
        expect(agent.label, kind.label);
      }
    }
  });

  test('agents are equal by key, label and run', () {
    expect(AgentProgram('a', 'A', ['a', 'x']), AgentProgram('a', 'A', ['a', 'x']));
    expect(
      AgentProgram('a', 'A', ['a', 'x']).hashCode,
      AgentProgram('a', 'A', ['a', 'x']).hashCode,
    );
    for (final other in [
      AgentProgram('b', 'A', ['a', 'x']),
      AgentProgram('a', 'B', ['a', 'x']),
      AgentProgram('a', 'A', ['a']),
      AgentProgram('a', 'A', ['a', 'y']),
    ]) {
      expect(AgentProgram('a', 'A', ['a', 'x']) == other, isFalse, reason: '$other');
    }
  });

  test('sessions are the same when kind and id are', () {
    const TranscriptSession a = (kind: AgentKind.claude, id: 's1');
    const TranscriptSession b = (kind: AgentKind.claude, id: 's1');
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a == (kind: AgentKind.codex, id: 's1'), isFalse);
    expect(a == (kind: AgentKind.claude, id: 's2'), isFalse);
  });

  test('a Claude Code, Codex or OpenCode session id has a transcript', () {
    AgentSession session(String agent, String kind) => AgentSession.fromJson({
      'source': 's',
      'agent': agent,
      'kind': kind,
      'value': 'abc',
    });
    expect(session('claude', 'id').transcript, (
      kind: AgentKind.claude,
      id: 'abc',
    ));
    expect(session('claude', 'path').transcript, isNull);
    expect(session('codex', 'id').transcript, (
      kind: AgentKind.codex,
      id: 'abc',
    ));
    expect(session('codex', 'path').transcript, isNull);
    expect(session('opencode', 'id').transcript, (
      kind: AgentKind.opencode,
      id: 'abc',
    ));
    expect(session('pi', 'id').transcript, isNull);
  });
}
