import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/agent_programs.dart';

/// herdr-app programs.rs `AGENTS_FIRST`.
const _first = [
  'claude',
  'codex',
  'pi',
  'opencode',
  'cursor',
  'copilot',
  'amp',
  'gemini',
  'grok',
];

/// The oracle: herdr-app's `load` and `startable` written out plainly,
/// over a table that is known to be valid.
List<AgentProgram> _naive(Map<String, Map<String, Object?>> mine) {
  final names = <String, String?>{};
  final runs = <String, List<String>>{};
  for (final a in builtInAgents) {
    names[a.key] = a.label;
    runs[a.key] = a.run;
  }
  mine.forEach((key, e) {
    final name = e['name'] as String?;
    if (name != null) names[key] = name;
    names.putIfAbsent(key, () => null);
    final run = (e['run'] as List?)?.cast<String>() ?? const [];
    if (run.isNotEmpty) runs[key] = run;
  });
  final keys = runs.keys.where((k) => runs[k]!.isNotEmpty).toList();
  int rank(String k) => _first.contains(k) ? _first.indexOf(k) : _first.length;
  int bytes(String a, String b) {
    final x = utf8.encode(a), y = utf8.encode(b);
    for (var i = 0; i < min(x.length, y.length); i++) {
      if (x[i] != y[i]) return x[i] - y[i];
    }
    return x.length - y.length;
  }

  keys.sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : bytes(a, b));
  return [for (final k in keys) AgentProgram(k, names[k] ?? k, runs[k]!)];
}

void main() {
  group('herdrAppAgents', () {
    test('without a file of the user\'s, the built-in agents', () {
      expect(herdrAppAgents(null), builtInAgents);
      expect(herdrAppAgents('{}'), builtInAgents);
      expect(herdrAppAgents('{"programs": {}}'), builtInAgents);
    });

    test('the built-in ones in the order of the Herdr app\'s menus', () {
      expect([for (final a in builtInAgents) a.key], [
        ..._first,
        'antigravity',
        'crush',
        'dsh-tui',
        'goose',
        'hermes',
        'kimi',
        'kiro',
        'omp',
        'pig',
        'qoder',
      ]);
    });

    test("the Herdr app's examples: another run, and an agent of one's own", () {
      final agents = herdrAppAgents('''
        { "programs": {
            "claude": { "run": ["my-claude"] },
            "claude-alt": { "name": "Claude (alt)", "icon": "icons/claude.svg",
                            "run": ["my-claude-alt"] },
            "lazygit": { "name": "Git", "tile": "#f05032" } },
          "shells": ["xonsh"], "interpreters": ["pipx"] }''');
      expect(
        agents.first,
        const AgentProgram('claude', 'Claude Code', ['my-claude']),
      );
      expect(
        agents,
        contains(
          const AgentProgram('claude-alt', 'Claude (alt)', ['my-claude-alt']),
        ),
      );
      // After the ones picked first, by key; a program without run is none.
      expect(
        [for (final a in agents) a.key].skip(_first.length).take(2),
        ['antigravity', 'claude-alt'],
      );
      expect(agents.where((a) => a.key == 'lazygit'), isEmpty);
      expect(agents, hasLength(builtInAgents.length + 1));
    });

    test('a name alone renames, an empty run keeps the one there was, and an '
        'agent without a name is called by its key', () {
      final agents = herdrAppAgents(
        '{"programs": {"codex": {"name": "OpenAI", "run": []}, '
        '"amp": {"name": null, "tint": null, "unknown": [1]}, '
        '"x-agent": {"run": ["x"]}}, "other": 1}',
      );
      expect(
        agents[1],
        const AgentProgram('codex', 'OpenAI', ['codex', '--no-daemon']),
      );
      expect(agents.firstWhere((a) => a.key == 'amp').label, 'Amp');
      expect(agents.last, const AgentProgram('x-agent', 'x-agent', ['x']));
    });

    test('a file serde refuses counts for nothing, as in the Herdr app', () {
      for (final bad in [
        '',
        'not json',
        '{"programs": {}} trailing',
        '[]',
        '"x"',
        'null',
        '{"programs": null}',
        '{"programs": []}',
        '{"programs": {"a": null}}',
        '{"programs": {"a": ["x"]}}',
        '{"programs": {"a": {"run": null}}}',
        '{"programs": {"a": {"run": "x"}}}',
        '{"programs": {"a": {"run": ["x", 1]}}}',
        '{"programs": {"a": {"run": ["x"], "name": 3}}}',
        '{"programs": {"a": {"run": ["x"], "tint": "yes"}}}',
        '{"programs": {"a": {"run": ["x"], "icon": 1}}}',
        '{"programs": {"a": {"run": ["x"], "tile": true}}}',
        '{"programs": {"a": {"run": ["x"], "color": []}}}',
        '{"programs": {"a": {"run": ["x"], "match": "x"}}}',
        '{"programs": {"a": {"run": ["x"], "match": null}}}',
        '{"programs": {"a": {"run": ["x"]}}, "shells": "bash"}',
        '{"programs": {"a": {"run": ["x"]}}, "shells": null}',
        '{"programs": {"a": {"run": ["x"]}}, "interpreters": [1]}',
      ]) {
        expect(herdrAppAgents(bad), builtInAgents, reason: bad);
      }
    });

    test("keys go by Rust's order of their UTF-8 bytes, not UTF-16's", () {
      final agents = herdrAppAgents(
        jsonEncode({
          'programs': {
            '\u{10000}': {'run': ['a']},
            '\u{E000}': {'run': ['b']},
          },
        }),
      );
      expect(
        [for (final a in agents.skip(builtInAgents.length)) a.key],
        ['\u{E000}', '\u{10000}'],
      );
    });

    group('property', () {
      const keys = [
        'claude', 'codex', 'pi', 'grok', 'goose', 'qoder', 'zed', 'aider',
        'a', 'B', 'é', '', 'x y', 'claude ', 'Claude',
      ];
      const words = ['a', 'my agent', '--flag', '', "it's", 'ł€😀', 'claude'];

      Map<String, Map<String, Object?>> randomTable(Random rnd) => {
        for (var i = rnd.nextInt(6); i > 0; i--)
          keys[rnd.nextInt(keys.length)]: {
            if (rnd.nextBool())
              'name': rnd.nextInt(4) == 0 ? null : words[rnd.nextInt(words.length)],
            if (rnd.nextInt(3) > 0)
              'run': [
                for (var j = rnd.nextInt(3); j > 0; j--)
                  words[rnd.nextInt(words.length)],
              ],
            if (rnd.nextBool()) 'match': ['m'],
            if (rnd.nextBool()) 'tint': rnd.nextBool(),
            if (rnd.nextBool()) 'unknown': {'k': 1},
          },
      };

      test("a valid table gives what herdr-app's merge does", () {
        for (var seed = 0; seed < 1000; seed++) {
          final rnd = Random(seed);
          final mine = randomTable(rnd);
          final text = jsonEncode({
            'programs': mine,
            if (rnd.nextBool()) 'shells': ['xonsh'],
          });
          expect(herdrAppAgents(text), _naive(mine), reason: 'seed $seed: $text');
        }
      });

      test('the result, written as a programs.json, gives itself again', () {
        for (var seed = 0; seed < 500; seed++) {
          final first = herdrAppAgents(
            jsonEncode({'programs': randomTable(Random(seed))}),
          );
          final again = herdrAppAgents(
            jsonEncode({
              'programs': {
                for (final a in first) a.key: {'name': a.label, 'run': a.run},
              },
            }),
          );
          expect(again, first, reason: 'seed $seed');
        }
      });

      test('every agent has a run, and each key is there once', () {
        for (var seed = 0; seed < 500; seed++) {
          final agents = herdrAppAgents(
            jsonEncode({'programs': randomTable(Random(seed))}),
          );
          expect(agents.every((a) => a.run.isNotEmpty), isTrue);
          expect({for (final a in agents) a.key}, hasLength(agents.length));
        }
      });

      test('one field of a wrong type anywhere makes it the built-in table', () {
        const wrong = <Object?>[1, true, 'x', null, <Object?>[], {'a': 1}];
        const fields = ['name', 'run', 'match', 'tint', 'icon', 'tile', 'color'];
        bool fits(String field, Object? v) => switch (field) {
          'run' || 'match' => v is List && v.isEmpty,
          'tint' => v == null || v is bool,
          _ => v == null || v is String,
        };
        for (var seed = 0; seed < 500; seed++) {
          final rnd = Random(seed);
          final mine = randomTable(rnd);
          final field = fields[rnd.nextInt(fields.length)];
          final value = wrong[rnd.nextInt(wrong.length)];
          if (fits(field, value)) continue;
          mine.putIfAbsent('zed', () => {'run': ['z']})[field] = value;
          expect(
            herdrAppAgents(jsonEncode({'programs': mine})),
            builtInAgents,
            reason: 'seed $seed: $field = $value',
          );
        }
      });
    });
  });

  group('herdrAgents', () {
    test("are the built-in ones herdr has a kind of, keyed by herdr's kind, "
        'with the program herdr runs for it', () {
      // herdr src/detect/mod.rs `agent_label`, `interactive_agent_executable`.
      const herdrKind = {
        'claude': ('claude', 'claude'),
        'codex': ('codex', 'codex'),
        'pi': ('pi', 'pi'),
        'opencode': ('opencode', 'opencode'),
        'cursor': ('cursor', 'cursor-agent'),
        'copilot': ('copilot', 'copilot'),
        'amp': ('amp', 'amp'),
        'gemini': ('gemini', 'gemini'),
        'grok': ('grok', 'grok'),
        'antigravity': ('agy', 'agy'),
        'hermes': ('hermes', 'hermes'),
        'kimi': ('kimi', 'kimi'),
        'kiro': ('kiro', 'kiro-cli'),
        'omp': ('omp', 'omp'),
        'qoder': ('qodercli', 'qodercli'),
      };
      expect(herdrAgents, [
        for (final a in builtInAgents)
          if (herdrKind[a.key] case (final kind, final program))
            AgentProgram(kind, a.label, [program, ...a.run.skip(1)]),
      ]);
    });
  });
}
