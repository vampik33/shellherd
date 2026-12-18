import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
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

  test('the agents the app starts, by their names for people', () {
    expect({for (final p in AgentProgram.values) p.name: p.label}, {
      'claude': 'Claude Code',
      'codex': 'Codex',
      'opencode': 'OpenCode',
    });
  });

  test('each kind with a chat is started by the program of its name', () {
    for (final kind in AgentKind.values) {
      expect(kind.program.name, kind.name);
      expect(kind.label, kind.program.label);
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
