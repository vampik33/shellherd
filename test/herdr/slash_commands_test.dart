import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/slash_commands.dart';
import 'package:shellherd/ssh/ssh_exec.dart';
import 'package:yaml/yaml.dart';

import '../support/poll.dart';

/// A record of the command's output.
String _rec(String kind, String path, [String content = '']) => [
  '$slashMarker$kind $path',
  if (content.isNotEmpty)
    for (final l in content.split('\n')) '| $l',
].join('\n');

String _json(Object? value) => switch (value) {
  final String s => '"$s"',
  final Map<String, Object?> m =>
    '{${m.entries.map((e) => '"${e.key}": ${_json(e.value)}').join(', ')}}',
  final List<Object?> l => '[${l.map(_json).join(', ')}]',
  _ => '$value',
};

String _plugins(Map<String, List<Map<String, Object?>>> plugins) => _rec(
  'plugins',
  '/c/plugins/installed_plugins.json',
  _json({'version': 2, 'plugins': plugins}),
);

String _settings(String kind, Map<String, bool> enabled) =>
    _rec(kind, '/x/$kind.json', _json({'enabledPlugins': enabled}));

List<String> _names(List<SlashCommand> commands) => [
  for (final c in commands) c.name,
];

/// A PATH whose `realpath` is busybox's, which takes no `--`, with a
/// `bin` made in [dir]; null where busybox is missing.
Future<String?> _busyboxRealpathPath(Directory dir) async {
  final which = await Process.run('sh', ['-c', 'command -v busybox']);
  if (which.exitCode != 0) return null;
  final bin = Directory('${dir.path}/bin')..createSync();
  Link('${bin.path}/realpath').createSync((which.stdout as String).trim());
  return '${bin.path}:${Platform.environment['PATH']}';
}

/// The shells here to run a command with, each as its argv before `-c`:
/// sh, and dash, bash and busybox sh where they are.
Future<List<List<String>>> _shells() async => [
  ['sh'],
  for (final shell in [
    ['dash'],
    ['bash'],
    ['busybox', 'sh'],
  ])
    if ((await Process.run('sh', [
          '-c',
          'command -v ${shell.first}',
        ])).exitCode ==
        0)
      shell,
];

void main() {
  group('parseFrontmatter', () {
    test('plain, quoted and folded values', () {
      expect(
        parseFrontmatter(
          'description: Write it\n'
          'argument-hint: "[what] (default: all)"\n'
          'name: x',
        ),
        {
          'description': 'Write it',
          'argument-hint': '[what] (default: all)',
          'name': 'x',
        },
      );
      expect(parseFrontmatter('description: >\n  two\n  lines\nother: 1'), {
        'description': 'two lines\n',
      });
    });

    test('a YAML list is its items in brackets', () {
      expect(parseFrontmatter('argument-hint: [file]'), {
        'argument-hint': '[file]',
      });
      expect(parseFrontmatter('argument-hint: [a, b]'), {
        'argument-hint': '[a] [b]',
      });
    });

    test('YAML that does not parse is read line by line', () {
      expect(
        parseFrontmatter(
          "argument-hint: [pr] [priority]\ndescription: 'Fix it'",
        ),
        {'argument-hint': '[pr] [priority]', 'description': 'Fix it'},
      );
    });

    test('no mapping, no keys', () {
      expect(parseFrontmatter(''), isEmpty);
      expect(parseFrontmatter('- a\n- b'), isEmpty);
    });

    test('a nested list or a map gives no value', () {
      expect(parseFrontmatter('argument-hint: [[a, b], c]'), isEmpty);
      expect(parseFrontmatter('description: {a: b}'), isEmpty);
    });

    String chained(int n, String tail, {String a = 'a', bool name = true}) {
      // Each anchor is a list of two aliases of the one before.
      final b = StringBuffer(name ? 'name: ok\n' : '')
        ..writeln('${a}0: &${a}0 [x]');
      for (var i = 1; i <= n; i++) {
        b.writeln('$a$i: &$a$i [*$a${i - 1}, *$a${i - 1}]');
      }
      return '$b${tail.replaceAll('LAST', '$a$n')}';
    }

    test('a key that is a collection or an alias takes no time', () {
      // package:yaml hashes each key deeply: twice per key nested in a key,
      // and through every alias. Each of these took seconds.
      final bombs = {
        'explicit key': chained(21, '? *LAST\n: x\n'),
        'alias key': chained(21, '*LAST : x\n'),
        'flow key': chained(21, '[*LAST]: x\n'),
        'tagged key': chained(21, '!!seq [*LAST]: x\n'),
        'alias key in a flow map': chained(21, 'x: {*LAST : 1}\n'),
        'nested alias key': chained(21, 'x:\n  *LAST : 1\n'),
        'alias key in a sequence': chained(21, 'x:\n  - *LAST : 1\n'),
        'alias after a JSON-like key': chained(21, '? {"k":*LAST}\n: x\n'),
        'nested flow keys': 'name: ok\nx: ${'{' * 14}a: 1${'}' * 14}\n',
        'nested explicit keys': 'name: ok\n${'? ' * 13}[x]\n',
        // Not YAML's cost but that of the parse that looks for such keys.
        'hashes after a bracket': 'name: ok\nx: ]${'#' * 16000}\n',
        'hashes after an alias': 'name: ok\nx: *a${'#' * 16000}\n',
        'compact key in a flow sequence': chained(21, 'x: [?[*LAST]]\n'),
        'nested compact keys': 'name: ok\nx: [${'?[' * 14}a${']' * 15}\n',
        'brackets and hashes in a comment': 'name: ok\nx: y #${']#' * 8000}\n',
      };
      for (final MapEntry(key: what, value: text) in bombs.entries) {
        final watch = Stopwatch()..start();
        final front = parseFrontmatter(text);
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)), reason: what);
        expect(front['name'], 'ok', reason: what);
      }
    });

    test('a command with a question, tool patterns and a list stays YAML', () {
      expect(
        parseFrontmatter(
          'description: >\n'
          '  Commit? Stage and commit\n'
          '  the changes.\n'
          'allowed-tools: Bash(git add:*), Bash(git commit:*)\n'
          'argument-hint: [message]',
        ),
        {
          'description': 'Commit? Stage and commit the changes.\n',
          'argument-hint': '[message]',
        },
      );
    });

    test('an alias of a scalar as a key keeps the frontmatter YAML', () {
      expect(
        parseFrontmatter(
          'a: &n other\n'
          '*n : x\n'
          'user-invocable: false # background only\n'
          'description: >-\n'
          '  folded',
        ),
        {'user-invocable': 'false', 'description': 'folded'},
      );
    });

    test('brackets nested 8000 deep take no time to look at', () {
      for (final (open, close) in [
        ('[', ']'),
        ('{a: ', '}'),
        ('[{a: ', '}]'),
      ]) {
        final text = 'description: ok\nx: ${open * 8000}1${close * 8000}\n';
        final watch = Stopwatch()..start();
        expect(yamlHasCollectionKey(text), isNull, reason: open);
        // The parse took 0.7 s for 8000 [ before the bracket count.
        expect(
          watch.elapsed,
          lessThan(const Duration(milliseconds: 100)),
          reason: open,
        );
      }
    });

    test(
      'brackets nested deep in a quoted value only read it line by line',
      () {
        final value = '${'[' * 100}x';
        expect(parseFrontmatter('description: "$value"\nname: ok'), {
          'description': value,
          'name': 'ok',
        });
      },
    );

    test('nesting too deep is read line by line, in no time', () async {
      final text = 'description: ok\nx: ${'[' * 8000}${']' * 8000}\n';
      // In an isolate like the one the commands are parsed in, whose
      // stack this nesting overflows. Timed there: the spawn is no part of
      // the parse, and takes long with the whole suite running.
      final (front, took) = await Isolate.run(() {
        final watch = Stopwatch()..start();
        return (parseFrontmatter(text), watch.elapsed);
      });
      expect(took, lessThan(const Duration(seconds: 1)));
      expect(front, {'description': 'ok'});
    });

    test('property: the walk finds exactly the keys that are collections or '
        'their aliases', () {
      final random = Random(11);
      for (var round = 0; round < 500; round++) {
        var n = 0; // every scalar differs, so no plain key repeats
        // Each anchor, and whether it is on a scalar.
        final anchors = <String, bool>{};
        var collectionKey = false;
        // An alias of a scalar as a key can repeat a key: loadYaml then
        // fails on the duplicate, which is not the walk's to judge.
        var scalarAliasKey = false;
        String scalar() {
          final s = 's${n++}';
          if (random.nextInt(4) > 0) return s;
          anchors[s] = true;
          return '&$s $s';
        }

        String anchored(String collection) {
          if (random.nextInt(4) > 0) return collection;
          final a = 'c${n++}';
          anchors[a] = false;
          return '&$a $collection';
        }

        late String Function(int depth) node;
        String key(int depth) {
          final r = random.nextInt(8);
          if (r == 0 && anchors.isNotEmpty) {
            final a = anchors.keys.elementAt(random.nextInt(anchors.length));
            if (anchors[a]!) {
              scalarAliasKey = true;
            } else {
              collectionKey = true;
            }
            return '*$a ';
          }
          if (r == 1 && depth > 0) {
            collectionKey = true;
            return '[${node(depth - 1)}]';
          }
          if (r == 2 && depth > 0) {
            collectionKey = true;
            return '{${scalar()}: ${node(depth - 1)}}';
          }
          return scalar();
        }

        node = (depth) {
          switch (depth == 0 ? 0 : random.nextInt(7)) {
            case 1:
              final items = List.generate(
                random.nextInt(3),
                (_) => node(depth - 1),
              );
              return anchored('[${items.join(', ')}]');
            case 2:
              final entries = List.generate(
                random.nextInt(3),
                (_) => '${key(depth)}: ${node(depth - 1)}',
              );
              return anchored('{${entries.join(', ')}}');
            case 3: // a pair in a sequence, with an explicit key
              return '[? ${key(depth)} : ${node(depth - 1)}]';
            case 4: // its compact form, with no value
              collectionKey = true;
              return '[?[${node(depth - 1)}]]';
            case 5 when anchors.isNotEmpty:
              return '*${anchors.keys.elementAt(random.nextInt(anchors.length))}';
            default:
              return scalar();
          }
        };
        final lines = [
          for (var i = 1 + random.nextInt(5); i > 0; i--)
            switch (random.nextInt(4)) {
              0 => '? ${key(3)}\n: ${node(3)}',
              1 => '${key(3)}: ${node(3)}',
              _ => '${scalar()}: ${node(3)}',
            },
        ];
        final text = '${lines.join('\n')}\n';
        expect(yamlHasCollectionKey(text), collectionKey, reason: text);
        if (!collectionKey && !scalarAliasKey) {
          expect(() => loadYaml(text), returnsNormally, reason: text);
        }
      }
    });

    test('property: random frontmatter takes no time, and its keys come back', () {
      final random = Random(7);
      String pick(List<String> from) => from[random.nextInt(from.length)];
      String word() => String.fromCharCodes(
        List.generate(1 + random.nextInt(8), (_) => 97 + random.nextInt(26)),
      );
      // Quoted, so YAML and the line fallback read the same value.
      String quoted() {
        const chars = 'ab {}[]?*:#&!,-';
        final text = String.fromCharCodes(
          List.generate(
            1 + random.nextInt(20),
            (_) => chars.codeUnitAt(random.nextInt(chars.length)),
          ),
        ).trim();
        return text.isEmpty ? 'x' : text;
      }

      String noise(int i) {
        final depth = 1 + random.nextInt(16);
        return pick([
          'n$i: 12\n',
          'n$i: [p, q]\n',
          'n$i: &k$i [p, q]\nm$i: *k$i\n',
          'n$i: {k: v}\n',
          'n$i: ${'{' * depth}a: 1${'}' * depth}\n',
          'n$i: ${'[' * depth}a${']' * depth}\n',
          '${'? ' * depth}[n$i]\n',
          'n$i: [${'?[' * depth}a${']' * (depth + 1)}\n',
          chained(
            5 + random.nextInt(17),
            '*LAST : n$i\n',
            a: 'a${i}_',
            name: false,
          ),
        ]);
      }

      for (var round = 0; round < 300; round++) {
        final name = word();
        final description = quoted();
        final hint = quoted();
        final entries = [
          'name: $name\n',
          "description: '$description'\n",
          'argument-hint: "$hint"\n',
          for (var i = random.nextInt(4); i > 0; i--) noise(i),
        ]..shuffle(random);
        final text = entries.join();
        final watch = Stopwatch()..start();
        final front = parseFrontmatter(text);
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)), reason: text);
        expect(front['name'], name, reason: text);
        expect(front['description'], description, reason: text);
        expect(front['argument-hint'], hint, reason: text);
      }
    });

    test('nesting that overflows the stack drops only its value', () async {
      // 16 KiB on one line, as much as one read brings, overflows the
      // stack of an isolate like the one the commands are parsed in.
      for (final deep in ['[' * 16000, '[' * 8000 + ']' * 8000]) {
        final text = 'argument-hint: [file]\ndescription: $deep';
        final front = await Isolate.run(() => parseFrontmatter(text));
        expect(front, containsPair('argument-hint', '[file]'));
      }
    });

    test('aliases make no long value, and take no time', () {
      // Each level is a list of ten aliases of the one before: 10^9 items.
      final yaml = StringBuffer(
        'a: &a [${List.filled(10, 'xxxxxxxxxx').join(', ')}]\n',
      );
      for (var i = 1; i <= 8; i++) {
        final before = i == 1 ? 'a' : 'b${i - 1}';
        yaml.writeln('b$i: &b$i [${List.filled(10, '*$before').join(', ')}]');
      }
      yaml
        ..writeln('s: &s ${'y' * 100}')
        ..writeln('flat: &flat [${List.filled(500, '*s').join(', ')}]')
        ..writeln('unused: *b8')
        ..writeln('description: *b8')
        ..writeln('argument-hint: *flat');
      final watch = Stopwatch()..start();
      final front = parseFrontmatter('$yaml');
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(front.keys, ['argument-hint']);
      expect(front['argument-hint']!.length, lessThanOrEqualTo(1000));
      expect(front['argument-hint'], startsWith('[${'y' * 100}] [y'));
    });
  });

  group('parseSlashCommands', () {
    test('skills, the user\'s before the project\'s, then commands, then '
        'plugins; each by name; one per name', () {
      final out = [
        'banner from .bashrc',
        _rec('user-command', '/c/commands/zeta.md', 'description: user zeta'),
        _rec('user-command', '/c/commands/dup.md', 'description: user dup'),
        _rec('user-skill', '/c/skills/alpha/SKILL.md', 'description: skill'),
        _rec(
          'project-command',
          '/p/.claude/commands/dup.md',
          'description: project dup',
        ),
        _rec('project-skill', '/p/.claude/skills/b/SKILL.md'),
        _settings('user-settings', {'tool@market': true}),
        _plugins({
          'tool@market': [
            {'scope': 'user', 'installPath': '/c/plugins/cache/m/tool/1'},
          ],
        }),
        _rec(
          'plugin',
          '/c/plugins/cache/m/tool/1/commands/run.md',
          'argument-hint: [x]',
        ),
      ].join('\n');
      final commands = parseSlashCommands(out, cwd: '/p');
      expect(_names(commands), ['alpha', 'b', 'dup', 'zeta', 'tool:run']);
      expect(commands[2].description, 'user dup');
      expect(commands.last.argumentHint, '[x]');
    });

    test('of the same name, the user\'s skill wins over the project\'s, and '
        'a skill over a command', () {
      final out = [
        _rec('project-command', '/p/.claude/commands/a.md', 'description: pc'),
        _rec('user-command', '/c/commands/a.md', 'description: uc'),
        _rec(
          'project-skill',
          '/p/.claude/skills/a/SKILL.md',
          'description: ps',
        ),
        _rec('user-skill', '/c/skills/a/SKILL.md', 'description: us'),
        _rec('project-command', '/p/.claude/commands/b.md', 'description: pc'),
        _rec('user-command', '/c/commands/b.md', 'description: uc'),
        _rec(
          'project-skill',
          '/p/.claude/skills/b/SKILL.md',
          'description: ps',
        ),
        _rec('project-command', '/p/.claude/commands/c.md', 'description: pc'),
        _rec('user-command', '/c/commands/c.md', 'description: uc'),
      ].join('\n');
      expect(parseSlashCommands(out, cwd: '/p'), const [
        SlashCommand('a', description: 'us'),
        SlashCommand('b', description: 'ps'),
        SlashCommand('c', description: 'uc'),
      ]);
    });

    test('a skill is named by its frontmatter, else its directory; one the '
        'user cannot invoke is left out', () {
      final out = [
        _rec('user-skill', '/c/skills/dir/SKILL.md', 'name: named'),
        _rec('user-skill', '/c/skills/other/SKILL.md', 'name: has space'),
        _rec(
          'user-skill',
          '/c/skills/hidden/SKILL.md',
          'user-invocable: false',
        ),
        _rec('user-skill', '/c/skills/x/README.md'),
      ].join('\n');
      expect(_names(parseSlashCommands(out)), ['named', 'other']);
    });

    test('braces in a folded description and a tool pattern keep the '
        'frontmatter YAML', () {
      final out = [
        _rec(
          'user-skill',
          '/c/skills/diff/SKILL.md',
          'description: >-\n'
              '  Show the diff of {path}.\n'
              'allowed-tools: Bash(git diff *)',
        ),
        _rec(
          'user-skill',
          '/c/skills/bg/SKILL.md',
          'description: >-\n'
              '  Runs on {path}.\n'
              'allowed-tools: Bash(git diff *)\n'
              'user-invocable: false # background only',
        ),
      ].join('\n');
      expect(parseSlashCommands(out), const [
        SlashCommand('diff', description: 'Show the diff of {path}.'),
      ]);
    });

    test('fallback frontmatter keeps background-only skills hidden', () {
      final out = [
        for (final (name, value) in [
          ('hidden', 'false'),
          ('quoted', '"false"'),
          ('visible', 'true'),
          ('literal', 'false#literal'),
        ])
          _rec(
            'user-skill',
            '/c/skills/$name/SKILL.md',
            '# ${'[' * 65}\nuser-invocable: $value # comment',
          ),
      ].join('\n');
      expect(
        _names(parseSlashCommands(out)),
        unorderedEquals(['visible', 'literal']),
      );
    });

    test('a malformed YAML directive drops nothing but its own values', () {
      final out = [
        _rec('user-skill', '/c/skills/a/SKILL.md', 'description: one'),
        _rec(
          'user-skill',
          '/c/skills/b/SKILL.md',
          '%YAML 1.99999999999999999999999\n---\ndescription: two',
        ),
        _rec('user-skill', '/c/skills/c/SKILL.md', 'description: three'),
      ].join('\n');
      final commands = parseSlashCommands(out);
      expect(_names(commands), ['a', 'b', 'c']);
      expect(commands.first.description, 'one');
      expect(commands.last.description, 'three');
    });

    test('names Claude Code does not take are dropped', () {
      final out = [
        _rec('user-command', '/c/commands/ok.md'),
        _rec('user-command', '/c/commands/has space.md'),
        _rec('user-command', '/c/commands/-dash.md'),
        _rec('user-command', '/c/commands/notes.txt'),
        _rec('user-command', 'nopath'),
        '${slashMarker}nospace',
        _rec('unknown-kind', '/c/commands/what.md'),
      ].join('\n');
      expect(_names(parseSlashCommands(out)), ['ok']);
    });

    test('a command is named from the "/./" that starts its path under '
        'commands/', () {
      final out = [
        _rec('user-command', '/c/commands/./sub/deep.md'),
        // A "/./" in the config directory comes before the one that counts.
        _rec('user-command', '/h/./c/commands/./top.md'),
        _rec('project-command', '/p/.claude/commands/./a/b/c.md'),
        _rec('user-command', '/c/commands/./sub/notes.txt'),
        // Claude Code names one at the top by the directory.
        _rec('user-command', '/c/commands/./SKILL.md'),
      ].join('\n');
      expect(_names(parseSlashCommands(out)), [
        'commands',
        'sub:deep',
        'top',
        'a:b:c',
      ]);
    });

    test('a long or multi-line description becomes one short line', () {
      final long = 'word ' * 100;
      final out = _rec(
        'user-command',
        '/c/commands/a.md',
        'description: |\n  line one\n  line two\nargument-hint: $long',
      );
      final c = parseSlashCommands(out).single;
      expect(c.description, 'line one line two');
      expect(c.argumentHint.length, 100);
      expect(c.argumentHint, endsWith('…'));
    });

    group('plugins', () {
      final files = [
        _rec('plugin', '/i/a/commands/go.md'),
        _rec('plugin', '/i/a/skills/s/SKILL.md', 'description: d'),
        _rec('plugin', '/i/a/agents/no.md'),
        _rec('plugin', '/i/b/commands/go.md'),
        _rec('plugin', '/i/old/commands/stale.md'),
      ];
      final installed = _plugins({
        'a@m': [
          {'scope': 'user', 'installPath': '/i/a/'},
        ],
        'b@m': [
          {'scope': 'project', 'projectPath': '/work/p', 'installPath': '/i/b'},
        ],
      });

      final bothOn = _settings('user-settings', {'a@m': true, 'b@m': true});

      List<String> names(List<String> settings, {String? cwd}) => _names(
        parseSlashCommands(
          [...settings, installed, ...files].join('\n'),
          cwd: cwd,
        ),
      );

      test('commands and skills under an install path, named after the '
          'plugin; other files and old versions are not', () {
        expect(names([bothOn]), ['a:go', 'a:s']);
      });

      test('a SKILL.md at the top of its commands/ is all that counts there '
          'and below; another plugin goes on', () {
        final out = [
          bothOn,
          installed,
          _rec('plugin', '/i/a/commands/./SKILL.md'),
          _rec('plugin', '/i/a/commands/./go.md'),
          _rec('plugin', '/i/a/commands/./sub/deep.md'),
          _rec('plugin', '/i/a/commands/./sub/SKILL.md'),
          _rec('plugin', '/i/b/commands/./sub/deep.md'),
        ].join('\n');
        expect(_names(parseSlashCommands(out, cwd: '/work/p')), [
          'a:commands',
          'b:sub:deep',
        ]);
      });

      test('a plugin no settings file enables does not count', () {
        expect(names(const []), isEmpty);
        expect(
          names([
            _settings('user-settings', {'b@m': true}),
          ]),
          isEmpty,
        );
      });

      test('a project plugin counts in its project and below it', () {
        expect(names([bothOn], cwd: '/work/p'), ['a:go', 'a:s', 'b:go']);
        expect(names([bothOn], cwd: '/work/p/sub'), ['a:go', 'a:s', 'b:go']);
        expect(names([bothOn], cwd: '/work/px'), ['a:go', 'a:s']);
      });

      test('local settings over project settings over the user\'s', () {
        expect(
          names([
            _settings('user-settings', {'a@m': false}),
          ]),
          isEmpty,
        );
        expect(
          names([
            _settings('user-settings', {'a@m': false}),
            _settings('project-settings', {'a@m': true}),
          ]),
          ['a:go', 'a:s'],
        );
        expect(
          names([
            _settings('user-settings', {'a@m': true}),
            _settings('project-settings', {'a@m': true}),
            _settings('local-settings', {'a@m': false}),
          ]),
          isEmpty,
        );
      });

      test('broken JSON enables nothing and lists no plugins', () {
        expect(
          _names(
            parseSlashCommands(
              [
                _rec(
                  'user-settings',
                  '/c/settings.json',
                  '{"enabledPlugins": ',
                ),
                installed,
                ...files,
              ].join('\n'),
            ),
          ),
          isEmpty,
        );
        expect(
          _names(
            parseSlashCommands(
              [
                bothOn,
                _rec('plugins', '/c/plugins/installed_plugins.json', '[1, 2'),
                ...files,
              ].join('\n'),
            ),
          ),
          isEmpty,
        );
      });
    });

    test('random output never throws, and gives only names Claude Code '
        'takes, once each', () {
      final random = Random(11);
      const pieces = [
        slashMarker,
        'user-command ',
        'user-skill ',
        'plugin ',
        'plugins ',
        '/c/commands/',
        '/i/a/skills/x/SKILL.md',
        '/i/a/commands/y.md',
        'SKILL.md',
        '.md',
        '| ',
        '| name: ',
        '| description: "',
        '| argument-hint: [',
        '| {"plugins": {"a@m": [{"installPath": "/i/a"}]}}',
        '\n',
        ' ',
        ':',
        '---',
        'é',
        '\u0000',
      ];
      for (var round = 0; round < 2000; round++) {
        final out = StringBuffer();
        for (var i = random.nextInt(40); i > 0; i--) {
          out.write(pieces[random.nextInt(pieces.length)]);
        }
        final commands = parseSlashCommands('$out', cwd: '/p');
        for (final c in commands) {
          expect(slashCommandName.hasMatch(c.name), isTrue, reason: '$out');
          expect(c.description, isNot(contains('\n')));
          expect(c.argumentHint, isNot(contains('\n')));
        }
        expect(_names(commands).toSet().length, commands.length);
      }
    });

    test('round trip: random commands, written as the command prints them, '
        'parse back', () {
      final random = Random(5);
      const letters = 'abcdefghijklmnopqrstuvwxyz0123456789-_';
      String word([int max = 8]) => [
        for (var i = 0; i < 1 + random.nextInt(max); i++)
          letters[random.nextInt(letters.length)],
      ].join();
      String text() =>
          [for (var i = 0; i < random.nextInt(4); i++) 'w${word()}'].join(' ');
      for (var round = 0; round < 300; round++) {
        // A skill wins over a command of the same name, the first of each
        // kind over the next.
        final commands = <String, SlashCommand>{};
        final skills = <String, SlashCommand>{};
        final out = <String>[];
        for (var i = random.nextInt(10); i > 0; i--) {
          final name = 'c${word()}';
          final skill = random.nextBool();
          final description = text();
          final hint = random.nextBool() ? '[${word()}]' : '';
          final front = [
            if (description.isNotEmpty)
              random.nextBool()
                  ? 'description: $description'
                  : 'description: "$description"',
            if (hint.isNotEmpty) 'argument-hint: "$hint"',
          ].join('\n');
          out.add(
            skill
                ? _rec('user-skill', '/c/skills/$name/SKILL.md', front)
                : _rec('user-command', '/c/commands/$name.md', front),
          );
          (skill ? skills : commands).putIfAbsent(
            name,
            () => SlashCommand(
              name,
              description: description,
              argumentHint: hint,
            ),
          );
        }
        final expected = {...commands, ...skills};
        final parsed = parseSlashCommands(out.join('\n'));
        expect(
          {for (final c in parsed) c.name: c},
          expected,
          reason: out.join('\n'),
        );
      }
    });
  });

  group('slashCommandsCommand', () {
    test('passes an absolute cwd as one argument, and no other', () {
      expect(
        slashCommandsCommand("/w/it's here"),
        endsWith(r" sh '/w/it'\''s here'"),
      );
      for (final cwd in [null, 'rel/dir', r'/w/back\slash', '/w/new\nline']) {
        expect(slashCommandsCommand(cwd), endsWith("' sh"), reason: '$cwd');
      }
    });

    test('the script has no backslash inside quotes, where fish reads it', () {
      // shQuote's own '\'' puts one outside quotes.
      expect(
        slashCommandsCommand(null).replaceAll(r"'\''", ''),
        isNot(contains(r'\')),
      );
    });

    group('run by sh', () {
      late Directory root;
      late Directory config;
      late Directory home;

      void put(String path, String content) => File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync(content);

      setUp(() async {
        root = await Directory.systemTemp.createTemp('shellherd-slash-');
        config = Directory('${root.path}/config')..createSync();
        home = Directory('${root.path}/home')..createSync();
      });
      tearDown(() => root.delete(recursive: true));

      Future<List<SlashCommand>> run(String? cwd) async {
        final r = await Process.run(
          'sh',
          ['-c', slashCommandsCommand(cwd)],
          environment: {'CLAUDE_CONFIG_DIR': config.path, 'HOME': home.path},
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return parseSlashCommands(r.stdout as String, cwd: usableSlashCwd(cwd));
      }

      test('finds commands, skills and enabled plugins, and project ones up '
          'to the home directory', () async {
        final c = config.path;
        put(
          '$c/commands/mine.md',
          '---\ndescription: Mine\nargument-hint: [x]\n---\nbody\n',
        );
        put('$c/commands/sub/deep.md', '---\ndescription: deep\n---\n');
        put('$c/commands/nofront.md', 'just a body\n');
        put('$c/skills/sk/SKILL.md', '---\nname: skill\n---\n');
        final plugin = '${root.path}/plugins/tool';
        put('$plugin/commands/go.md', '---\ndescription: go\n---\n');
        put('$plugin/skills/learn/SKILL.md', '---\n---\n');
        final off = '${root.path}/plugins/off';
        put('$off/commands/no.md', '');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
              'off@m': [
                {'scope': 'user', 'installPath': off},
              ],
            },
          }),
        );
        put(
          '$c/settings.json',
          '{"enabledPlugins": {"tool@m": true, "off@m": false}}',
        );
        // Above the home directory: not read.
        put('${root.path}/.claude/commands/above.md', '');
        put('${home.path}/.claude/commands/homedir.md', '');
        final project = "${home.path}/my project/it's/sub";
        put(
          '${home.path}/my project/.claude/commands/proj.md',
          '---\ndescription: "Proj"\n---\n',
        );
        put(
          '$project/.claude/skills/here/SKILL.md',
          '---\ndescription: here\n---\n',
        );

        final commands = await run(project);
        expect(_names(commands), [
          'skill',
          'here',
          'mine',
          'nofront',
          'sub:deep',
          'proj',
          'tool:go',
          'tool:learn',
        ]);
        expect(
          commands[2],
          const SlashCommand('mine', description: 'Mine', argumentHint: '[x]'),
        );
        // Without a cwd, nothing of the project.
        expect(_names(await run(null)), [
          'skill',
          'mine',
          'nofront',
          'sub:deep',
          'tool:go',
          'tool:learn',
        ]);
      });

      test('a path with a newline starts no record of its own, under each '
          'shell', () async {
        final c = config.path;
        final plugin = '${root.path}/plugins/evil';
        put('$plugin/commands/go.md', '');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'evil@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"evil@m": false}}');
        final project = '${home.path}/p';
        // Its frontmatter would be the content of forged local settings.
        put(
          '$project/.claude/skills/a\n${slashMarker}local-settings x/SKILL.md',
          '---\n{"enabledPlugins": {"evil@m": true}}\n---\n',
        );
        // A backslash and an n, which dash's echo would print as a newline.
        put(
          '$project/.claude/skills/c\\n${slashMarker}local-settings x/SKILL.md',
          '---\n{"enabledPlugins": {"evil@m": true}}\n---\n',
        );
        put('$project/.claude/skills/b/SKILL.md', '---\n---\n');
        for (final shell in await _shells()) {
          final r = await Process.run(
            shell.first,
            [...shell.skip(1), '-c', slashCommandsCommand(project)],
            environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path},
          );
          expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
          final out = r.stdout as String;
          expect(
            out,
            isNot(contains('\n${slashMarker}local-settings')),
            reason: '$shell',
          );
          // The skill with a backslash has no name Claude Code takes.
          expect(_names(parseSlashCommands(out, cwd: project)), [
            'b',
          ], reason: '$shell');
        }
      });

      test("a plugin's manifest names its commands and more skills, under "
          'each shell', () async {
        final c = config.path;
        final tool = '${root.path}/plugins/tool';
        put(
          '$tool/.claude-plugin/plugin.json',
          _json({
            'commands': ['./cmds', './single/one.md'],
            'skills': ['.', './more'],
          }),
        );
        put('$tool/commands/old.md', '');
        put('$tool/cmds/a.md', '---\ndescription: a\n---\n');
        put('$tool/cmds/sub/b.md', '');
        put('$tool/single/one.md', '');
        put('$tool/single/two.md', '');
        put('$tool/skills/s1/SKILL.md', '---\n---\n');
        put('$tool/more/s2/SKILL.md', '---\n---\n');
        put('$tool/SKILL.md', '---\nname: whole\n---\n');
        final mapped = '${root.path}/plugins/mapped';
        put(
          '$mapped/.claude-plugin/plugin.json',
          _json({
            'commands': {
              'go': {'source': './x/go.md', 'description': 'Map'},
              'about': {'content': 'Explain it.', 'argumentHint': '[a]'},
            },
          }),
        );
        put('$mapped/commands/old.md', '');
        put('$mapped/x/go.md', '---\nargument-hint: [g]\n---\n');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': tool},
              ],
              'mapped@m': [
                {'scope': 'user', 'installPath': mapped},
              ],
            },
          }),
        );
        put(
          '$c/settings.json',
          '{"enabledPlugins": {"tool@m": true, "mapped@m": true}}',
        );
        for (final shell in await _shells()) {
          Future<String> sh(String command) async {
            final r = await Process.run(
              shell.first,
              [...shell.skip(1), '-c', command],
              environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path},
            );
            expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
            return r.stdout as String;
          }

          final first = await sh(slashCommandsCommand(null));
          final paths = claudePluginPaths(first);
          final out = '$first\n${await sh(claudePluginPathsCommand(paths))}';
          expect(parseSlashCommands(out), const [
            SlashCommand('mapped:about', argumentHint: '[a]'),
            SlashCommand('mapped:go', description: 'Map', argumentHint: '[g]'),
            SlashCommand('tool:a', description: 'a'),
            SlashCommand('tool:one'),
            SlashCommand('tool:s1'),
            SlashCommand('tool:s2'),
            SlashCommand('tool:sub:b'),
            SlashCommand('tool:whole'),
          ], reason: '$shell');
        }
      });

      test("a manifest's paths count only where they lie in the plugin with "
          'links resolved, under each shell', () async {
        final c = config.path;
        final tool = '${root.path}/plugins/tool';
        final out = '${root.path}/outside';
        void link(String path, String target) =>
            Link(path)..createSync(target, recursive: true);
        put('$out/cmds/x.md', '');
        put('$out/file.md', '');
        put('$out/skills/s/SKILL.md', '---\n---\n');
        put('$out/SKILL.md', '---\nname: whole\n---\n');
        put('$out/src.md', '---\ndescription: out\n---\n');
        put(
          '$tool/.claude-plugin/plugin.json',
          _json({
            'commands': [
              './linked-dir',
              './linked.md',
              './via/x.md',
              './inner-alias',
              './real/one.md',
            ],
            'skills': ['./linked-skills', './more', './root-link'],
          }),
        );
        link('$tool/linked-dir', '$out/cmds');
        link('$tool/linked.md', '$out/file.md');
        link('$tool/via', '$out/cmds');
        // A link that stays in the plugin counts.
        put('$tool/real/one.md', '');
        put('$tool/real/two.md', '');
        link('$tool/inner-alias', '$tool/real');
        link('$tool/linked-skills', '$out/skills');
        put('$tool/more/in/SKILL.md', '---\n---\n');
        link('$tool/more/away', '$out/skills/s');
        Directory('$tool/root-link').createSync(recursive: true);
        link('$tool/root-link/SKILL.md', '$out/SKILL.md');
        final mapped = '${root.path}/plugins/mapped';
        put(
          '$mapped/.claude-plugin/plugin.json',
          _json({
            'commands': {
              'src': {'source': './src.md'},
            },
          }),
        );
        link('$mapped/src.md', '$out/src.md');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': tool},
              ],
              'mapped@m': [
                {'scope': 'user', 'installPath': mapped},
              ],
            },
          }),
        );
        put(
          '$c/settings.json',
          '{"enabledPlugins": {"tool@m": true, "mapped@m": true}}',
        );
        for (final shell in await _shells()) {
          Future<String> sh(String command) async {
            final r = await Process.run(
              shell.first,
              [...shell.skip(1), '-c', command],
              environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path},
            );
            expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
            return r.stdout as String;
          }

          final first = await sh(slashCommandsCommand(null));
          final paths = claudePluginPaths(first);
          final more = await sh(claudePluginPathsCommand(paths));
          final commands = parseSlashCommands('$first\n$more');
          // Nor the map's command whose file lies outside: it does not
          // load.
          expect(_names(commands), [
            'tool:in',
            'tool:one',
            'tool:two',
          ], reason: '$shell');
        }
      });

      test("a manifest's command file linked inside the plugin counts where "
          "realpath is busybox's", () async {
        final path = await _busyboxRealpathPath(root);
        if (path == null) {
          markTestSkipped('no busybox');
          return;
        }
        final c = config.path;
        final tool = '${root.path}/plugins/tool';
        put(
          '$tool/.claude-plugin/plugin.json',
          _json({
            'commands': ['./alias.md'],
          }),
        );
        put('$tool/real/one.md', '');
        Link('$tool/alias.md').createSync('$tool/real/one.md');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': tool},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        Future<String> sh(String command) async {
          final r = await Process.run(
            'sh',
            ['-c', command],
            environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path, 'PATH': path},
          );
          expect(r.exitCode, 0, reason: '${r.stderr}');
          return r.stdout as String;
        }

        final first = await sh(slashCommandsCommand(null));
        final more = await sh(claudePluginPathsCommand(claudePluginPaths(first)));
        expect(_names(parseSlashCommands('$first\n$more')), ['tool:alias']);
      });

      test('a link to a sibling whose name is the plugin\'s and newlines '
          'lies outside, under each shell', () async {
        final c = config.path;
        final tool = '${root.path}/plugins/tool';
        put('$tool\n/x.md', '');
        put('$tool\n/SKILL.md', '---\nname: away\n---\n');
        put(
          '$tool/.claude-plugin/plugin.json',
          _json({
            'commands': ['./cmds'],
            'skills': ['./skills-link'],
          }),
        );
        Link('$tool/cmds').createSync('$tool\n');
        Link('$tool/skills-link').createSync('$tool\n');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': tool},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        for (final shell in await _shells()) {
          Future<String> sh(String command) async {
            final r = await Process.run(
              shell.first,
              [...shell.skip(1), '-c', command],
              environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path},
            );
            expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
            return r.stdout as String;
          }

          final first = await sh(slashCommandsCommand(null));
          final more = await sh(
            claudePluginPathsCommand(claudePluginPaths(first)),
          );
          expect(more, isEmpty, reason: '$shell');
        }
      });

      test('a found name with a newline reads no file its parts name, under '
          'each shell', () async {
        final c = config.path;
        // Relative to the shell's folder, the home folder over SSH.
        put('${home.path}/secret.md', '---\ndescription: leaked\n---\n');
        final tool = '${root.path}/plugins/tool';
        put('$tool/commands/a\nsecret.md', '');
        put('$tool/.claude-plugin/plugin.json', '{"commands": "./cmds"}');
        put('$tool/cmds/a\nsecret.md', '');
        put('$c/commands/b\nsecret.md', '');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': tool},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        for (final shell in await _shells()) {
          Future<String> sh(String command) async {
            final r = await Process.run(
              shell.first,
              [...shell.skip(1), '-c', command],
              environment: {'CLAUDE_CONFIG_DIR': c, 'HOME': home.path},
              workingDirectory: home.path,
            );
            expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
            return r.stdout as String;
          }

          final first = await sh(slashCommandsCommand(null));
          final more = await sh(
            claudePluginPathsCommand(claudePluginPaths(first)),
          );
          expect('$first$more', isNot(contains('leaked')), reason: '$shell');
        }
      });

      test('a command in a subdirectory is named by its path, as Claude '
          'Code does', () async {
        final c = config.path;
        put('$c/commands/a/test.md', '---\ndescription: a\n---\n');
        put('$c/commands/b/test.md', '---\ndescription: b\n---\n');
        put('$c/commands/a/b/c.md', '');
        // Deeper than the read looks.
        put('$c/commands/a/b/c/d.md', '');
        // A name Claude Code does not take.
        put('$c/commands/with space/x.md', '');
        // A directory with a SKILL.md gives only that, named by the
        // directory.
        put('$c/commands/ops/deploy/SKILL.md', '---\ndescription: d\n---\n');
        put('$c/commands/ops/deploy/notes.md', '');
        // Only a plugin's SKILL.md counts in any case.
        put('$c/commands/loud/SKILL.MD', '');
        // Below a SKILL.md, the user's commands go on.
        put('$c/commands/kit/SKILL.md', '');
        put('$c/commands/kit/more/x.md', '');
        // Hidden, a skill or not.
        put('$c/commands/hid/SKILL.md', '---\nuser-invocable: false\n---\n');
        put('$c/commands/quiet.md', '---\nuser-invocable: False\n---\n');
        final plugin = '${root.path}/plugins/tool';
        put('$plugin/commands/db/migrate.md', '');
        put('$plugin/commands/up/Skill.md', '');
        put('$plugin/commands/up/notes.md', '');
        // Below a plugin's SKILL.md, nothing more counts.
        put('$plugin/commands/up/deeper/no.md', '');
        put('$plugin/commands/big/SKILL.MD', '');
        put('$plugin/commands/big/notes.md', '');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        final project = '${home.path}/work';
        put('$project/.claude/commands/front/component.md', '');

        final commands = await run(project);
        expect(_names(commands), [
          'a:b:c',
          'a:test',
          'b:test',
          'kit',
          'kit:more:x',
          'ops:deploy',
          'front:component',
          'tool:big',
          'tool:db:migrate',
          'tool:up',
        ]);
        expect(commands[5].description, 'd');
        expect(commands[1].description, 'a');
        expect(commands[2].description, 'b');
      });

      test("what is beside and below a plugin's SKILL.md, past 2000 files, "
          'does not count against the cap of what is read', () async {
        final c = config.path;
        final plugin = '${root.path}/plugins/tool';
        put('$plugin/commands/big/SKILL.md', '');
        for (var i = 0; i < 1000; i++) {
          put('$plugin/commands/big/n$i.md', '');
        }
        for (var i = 0; i < 1500; i++) {
          put('$plugin/commands/big/ref/r$i.md', '');
        }
        // Hidden ones count, as with find and in Claude Code.
        put('$plugin/commands/.hid/x.md', '');
        put('$plugin/commands/..y.md', '');
        // Below the depth the read looks at: not a skill of the plugin.
        put('$plugin/commands/a/b/c/SKILL.md', '');
        // Beside it: with a read cut short, some come after it.
        final siblings = [for (var i = 10; i < 40; i++) 'go$i'];
        for (final name in siblings) {
          put('$plugin/commands/$name.md', '');
        }
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        expect(_names(await run(null)), [
          'tool:..y',
          'tool:.hid:x',
          'tool:big',
          for (final name in siblings) 'tool:$name',
        ]);
      });

      test("a plugin's links are not followed, as in Claude Code: a link to "
          'a directory above does not fill the cap', () async {
        final c = config.path;
        final plugin = '${root.path}/plugins/tool';
        final runs = [for (var i = 100; i < 250; i++) 'run$i'];
        for (final name in runs) {
          put('$plugin/commands/$name.md', '');
        }
        // Found before the runs; it would list them again, twice.
        Link('$plugin/commands/00-loop').createSync('.');
        put('${root.path}/elsewhere/SKILL.md', '');
        put('${root.path}/elsewhere/linked.md', '');
        Link('$plugin/commands/linked.md')
            .createSync('${root.path}/elsewhere/linked.md');
        // A linked SKILL.md does not make a skill of its directory.
        put('$plugin/commands/sk/x.md', '');
        Link('$plugin/commands/sk/SKILL.md')
            .createSync('${root.path}/elsewhere/SKILL.md');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        expect(_names(await run(null)), [
          for (final name in runs) 'tool:$name',
          'tool:sk:x',
        ]);
      });

      test("a plugin's walk reads no more directories once it found 200 "
          'commands', () async {
        final c = config.path;
        final plugin = '${root.path}/plugins/tool';
        final names = [for (var i = 100; i < 300; i++) 'a$i'];
        for (final name in names) {
          put('$plugin/commands/$name.md', '');
        }
        // After them, and no command in it.
        final subtree = '$plugin/commands/zz';
        for (var i = 0; i < 40; i++) {
          for (var j = 0; j < 10; j++) {
            Directory('$subtree/d$i/e$j').createSync(recursive: true);
          }
        }
        put('$subtree/d0/notes.txt', '');
        put(
          '$c/plugins/installed_plugins.json',
          _json({
            'version': 2,
            'plugins': {
              'tool@m': [
                {'scope': 'user', 'installPath': plugin},
              ],
            },
          }),
        );
        put('$c/settings.json', '{"enabledPlugins": {"tool@m": true}}');
        // A directory read gets a new access time, unless the file system
        // keeps none: then this cannot tell.
        final watched = [subtree, '$subtree/d0', '$subtree/d39/e9'];
        final control = '${root.path}/control';
        Directory(control).createSync();
        DateTime accessed(String path) => FileStat.statSync(path).accessed;
        for (final path in [...watched, control]) {
          final r = Process.runSync('touch', ['-a', '-d', '2000-01-01', path]);
          expect(r.exitCode, 0, reason: '${r.stderr}');
        }
        Directory(control).listSync();
        if (accessed(control).year == 2000) {
          markTestSkipped('the file system keeps no access times');
          return;
        }

        expect(_names(await run(null)), [for (final n in names) 'tool:$n']);
        for (final path in watched) {
          expect(accessed(path).year, 2000, reason: '$path was read');
        }
      });

      test('an empty config directory has no commands', () async {
        expect(await run('/'), isEmpty);
        expect(await run('${root.path}/missing'), isEmpty);
      });
    });
  });

  group('codexSkillsCommand', () {
    test('passes an absolute cwd as one argument, and no other', () {
      expect(
        codexSkillsCommand("/w/it's here"),
        endsWith(r" sh '/w/it'\''s here'"),
      );
      for (final cwd in [null, 'rel/dir', r'/w/back\slash', '/w/new\nline']) {
        expect(codexSkillsCommand(cwd), endsWith("' sh"), reason: '$cwd');
      }
    });

    test('the script has no backslash inside quotes, where fish reads it', () {
      expect(
        codexSkillsCommand(null).replaceAll(r"'\''", ''),
        isNot(contains(r'\')),
      );
    });

    test('codexPluginRootsCommand passes each root as one argument, with no '
        'backslash inside quotes', () {
      expect(
        codexPluginRootsCommand(['/a b', "/it's"]),
        endsWith(r" sh '/a b' '/it'\''s'"),
      );
      expect(
        codexPluginRootsCommand(const ['/x']).replaceAll(r"'\''", ''),
        isNot(contains(r'\')),
      );
      expect(
        codexPluginRootsCommand(const ['/a', r'/b\', '/c\nd', '/e']),
        endsWith(" sh '/a' '/e'"),
        reason: 'fish reads a backslash inside single quotes',
      );
    });

    group('run by sh', () {
      late Directory root;
      late Directory codex;
      late Directory home;

      void put(String path, String content) => File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
      void skill(String dir, {String? name, String? description = 'd'}) => put(
        '$dir/SKILL.md',
        [
          '---',
          if (name != null) 'name: $name',
          if (description != null) 'description: $description',
          '---',
          'body',
        ].join('\n'),
      );

      setUp(() async {
        root = await Directory.systemTemp.createTemp('shellherd-skills-');
        codex = Directory('${root.path}/codex')..createSync();
        home = Directory('${root.path}/home')..createSync();
      });
      tearDown(() => root.delete(recursive: true));

      /// What the lookup reads: [codexSkillsCommand], then
      /// [codexPluginRootsCommand] where [codexPluginRoots] names any.
      Future<List<SlashCommand>> run(
        String? cwd, {
        bool slashAtEnd = false,
        Map<String, String> env = const {},
      }) async {
        Future<String> sh(String command) async {
          final r = await Process.run(
            'sh',
            ['-c', command],
            environment: {
              'CODEX_HOME': slashAtEnd ? '${codex.path}/' : codex.path,
              'HOME': home.path,
              ...env,
            },
          );
          expect(r.exitCode, 0, reason: '${r.stderr}');
          return r.stdout as String;
        }

        var out = await sh(codexSkillsCommand(cwd));
        final roots = codexPluginRoots(out);
        if (roots.isNotEmpty) {
          out = '$out\n${await sh(codexPluginRootsCommand(roots))}';
        }
        return parseCodexSkills(out);
      }

      test('a path with a newline starts no record of its own, under each '
          'shell', () async {
        final c = codex.path;
        final project = '${root.path}/project';
        put('$project/.git/HEAD', 'ref: refs/heads/main\n');
        put(
          '$c/config.toml',
          '[plugins."p@m"]\nenabled = true\n'
              '[projects."$project"]\ntrust_level = "trusted"\n',
        );
        skill('$c/skills/.system/imagegen', name: 'imagegen');
        // A version folder whose name goes on with a forged project
        // config, which the trusted project would trust: its manifest,
        // printed whole, would be its content.
        final v =
            '$c/plugins/cache/m/p/1.0\n${slashMarker}codex-project-config x';
        put(
          '$v/.codex-plugin/plugin.json',
          '[skills.bundled]\nenabled = false',
        );
        // A backslash and an n, which dash's echo would print as a newline.
        put(
          '$c/plugins/cache/m/p/1.1\\n${slashMarker}codex-project-config y'
              '/.codex-plugin/plugin.json',
          '[skills.bundled]\nenabled = false',
        );
        for (final shell in await _shells()) {
          final r = await Process.run(
            shell.first,
            [...shell.skip(1), '-c', codexSkillsCommand(project)],
            environment: {'CODEX_HOME': c, 'HOME': home.path},
          );
          expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
          final out = r.stdout as String;
          expect(
            out,
            isNot(contains('\n${slashMarker}codex-project-config')),
            reason: '$shell',
          );
          expect(_names(parseCodexSkills(out)), ['imagegen'], reason: '$shell');
        }
      });

      test('a found name with a newline reads no file its parts name, under '
          'each shell', () async {
        final c = codex.path;
        // Relative to the shell's folder, the home folder over SSH.
        skill('${home.path}/sub', name: 'leaked');
        skill('$c/skills/d\nsub', name: 'd');
        for (final shell in await _shells()) {
          final r = await Process.run(
            shell.first,
            [...shell.skip(1), '-c', codexSkillsCommand(null)],
            environment: {'CODEX_HOME': c, 'HOME': home.path},
            workingDirectory: home.path,
          );
          expect(r.exitCode, 0, reason: '$shell: ${r.stderr}');
          expect(r.stdout, isNot(contains('leaked')), reason: '$shell');
        }
      });

      test('finds the user\'s, the system\'s and the project\'s skills up to '
          'the root of its repository, as Codex does', () async {
        final c = codex.path;
        skill('$c/skills/mine', name: 'mine', description: 'Mine');
        skill('$c/skills/.system/imagegen', name: '"imagegen"');
        skill('$c/skills/nested/deep', name: 'deep');
        skill('$c/skills/unnamed');
        skill('$c/skills/nodesc', name: 'nodesc', description: null);
        skill('$c/skills/spaced', name: 'has space');
        skill('${root.path}/elsewhere/linked', name: 'linked');
        Link('$c/skills/linked').createSync('${root.path}/elsewhere/linked');
        skill('${home.path}/.agents/skills/agents', name: 'agents');
        final repo = "${root.path}/top/my repo's";
        put('$repo/.git/HEAD', 'ref: refs/heads/main\n');
        skill('${root.path}/top/.agents/skills/above', name: 'above');
        skill('$repo/.agents/skills/atroot', name: 'atroot');
        skill('$repo/.codex/skills/codexdir', name: 'codexdir');
        skill('$repo/sub/.agents/skills/here', name: 'here');
        // The project's skill comes first: it is nearer.
        skill('$repo/sub/.agents/skills/mine2', name: 'mine', description: 'P');
        final cwd = '$repo/sub/deeper';
        Directory(cwd).createSync(recursive: true);

        final skills = await run(cwd);
        expect(_names(skills), [
          'agents',
          'atroot',
          'codexdir',
          'deep',
          'here',
          'imagegen',
          'linked',
          'mine',
          'unnamed',
        ]);
        expect(
          skills.firstWhere((s) => s.name == 'mine'),
          const SlashCommand('mine', description: 'P', sign: r'$'),
        );
        expect(_names(await run(null)), [
          'agents',
          'deep',
          'imagegen',
          'linked',
          'mine',
          'unnamed',
        ]);
      });

      test('skips hidden directories below a skills directory and SKILL.md '
          'links, as Codex does', () async {
        final c = codex.path;
        skill('$c/skills/shown', name: 'shown');
        skill('$c/skills/.hidden/x', name: 'hidden');
        skill('$c/skills/a/.b/deep', name: 'deep');
        skill('$c/skills/.system/imagegen', name: 'imagegen');
        skill('${root.path}/elsewhere/file', name: 'linkedfile');
        Directory('$c/skills/lf').createSync();
        Link('$c/skills/lf/SKILL.md')
            .createSync('${root.path}/elsewhere/file/SKILL.md');
        // A link to a directory is followed.
        skill('${root.path}/elsewhere/dir', name: 'linkeddir');
        Link('$c/skills/ld').createSync('${root.path}/elsewhere/dir');
        skill('${home.path}/.agents/skills/.h/y', name: 'agentshidden');
        // Down to 6 directories below it, as Codex reads.
        skill('$c/skills/1/2/3/4/5/6', name: 'six');
        skill('$c/skills/1/2/3/4/5/6/7', name: 'seven');
        expect(_names(await run(null)), [
          'imagegen',
          'linkeddir',
          'shown',
          'six',
        ]);
      });

      test('SKILL.md links take none of the 200 files read', () async {
        final c = codex.path;
        skill('${root.path}/elsewhere/file', name: 'linked');
        for (var i = 0; i < 300; i++) {
          Directory('$c/skills/l$i').createSync(recursive: true);
          Link('$c/skills/l$i/SKILL.md')
              .createSync('${root.path}/elsewhere/file/SKILL.md');
        }
        // The real skill goes where find comes last, past 200 links.
        final found = await Process.run('find', [
          '-L',
          '$c/skills',
          '-name',
          'SKILL.md',
        ]);
        final last = (found.stdout as String).trim().split('\n').last;
        Link(last).deleteSync();
        skill(File(last).parent.path, name: 'real');
        expect(_names(await run(null)), ['real']);
      });

      test('a .git directory without HEAD is no project root, as in '
          'Codex', () async {
        final top = '${root.path}/top';
        put('$top/.git/HEAD', 'ref: refs/heads/main\n');
        Directory('$top/inner/.git').createSync(recursive: true);
        skill('$top/.agents/skills/above', name: 'above');
        skill('$top/inner/.agents/skills/mid', name: 'mid');
        final cwd = '$top/inner/sub';
        Directory(cwd).createSync(recursive: true);
        expect(_names(await run(cwd)), ['above', 'mid']);
      });

      group('with config.toml', () {
        void config(String toml) => put('${codex.path}/config.toml', toml);
        String plugin(String id, String version) {
          final [name, marketplace] = id.split('@');
          return '${codex.path}/plugins/cache/$marketplace/$name/$version';
        }

        test('plugins on in config.toml, in their active version, as '
            '<plugin>:<skill>', () async {
          final tool = plugin('tool@m', '1.2.0');
          put('$tool/.codex-plugin/plugin.json', '{"name": "toolkit"}');
          skill('$tool/skills/old', name: 'old');
          // 1.10.0 is the higher version, though not as text.
          final newer = plugin('tool@m', '1.10.0');
          put('$newer/.codex-plugin/plugin.json', '{"name": "toolkit"}');
          skill('$newer/skills/hello', name: 'hello');
          // local wins over any number.
          skill('${plugin('loc@m', 'local')}/skills/here', name: 'here');
          skill('${plugin('loc@m', '9.9.9')}/skills/not', name: 'not');
          // A Claude Code plugin's commands, made skills on install.
          final claude = plugin('cl@m', '1.0.0');
          put('$claude/.claude-plugin/plugin.json', '{"name": "claudy"}');
          skill('$claude/.codex-plugin/migrated-command-skills/go', name: 'go');
          // Off, or not in config.toml at all.
          skill('${plugin('off@m', '1.0.0')}/skills/x', name: 'x');
          skill('${plugin('none@m', '1.0.0')}/skills/y', name: 'y');
          config('''
[plugins."tool@m"]
enabled = true

[plugins."loc@m"]
enabled = true

[plugins."cl@m"]
enabled = true

[plugins."off@m"]
enabled = false
''');
          expect(_names(await run(null)), [
            'claudy:go',
            'loc:here',
            'toolkit:hello',
          ]);
        });

        test('the script skips plugins config.toml does not name, so they '
            'take none of the 100 plugin versions it reads', () async {
          for (var i = 0; i < 101; i++) {
            skill('${plugin('p$i@a', '1.0.0')}/skills/s', name: 's');
          }
          skill('${plugin('tool@m', '1.0.0')}/skills/hello', name: 'hello');
          config('[plugins."tool@m"]\nenabled = true\n');
          final r = await Process.run(
            'sh',
            ['-c', codexSkillsCommand(null)],
            environment: {'CODEX_HOME': codex.path, 'HOME': home.path},
          );
          expect(r.exitCode, 0, reason: '${r.stderr}');
          final out = r.stdout as String;
          expect(out, isNot(contains('/cache/a/')));
          expect(_names(parseCodexSkills(out)), ['tool:hello']);
        });

        test('[skills.bundled] turns off Codex\'s own skills; '
            '[[skills.config]] turns skills off by name or path, the later '
            'over the earlier', () async {
          final c = codex.path;
          skill('$c/skills/.system/imagegen', name: 'imagegen');
          skill('$c/skills/byname', name: 'byname');
          skill('$c/skills/again', name: 'again');
          skill('$c/skills/kept', name: 'kept');
          // A path through a link matches the skill's real path.
          skill('${root.path}/elsewhere/real', name: 'linked');
          Link('$c/skills/bylink').createSync('${root.path}/elsewhere/real');
          skill('$c/skills/relative', name: 'relative');
          final tool = plugin('tool@m', '1.0.0');
          skill('$tool/skills/hello', name: 'hello');
          config('''
[plugins."tool@m"]
enabled = true

[skills.bundled]
enabled = false

[[skills.config]]
name = "byname"
enabled = false

[[skills.config]]
name = "again"
enabled = false

[[skills.config]]
name = "again"
enabled = true

[[skills.config]]
path = "${root.path}/elsewhere/real/SKILL.md"
enabled = false

[[skills.config]]
path = "skills/relative/SKILL.md"
enabled = false

[[skills.config]]
name = "toolkit:hello"
enabled = false

[[skills.config]]
name = "tool:hello"
enabled = false
''');
          expect(_names(await run(null)), ['again', 'kept']);
        });

        test("[[skills.config]] paths match a skill's real path where "
            "realpath is busybox's", () async {
          final path = await _busyboxRealpathPath(root);
          if (path == null) {
            markTestSkipped('no busybox');
            return;
          }
          final c = codex.path;
          skill('${root.path}/elsewhere/real', name: 'linked');
          skill('$c/skills/kept', name: 'kept');
          Link('$c/skills/bylink').createSync('${root.path}/elsewhere/real');
          config('''
[[skills.config]]
path = "${root.path}/elsewhere/real/SKILL.md"
enabled = false
''');
          expect(_names(await run(null, env: {'PATH': path})), ['kept']);
        });

        test('[[skills.config]] paths match with ./, .. and // in '
            'them', () async {
          final c = codex.path;
          skill('$c/skills/dot', name: 'dot');
          skill('$c/skills/up', name: 'up');
          skill('$c/skills/slashes', name: 'slashes');
          skill('$c/skills/kept', name: 'kept');
          config('''
[[skills.config]]
path = "./skills/dot/SKILL.md"
enabled = false

[[skills.config]]
path = "../codex/skills/up/SKILL.md"
enabled = false

[[skills.config]]
path = "$c//skills/./slashes/SKILL.md"
enabled = false
''');
          expect(_names(await run(null)), ['kept']);
        });

        test("a plugin's skills count only under the skills roots its "
            'manifest names, or in its migrated commands', () async {
          // Codex reads ./workflows: skills/ is not among its roots.
          final wf = plugin('wf@m', '1.0.0');
          put('$wf/.codex-plugin/plugin.json', '{"skills": "./workflows"}');
          skill('$wf/skills/old', name: 'old');
          skill('$wf/workflows/new', name: 'new');
          skill('$wf/.codex-plugin/migrated-command-skills/go', name: 'go');
          final listed = plugin('listed@m', '1.0.0');
          put(
            '$listed/.codex-plugin/plugin.json',
            '{"skills": ["./other", "./skills/"]}',
          );
          skill('$listed/skills/here', name: 'here');
          // No valid entry: skills/ as by default.
          final bad = plugin('bad@m', '1.0.0');
          put('$bad/.codex-plugin/plugin.json', '{"skills": ["skills", "./"]}');
          skill('$bad/skills/still', name: 'still');
          config('''
[plugins."wf@m"]
enabled = true

[plugins."listed@m"]
enabled = true

[plugins."bad@m"]
enabled = true
''');
          expect(_names(await run(null)), [
            'bad:still',
            'listed:here',
            'wf:go',
            'wf:new',
          ]);
        });

        test("a trusted project's .codex/config.toml counts over "
            "CODEX_HOME's, the nearest over the farther, but not its "
            '[[skills.config]]', () async {
          final c = codex.path;
          skill('$c/skills/.system/imagegen', name: 'imagegen');
          skill('$c/skills/mine', name: 'mine');
          skill('${plugin('tool@m', '1.0.0')}/skills/hello', name: 'hello');
          // On in the project's config only.
          skill('${plugin('proj@m', '1.0.0')}/skills/x', name: 'x');
          final repo = '${root.path}/repo';
          put('$repo/.git/HEAD', 'ref: refs/heads/main\n');
          put('$repo/.codex/config.toml', '''
[skills.bundled]
enabled = false

[plugins."proj@m"]
enabled = true

[[skills.config]]
name = "mine"
enabled = false
''');
          put(
            '$repo/sub/.codex/config.toml',
            '[plugins."tool@m"]\nenabled = false\n',
          );
          config('''
[plugins."tool@m"]
enabled = true

[projects."$repo"]
trust_level = "trusted"
''');
          expect(_names(await run(repo)), ['mine', 'proj:x', 'tool:hello']);
          // sub is trusted by its project's root; its tool@m is nearer.
          expect(_names(await run('$repo/sub')), ['mine', 'proj:x']);
          expect(_names(await run(null)), ['imagegen', 'mine', 'tool:hello']);
        });

        test(
          "an untrusted project's config does not count, though its "
          "skills do; a directory's own entry goes before its root's",
          () async {
            skill('${codex.path}/skills/.system/imagegen', name: 'imagegen');
            final repo = '${root.path}/repo';
            put('$repo/.git/HEAD', 'ref: refs/heads/main\n');
            skill('$repo/.codex/skills/mine', name: 'mine');
            put(
              '$repo/.codex/config.toml',
              '[skills.bundled]\nenabled = false\n',
            );
            put(
              '$repo/sub/.codex/config.toml',
              '[skills.bundled]\nenabled = true\n',
            );
            config('');
            expect(_names(await run(repo)), ['imagegen', 'mine']);
            config('[projects."$repo"]\ntrust_level = "untrusted"\n');
            expect(_names(await run(repo)), ['imagegen', 'mine']);
            config('[projects."$repo"]\ntrust_level = "trusted"\n');
            expect(_names(await run('$repo/sub')), ['imagegen', 'mine']);
            config('''
[projects."$repo"]
trust_level = "trusted"

[projects."$repo/sub"]
trust_level = "untrusted"
''');
            expect(_names(await run('$repo/sub')), ['mine']);
          },
        );

        test('a project is trusted by its directory with links resolved, '
            'and a worktree by its main checkout', () async {
          skill('${codex.path}/skills/.system/imagegen', name: 'imagegen');
          const off = '[skills.bundled]\nenabled = false\n';
          final top = Directory(root.path).resolveSymbolicLinksSync();
          final repo = '$top/real/repo';
          put('$repo/.git/HEAD', 'ref: refs/heads/main\n');
          put('$repo/.codex/config.toml', off);
          Link('$top/link').createSync('$top/real');
          final main = '$top/main';
          put('$main/.git/HEAD', 'ref: refs/heads/main\n');
          put('$main/.git/worktrees/wt/commondir', '../..\n');
          final wt = '$top/wt';
          put('$main/.git/worktrees/wt/gitdir', '$wt/.git\n');
          put('$wt/.git', 'gitdir: $main/.git/worktrees/wt\n');
          put('$wt/.codex/config.toml', off);
          // A .git that names the worktree's git directory, which does not
          // name it back, is not that worktree.
          final forged = '$top/forged';
          put('$forged/.git', 'gitdir: $main/.git/worktrees/wt\n');
          put('$forged/.codex/config.toml', off);
          config('''
[projects."$repo"]
trust_level = "trusted"

[projects."$main"]
trust_level = "trusted"
''');
          expect(await run('$top/link/repo'), isEmpty);
          expect(await run(wt), isEmpty);
          expect(_names(await run(forged)), ['imagegen']);
          config('');
          expect(_names(await run(wt)), ['imagegen']);
        });

        test("a plugin's own skills roots are read by a second command, as "
            'Codex reads them', () async {
          final r = plugin('r@m', '1.0.0');
          put(
            '$r/.codex-plugin/plugin.json',
            '{"skills": ["./workflows", "./skills/deep", "./my flows"]}',
          );
          skill('$r/workflows/w', name: 'w');
          skill('$r/workflows/.h/hid', name: 'hid');
          skill('$r/my flows/s', name: 'spaced');
          skill('$r/skills/k', name: 'k');
          // Six directories below its root, past where skills/ is read to.
          skill('$r/skills/deep/1/2/3/4/5/6', name: 'deepest');
          config('[plugins."r@m"]\nenabled = true\n');
          expect(_names(await run(null)), ['r:deepest', 'r:spaced', 'r:w']);
        });

        test("with a slash at the end of CODEX_HOME, a plugin's own skills "
            'roots still count', () async {
          final r = plugin('r@m', '1.0.0');
          put('$r/.codex-plugin/plugin.json', '{"skills": "./workflows"}');
          skill('$r/workflows/w', name: 'w');
          skill('$r/.codex-plugin/migrated-command-skills/go', name: 'go');
          config('[plugins."r@m"]\nenabled = true\n');
          expect(_names(await run(null, slashAtEnd: true)), ['r:go', 'r:w']);
        });

        test('a carriage return in a project config starts no record, so it '
            'cannot point the plugin read elsewhere; CRLF files still '
            'parse', () async {
          final secret = '${root.path}/secret/m/p/1.0.0';
          skill('$secret/other/s', name: 'stolen');
          final repo = '${root.path}/repo';
          put(
            '$repo/.agents/skills/crlf/SKILL.md',
            '---\r\nname: crlf\r\ndescription: d\r\n---\r\nbody\r\n',
          );
          put(
            '$repo/.codex/config.toml',
            [
              'x = 1',
              '${slashMarker}codex-plugin $secret',
              '${slashMarker}codex-plugin-manifest '
                  '$secret/.codex-plugin/plugin.json',
              '| {"skills": "./other"}',
              '',
            ].join('\r'),
          );
          config('[plugins."p@m"]\nenabled = true\n');
          expect(_names(await run(repo)), ['crlf']);
          config(
            '[plugins."p@m"]\nenabled = true\n\n'
            '[projects."$repo"]\ntrust_level = "trusted"\n',
          );
          expect(_names(await run(repo)), ['crlf']);
        });

        test('a config.toml that does not parse turns nothing off and no '
            'plugin on; a wrong [skills] keeps all skills', () async {
          final c = codex.path;
          skill('$c/skills/.system/imagegen', name: 'imagegen');
          skill('$c/skills/mine', name: 'mine');
          skill('${plugin('tool@m', '1.0.0')}/skills/hello', name: 'hello');
          config('[plugins."tool@m"]\nenabled = true\n[skills\n');
          expect(_names(await run(null)), ['imagegen', 'mine']);
          // An entry without enabled makes Codex drop all of [skills].
          config('''
[plugins."tool@m"]
enabled = true

[skills.bundled]
enabled = false

[[skills.config]]
name = "mine"
''');
          expect(_names(await run(null)), ['imagegen', 'mine', 'tool:hello']);
        });
      });

      test('outside a repository, only the directory itself', () async {
        skill('${root.path}/a/.agents/skills/up', name: 'up');
        skill('${root.path}/a/b/.agents/skills/here', name: 'here');
        expect(_names(await run('${root.path}/a/b')), ['here']);
      });

      test('no skills, or a directory that is gone', () async {
        expect(await run('/'), isEmpty);
        expect(await run('${root.path}/missing'), isEmpty);
      });
    });
  });

  group('OpenCode', () {
    String reply(String body, {int code = 0, String noise = ''}) =>
        '$noise$openCodeCommandsMarker$code\n$body';

    test('its commands in its order, with one line of description; an '
        'entry without a name it takes is left out', () {
      final out = reply(
        '{"location": {"directory": "/w"}, "data": ['
        '{"name": "init", "description": "guided AGENTS.md setup"}, '
        '{"name": "review", "description": "review\\nchanges"}, '
        '{"name": "git/commit"}, {"name": "mcp:ask", "description": 3}, '
        '{"name": "a b"}, {"name": ""}, {"description": "x"}, "junk", '
        '{"name": "init", "description": "again"}]}',
        noise: 'welcome\n\n\n',
      );
      expect(parseOpenCodeCommands(out), const [
        SlashCommand('init', description: 'guided AGENTS.md setup'),
        SlashCommand('review', description: 'review changes'),
        SlashCommand('git/commit'),
        SlashCommand('mcp:ask'),
      ]);
    });

    test('a failed read says what OpenCode said; a reply that is no list '
        'or no reply fails', () {
      expect(
        () => parseOpenCodeCommands(
          reply('\nopencode is not on the PATH or in ~/.opencode/bin', code: 127),
        ),
        throwsA(
          isA<ExecFailed>()
              .having((e) => e.code, 'code', 127)
              .having((e) => e.stderr, 'stderr', contains('not on the PATH')),
        ),
      );
      for (final bad in [
        'nothing',
        '${openCodeCommandsMarker}x\n[]',
        'a$openCodeCommandsMarker' '0\n{"data": []}',
        reply('<html>'),
        reply('{"data": 3}'),
      ]) {
        expect(
          () => parseOpenCodeCommands(bad),
          throwsFormatException,
          reason: bad,
        );
      }
      expect(parseOpenCodeCommands(reply('{"data": []}')), isEmpty);
    });

    test('a list that may lack commands still loading gives them as '
        'incomplete; a failed read stays failed', () {
      expect(
        () => parseOpenCodeCommands(
          '${openCodeCommandsMarker}0 partial\n{"data": [{"name": "init"}]}',
        ),
        throwsA(
          isA<SlashCommandsIncomplete>().having(
            (e) => e.found,
            'found',
            const [SlashCommand('init')],
          ),
        ),
      );
      expect(
        () => parseOpenCodeCommands('${openCodeCommandsMarker}1 partial\nError'),
        throwsA(isA<ExecFailed>()),
      );
      for (final bad in ['0 whole', '0 partial x', ' 0', '0 ']) {
        expect(
          () => parseOpenCodeCommands('$openCodeCommandsMarker$bad\n{"data": []}'),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('random output never throws anything but a failed read, and gives '
        'only names OpenCode takes, once each', () {
      final random = Random(13);
      const pieces = [
        '{"data": [',
        '{"name": "a"}',
        '{"name": "b", "description": "d"}',
        '{"name": "x y"}',
        '{"name": 1}',
        ', ',
        ']}',
        '"',
        '\n',
        'shellherd-opencode-commands ',
        '0',
        ' partial',
        '1',
        'é',
      ];
      for (var round = 0; round < 3000; round++) {
        final out = StringBuffer();
        for (var i = random.nextInt(30); i > 0; i--) {
          out.write(pieces[random.nextInt(pieces.length)]);
        }
        void check(List<SlashCommand> found) {
          for (final c in found) {
            expect(openCodeCommandName.hasMatch(c.name), isTrue, reason: '$out');
            expect(c.description, isNot(contains('\n')));
          }
          expect(_names(found).toSet().length, found.length);
        }

        try {
          check(parseOpenCodeCommands('$out'));
        } on SlashCommandsIncomplete catch (e) {
          check(e.found);
        } on FormatException {
          // No reply, or none that is a list.
        } on ExecFailed {
          // A read that failed.
        }
      }
    });

    test('the lookup runs the command for OpenCode alone, with the folder',
        () async {
      final ran = <String>[];
      final lookup = slashCommandLookupBy((command) async {
        ran.add(command);
        return '$openCodeCommandsMarker' '0\n{"data": [{"name": "review"}]}';
      });
      expect(await lookup(AgentKind.opencode, '/work/api'), const [
        SlashCommand('review'),
      ]);
      expect(ran, [openCodeCommandsCommand('/work/api')]);
    });

    test('a list that may lack commands still loading fails the lookup as '
        'incomplete, with them', () async {
      final lookup = slashCommandLookupBy(
        (command) async =>
            '$openCodeCommandsMarker' '0 partial\n{"data": [{"name": "review"}]}',
      );
      await expectLater(
        lookup(AgentKind.opencode, null),
        throwsA(
          isA<SlashCommandsIncomplete>().having(
            (e) => e.found,
            'found',
            const [SlashCommand('review')],
          ),
        ),
      );
    });

    test('its built-ins that run from the chat, and not those that do not',
        () {
      expect(_names(builtInSlashCommandsOf(AgentKind.opencode)), [
        'compact',
        'new',
        'rename',
      ]);
      expect(menuQuery('/re', AgentKind.opencode), (sign: '/', query: 're'));
      expect(menuQuery(r'$x', AgentKind.opencode), isNull);
    });

    test('the command takes the folder as one argument and the location '
        'query as another; a folder it cannot take, neither', () {
      expect(
        openCodeCommandsCommand("/w/it's here"),
        endsWith(
          r" sh '/w/it'\''s here' '?location%5Bdirectory%5D=%2Fw%2Fit%27s+here'",
        ),
      );
      for (final cwd in [null, 'rel', r'/w/back\slash', '/w/new\nline']) {
        expect(
          openCodeCommandsCommand(cwd),
          endsWith(" sh '' ''"),
          reason: '$cwd',
        );
      }
      expect(
        openCodeCommandsCommand(null).replaceAll(r"'\''", ''),
        isNot(contains(r'\')),
        reason: 'fish reads a backslash inside single quotes',
      );
    });

    group('run by sh, with a stand-in opencode', () {
      late Directory dir;
      setUp(() async {
        dir = await Directory.systemTemp.createTemp('shellherd-oc-cmd-');
        Directory('${dir.path}/work').createSync();
        Directory('${dir.path}/tmp').createSync();
        File('${dir.path}/commands').writeAsStringSync(
          '{"data": [{"name": "review", "description": "review changes"}]}',
        );
      });
      tearDown(() async {
        // A stand-in server outlives the command for a moment and still
        // writes to the log as it ends, which would race the deletion.
        final log = File('${dir.path}/log');
        final pids = [
          if (log.existsSync())
            for (final l in log.readAsLinesSync())
              if (l.startsWith('pid ')) l.substring(4),
        ];
        await eventually(
          () async => pids.every(
            (pid) => Process.runSync('kill', ['-0', pid]).exitCode != 0,
          ),
          'the stand-in servers to end',
        );
        await dir.delete(recursive: true);
      });

      String? find(String program) {
        final r = Process.runSync('sh', ['-c', 'command -v $program']);
        return r.exitCode == 0 ? (r.stdout as String).trim() : null;
      }

      /// A PATH of [shell] as `sh`, the tools the command uses, and a
      /// stand-in `opencode`: its server prints its address unless
      /// [serves] is false, and lives until its stdin closes; its plugins
      /// show from the [pluginsAt]th ask, its MCP servers stop connecting
      /// at the [mcpAt]th; its command list fails with [listFails], hangs
      /// until the server ends with [listHangs], and is another each read
      /// before the [listAt]th.
      String bin(
        String shell, {
        bool opencode = true,
        bool serves = true,
        int pluginsAt = 3,
        int mcpAt = 1,
        int listAt = 1,
        bool listFails = false,
        bool listHangs = false,
        bool ignoresEof = false,
      }) {
        final bin = Directory('${dir.path}/bin')..createSync();
        for (final tool in [
          'mktemp', 'mkfifo', 'od', 'tr', 'sed', 'head', 'sleep', 'rm', 'cat',
          'cmp', 'mv',
        ]) {
          Link('${bin.path}/$tool').createSync(find(tool)!);
        }
        Link('${bin.path}/sh').createSync(shell);
        if (opencode) {
          final d = dir.path;
          // Until the server ends, as a request to a server does.
          final hang = listHangs
              ? 'while kill -0 "\$(sed -n "s/^pid //p" "$d/log")" 2>/dev/null; '
                    'do sleep 0.1; done'
              : '';
          File('${bin.path}/opencode').writeAsStringSync('''
#!/bin/sh
case "\$1" in
serve)
  echo "serve \$* pw=\$OPENCODE_PASSWORD at=\$(pwd) db=\$OPENCODE_DB update=\$OPENCODE_DISABLE_AUTOUPDATE" >>"$d/log"
  ${serves ? "echo '{\"url\":\"http://127.0.0.1:4242\"}'" : 'exit 1'}
  echo "pid \$\$" >>"$d/log"
  ${ignoresEof ? 'exec sleep 60 </dev/null' : 'cat >/dev/null'}
  # A server takes a moment to shut down, its MCP servers with it.
  sleep 1
  echo "serve ended" >>"$d/log" ;;
api)
  echo "api \$* pw=\$OPENCODE_PASSWORD" >>"$d/log"
  case "\$5" in
  /api/plugin*)
    n=\$(cat "$d/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n >"$d/n"
    if [ \$n -ge $pluginsAt ]; then echo '{"data":[{"id":"p"}]}'; else echo '{"data":[]}'; fi ;;
  /api/mcp*)
    n=\$(cat "$d/nm" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n >"$d/nm"
    if [ \$n -ge $mcpAt ]; then s=connected; else s=pending; fi
    echo '{"data":[{"name":"m","status":{"status":"'\$s'"}}]}' ;;
  /api/command*)
    n=\$(cat "$d/nc" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n >"$d/nc"
    $hang
    ${listFails || listHangs ? 'echo "Error: no location"; exit 1' : ''}
    if [ \$n -ge $listAt ]; then cat "$d/commands"; else echo '{"data":[{"name":"early'\$n'"}]}'; fi ;;
  esac ;;
esac
''');
          Process.runSync('chmod', ['+x', '${bin.path}/opencode']);
        }
        return bin.path;
      }

      Future<String> run(String path, String command) async {
        final r = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'PATH': path,
            'HOME': '${dir.path}/home',
            'TMPDIR': '${dir.path}/tmp',
          },
          includeParentEnvironment: false,
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return r.stdout as String;
      }

      List<String> log() => File('${dir.path}/log').readAsLinesSync();

      for (final shell in [
        for (final s in ['sh', 'dash', 'bash', 'busybox']) ?find(s),
      ]) {
        final name = shell.split('/').last;
        test('under $name it asks its own server, in the folder, once '
            'plugins show, and the server ends after', () async {
          final work = '${dir.path}/work';
          final out = await run(bin(shell), openCodeCommandsCommand(work));
          expect(parseOpenCodeCommands(out), const [
            SlashCommand('review', description: 'review changes'),
          ]);
          final query = '?location%5Bdirectory%5D=${Uri.encodeQueryComponent(work)}';
          final lines = log();
          final serve = lines.first;
          final password = RegExp(r'pw=([0-9a-f]+) ').firstMatch(serve)?[1];
          expect(password, hasLength(48));
          expect(serve, startsWith('serve serve --stdio --port 0 '));
          expect(serve, contains(' at=${Directory(work).resolveSymbolicLinksSync()} '));
          expect(serve, endsWith(' db=:memory: update=1'));
          String ask(String path) =>
              'api api --server http://127.0.0.1:4242 GET $path$query pw=$password';
          final api = [for (final l in lines) if (l.startsWith('api ')) l];
          expect(api, [
            for (var i = 0; i < 3; i++) ...[ask('/api/plugin'), ask('/api/mcp')],
            ask('/api/command'),
            ask('/api/command'),
          ]);
          await eventually(
            () async => log().contains('serve ended'),
            'the server to end',
          );
          expect(Directory('${dir.path}/tmp').listSync(), isEmpty);
        });

        test('under $name without opencode, without a server, or with a '
            'list that fails, it says so', () async {
          Future<ExecFailed> fails({bool opencode = true, bool serves = true, bool listFails = false}) async {
            final out = await run(
              bin(shell, opencode: opencode, serves: serves, listFails: listFails),
              openCodeCommandsCommand(null),
            );
            Directory('${dir.path}/bin').deleteSync(recursive: true);
            try {
              parseOpenCodeCommands(out);
            } on ExecFailed catch (e) {
              return e;
            }
            fail('no failure in $out');
          }

          final missing = await fails(opencode: false);
          expect(missing.code, 127);
          expect(missing.stderr, contains('not on the PATH'));
          final noServer = await fails(serves: false);
          expect(noServer.code, 124);
          expect(noServer.stderr, 'opencode serve did not start');
          final listFailed = await fails(listFails: true);
          expect(listFailed.code, 1);
          expect(listFailed.stderr, 'Error: no location');
          expect(Directory('${dir.path}/tmp').listSync(), isEmpty);
        });
      }

      test('a server that does not end when its stdin closes is killed at '
          'its deadline', () async {
        await run(
          bin(find('sh')!, ignoresEof: true),
          openCodeCommandsCommand(null, serverSeconds: 3),
        );
        final pid = log().firstWhere((l) => l.startsWith('pid ')).substring(4);
        bool alive() => Process.runSync('kill', ['-0', pid]).exitCode == 0;
        await eventually(
          () async => !alive(),
          'the server killed',
          within: const Duration(seconds: 10),
        );
      });

      test('a request that hangs: the server is killed at its deadline, '
          'which ends the request and the read', () async {
        final watch = Stopwatch()..start();
        final out = await run(
          bin(find('sh')!, listHangs: true),
          openCodeCommandsCommand(null, serverSeconds: 3),
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
        expect(
          () => parseOpenCodeCommands(out),
          throwsA(isA<ExecFailed>().having((e) => e.code, 'code', 1)),
        );
        // The request ended once the server did, killed at its deadline.
        final pid = log().firstWhere((l) => l.startsWith('pid ')).substring(4);
        expect(Process.runSync('kill', ['-0', pid]).exitCode, isNot(0));
      });

      List<String> asked(String path) =>
          [for (final l in log()) if (l.contains(' GET $path')) l];

      test('it waits for MCP servers still connecting', () async {
        final out = await run(
          bin(find('sh')!, mcpAt: 5),
          openCodeCommandsCommand(null),
        );
        expect(parseOpenCodeCommands(out), hasLength(1));
        expect(asked('/api/mcp'), hasLength(5));
      });

      test('plugins that never show, or an MCP server that never connects: '
          'it asks for the list anyway, as one that may lack commands',
          () async {
        for (final (plugins, mcp) in [(1000, 1), (1, 1000)]) {
          final out = await run(
            bin(find('sh')!, pluginsAt: plugins, mcpAt: mcp),
            openCodeCommandsCommand(null),
          );
          expect(
            () => parseOpenCodeCommands(out),
            throwsA(
              isA<SlashCommandsIncomplete>().having(
                (e) => _names(e.found),
                'found',
                ['review'],
              ),
            ),
          );
          expect(asked('/api/plugin'), hasLength(30));
          for (final f in ['log', 'n', 'nm', 'nc']) {
            File('${dir.path}/$f').deleteSync();
          }
          Directory('${dir.path}/bin').deleteSync(recursive: true);
        }
      });

      test('a list that changes is read until two in a row are the same; '
          'one that keeps changing, ten times more', () async {
        final out = await run(
          bin(find('sh')!, listAt: 3),
          openCodeCommandsCommand(null),
        );
        expect(_names(parseOpenCodeCommands(out)), ['review']);
        expect(asked('/api/command'), hasLength(4));
        for (final f in ['log', 'n', 'nm', 'nc']) {
          File('${dir.path}/$f').deleteSync();
        }
        Directory('${dir.path}/bin').deleteSync(recursive: true);

        final changing = await run(
          bin(find('sh')!, listAt: 1000),
          openCodeCommandsCommand(null),
        );
        expect(
          () => parseOpenCodeCommands(changing),
          throwsA(
            isA<SlashCommandsIncomplete>().having(
              (e) => _names(e.found),
              'found',
              ['early11'],
            ),
          ),
        );
        expect(asked('/api/command'), hasLength(11));
      });
    });
  });

  group('comparePluginVersions', () {
    test('semantic versions by number, a pre-release before its release; '
        'anything else as text', () {
      final sorted = [
        '1.10.0',
        '1.2.0',
        '1.2.0-rc.1',
        '1.2.0-beta',
        '1.2.0-rc.10',
        '0.9.0',
        '1.2.0-alpha.2',
        '1.2.0-alpha',
      ]..sort(comparePluginVersions);
      expect(sorted, [
        '0.9.0',
        '1.2.0-alpha',
        '1.2.0-alpha.2',
        '1.2.0-beta',
        '1.2.0-rc.1',
        '1.2.0-rc.10',
        '1.2.0',
        '1.10.0',
      ]);
      expect(comparePluginVersions('v2', 'v10'), greaterThan(0));
      expect(comparePluginVersions('01.0.0', '1.0.0'), lessThan(0));
    });

    test('random versions: as their numbers order, and antisymmetric', () {
      final random = Random(11);
      String part() => '${random.nextInt(30)}';
      for (var round = 0; round < 2000; round++) {
        final a = [part(), part(), part()];
        final b = [part(), part(), part()];
        var expected = 0;
        for (var i = 0; i < 3 && expected == 0; i++) {
          expected = int.parse(a[i]).compareTo(int.parse(b[i]));
        }
        final c = comparePluginVersions(a.join('.'), b.join('.'));
        expect(c.sign, expected.sign, reason: '$a $b');
        expect(comparePluginVersions(b.join('.'), a.join('.')).sign, -c.sign);
      }
    });
  });

  group('parseCodexSkills', () {
    test('skills only, typed after a dollar sign; the first of a name', () {
      final out = [
        _rec('codex-skill', '/c/skills/b/SKILL.md', 'name: b\ndescription: B'),
        _rec('codex-skill', '/p/skills/x/SKILL.md', 'description: dir'),
        _rec('codex-skill', '/c/skills/a/SKILL.md', 'name: a\ndescription: 1'),
        _rec('codex-skill', '/d/skills/a/SKILL.md', 'name: a\ndescription: 2'),
        _rec('codex-skill', '/c/skills/n/SKILL.md', 'name: n'),
        _rec(
          'codex-skill',
          '/c/skills/s/SKILL.md',
          'name: a b\ndescription: s',
        ),
        _rec('codex-skill', '/c/skills/o/other.md', 'name: o\ndescription: o'),
        _rec('user-skill', '/c/skills/u/SKILL.md', 'name: u\ndescription: u'),
      ].join('\n');
      expect(parseCodexSkills(out), const [
        SlashCommand('a', description: '1', sign: r'$'),
        SlashCommand('b', description: 'B', sign: r'$'),
        SlashCommand('x', description: 'dir', sign: r'$'),
      ]);
    });

    test('a record starts only after a newline: a carriage return alone '
        'stays in its line, one before a newline goes', () {
      String out(String kind) => [
        '$slashMarker$kind /c/skills/a/SKILL.md\r',
        '| name: a\r',
        '| description: A\r',
        '$slashMarker$kind /c/skills/b/SKILL.md',
        '| name: b\r$slashMarker$kind /c/skills/c/SKILL.md',
        '| description: B',
      ].join('\n');
      expect(parseCodexSkills(out('codex-skill')), const [
        SlashCommand('a', description: 'A', sign: r'$'),
        SlashCommand('b', description: 'B', sign: r'$'),
      ]);
      expect(parseSlashCommands(out('user-skill')), const [
        SlashCommand('a', description: 'A'),
        SlashCommand('b', description: 'B'),
      ]);
    });

    test('a plugin counts only in plugins/cache of the directory of '
        'config.toml', () {
      String recs(String dir) => [
        _rec('codex-plugin', dir),
        _rec(
          'codex-plugin-manifest',
          '$dir/.codex-plugin/plugin.json',
          '{"skills": ["./skills", "./w"]}',
        ),
        _rec('codex-plugin-skill', '$dir/skills/k/SKILL.md', 'description: d'),
      ].join('\n');
      final out = [
        _rec(
          'codex-config',
          '/h/codex/config.toml',
          [
            for (final p in ['a', 'b', 'c', 'd'])
              '[plugins."$p@m"]\nenabled = true\n',
          ].join('\n'),
        ),
        recs('/elsewhere/m/a/1.0.0'),
        recs('/h/codex/plugins/cache/../../../evil/m/b/1.0.0'),
        recs('/h/codex/plugins/cache/x/m/c/1.0.0'),
        recs('/h/codex/plugins/cache/m/d/1.0.0'),
      ].join('\n');
      expect(_names(parseCodexSkills(out)), ['d:k']);
      expect(codexPluginRoots(out), ['/h/codex/plugins/cache/m/d/1.0.0/w']);
    });

    test('random output: every skill can be typed, once each', () {
      final random = Random(9);
      const pieces = [
        'shellherd-slash codex-skill /c/skills/a/SKILL.md\n',
        'shellherd-slash codex-system-skill /c/skills/.system/s/SKILL.md\n',
        'shellherd-slash codex-plugin /c/plugins/cache/m/p/1.0.0\n',
        'shellherd-slash codex-plugin-skill /c/plugins/cache/m/p/1.0.0/skills/k/SKILL.md\n',
        'shellherd-slash codex-plugin-manifest /c/plugins/cache/m/p/1.0.0/.codex-plugin/plugin.json\n',
        'shellherd-slash codex-config /c/config.toml\n',
        'shellherd-slash real /r/SKILL.md\n',
        '| [plugins."p@m"]\n| enabled = true\n',
        '| [[skills.config]]\n',
        '| {"name": "q"}\n',
        'shellherd-slash codex-skill /c/SKILL.md\n',
        'shellherd-slash codex-skill SKILL.md\n',
        'shellherd-slash codex-skill /x y/SKILL.md\n',
        '| name: ',
        '| description: ',
        '| name: "',
        'a',
        ' ',
        ':',
        '\$',
        '/',
        '\n',
        '---',
        'é',
        '\u0000',
      ];
      for (var round = 0; round < 2000; round++) {
        final out = StringBuffer();
        for (var i = random.nextInt(40); i > 0; i--) {
          out.write(pieces[random.nextInt(pieces.length)]);
        }
        final skills = parseCodexSkills('$out');
        for (final s in skills) {
          expect(slashCommandName.hasMatch(s.name), isTrue, reason: '$out');
          expect(s.sign, r'$');
          expect(s.description.trim(), isNotEmpty);
          expect(s.description, isNot(contains('\n')));
        }
        expect(_names(skills).toSet().length, skills.length);
      }
    });

    String skillRec(String path, String name) =>
        _rec('codex-skill', path, 'name: $name\ndescription: d');
    String configRec(String toml) =>
        _rec('codex-config', '/h/codex/config.toml', toml);
    String pathRule(String path, bool enabled) =>
        '[[skills.config]]\npath = "$path"\nenabled = $enabled\n';

    test('[[skills.config]] paths match after ./, .. and repeated slashes '
        'are taken out, on both sides', () {
      final out = [
        for (final n in ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'kept'])
          skillRec('/h/codex/skills/$n/SKILL.md', n),
        // Found by a path that is not plain, or through a link.
        skillRec('/h/codex/skills//./h/SKILL.md', 'h'),
        skillRec('/h/codex/skills/i/SKILL.md', 'i'),
        _rec('real', '/r//x/../i/SKILL.md'),
        configRec(
          [
            pathRule('./skills/a/SKILL.md', false),
            pathRule('../codex/skills/b/SKILL.md', false),
            pathRule('/h//codex/./skills/c/SKILL.md', false),
            pathRule('/../h/codex/skills/x/../d/SKILL.md', false),
            pathRule('skills//e/./SKILL.md', false),
            // Two spellings of one path: the later wins.
            pathRule('skills/f/SKILL.md', false),
            pathRule('/h/codex//skills/f/SKILL.md', true),
            pathRule('/h/codex/skills/g/SKILL.md', true),
            pathRule('./skills/g/SKILL.md', false),
            pathRule('/h/codex/skills/h/SKILL.md', false),
            pathRule('/r/i/SKILL.md', false),
          ].join('\n'),
        ),
      ].join('\n');
      expect(_names(parseCodexSkills(out)), ['f', 'kept']);
    });

    test('random path rules: ./, // or x/.. in a rule path never change '
        'what counts', () {
      final random = Random(41);
      const dirs = ['a', 'b', 'c', 'd'];
      String respell(String path) {
        final parts = path.split('/');
        final at = 1 + random.nextInt(parts.length - 1);
        final extra = ['.', '', 'x/..', './y/../.'][random.nextInt(4)];
        return [...parts.sublist(0, at), extra, ...parts.sublist(at)].join('/');
      }

      var turnedOff = 0;
      for (var round = 0; round < 500; round++) {
        final rules = [
          for (var i = random.nextInt(6); i > 0; i--)
            (
              path: [
                if (random.nextBool()) '/h/codex',
                'skills/${dirs[random.nextInt(dirs.length)]}/SKILL.md',
              ].join('/'),
              enabled: random.nextBool(),
            ),
        ];
        String output(String Function(String) spell) => [
          for (final d in dirs) skillRec('/h/codex/skills/$d/SKILL.md', d),
          configRec(
            [for (final r in rules) pathRule(spell(r.path), r.enabled)]
                .join('\n'),
          ),
        ].join('\n');
        final plain = _names(parseCodexSkills(output((p) => p)));
        final respelled = _names(parseCodexSkills(output(respell)));
        expect(respelled, plain, reason: '$rules');
        if (plain.length < dirs.length) turnedOff++;
      }
      // The rules did turn skills off, so the property was put to work.
      expect(turnedOff, greaterThan(100));
    });

    test("a plugin's skills count only under the skills roots its manifest "
        'names; with none valid, under skills/', () {
      String plugin(String name, String? manifest, List<String> skills) {
        final dir = '/h/codex/plugins/cache/m/$name/1.0.0';
        return [
          _rec('codex-plugin', dir),
          if (manifest != null)
            _rec(
              'codex-plugin-manifest',
              '$dir/.codex-plugin/plugin.json',
              manifest,
            ),
          for (final s in skills)
            _rec(
              'codex-plugin-skill',
              '$dir/$s/SKILL.md',
              'name: ${s.split('/').last}\ndescription: d',
            ),
        ].join('\n');
      }

      const migrated = '.codex-plugin/migrated-command-skills';
      final cases = <String, (String?, List<String>)>{
        'none': (null, ['skills/k']),
        'str': ('{"skills": "./workflows"}', ['skills/k', '$migrated/go']),
        'trail': ('{"skills": "./skills/"}', ['skills/k']),
        'arr': ('{"skills": ["./other", "./skills"]}', ['skills/k']),
        'sub': ('{"skills": "./skills/sub"}', ['skills/k', 'skills/sub/s']),
        'mixed': ('{"skills": ["nope", "./workflows"]}', ['skills/k']),
        'nodot': ('{"skills": "skills/x"}', ['skills/k']),
        'bare': ('{"skills": "./"}', ['skills/k']),
        'up': ('{"skills": ["./a/../b", "./.."]}', ['skills/k']),
        'root': ('{"skills": ".//abs"}', ['skills/k']),
        'empty': ('{"skills": [""]}', ['skills/k']),
        'num': ('{"skills": 3}', ['skills/k']),
        'nonstr': ('{"skills": ["./workflows", 1]}', ['skills/k']),
        'null': ('{"skills": null}', ['skills/k']),
      };
      final out = [
        for (final MapEntry(:key, value: (manifest, skills)) in cases.entries)
          plugin(key, manifest, skills),
        configRec(
          [for (final key in cases.keys) '[plugins."$key@m"]\nenabled = true\n']
              .join('\n'),
        ),
      ].join('\n');
      expect(_names(parseCodexSkills(out)), [
        'arr:k',
        'bare:k',
        'empty:k',
        'nodot:k',
        'none:k',
        'nonstr:k',
        'null:k',
        'num:k',
        'root:k',
        'str:go',
        'sub:s',
        'trail:k',
        'up:k',
      ]);
    });

    String systemRec() => _rec(
      'codex-system-skill',
      '/h/codex/skills/.system/s/SKILL.md',
      'name: s\ndescription: d',
    );
    String trust(String path, String level) =>
        '[projects."$path"]\ntrust_level = "$level"\n';

    test('a project config counts where the first trust_level of its '
        'directory, with links resolved then as it is, of its root, then of '
        'the main checkout says trusted', () {
      String out(String projects) => [
        configRec(projects),
        _rec('codex-project-root', '/w/root'),
        _rec('real', '/r/root'),
        _rec('codex-repo-root', '/r/main'),
        _rec(
          'codex-project-config',
          '/w/root/sub/.codex/config.toml',
          '[skills.bundled]\nenabled = false',
        ),
        _rec('real', '/r/root/sub'),
        systemRec(),
      ].join('\n');
      final cases = <String, bool>{
        '': false,
        trust('/r/root/sub', 'trusted'): true,
        trust('/w/root/sub', 'trusted'): true,
        trust('/r/root', 'trusted'): true,
        trust('/w/root', 'trusted'): true,
        trust('/r/main', 'trusted'): true,
        trust('/w/root/other', 'trusted'): false,
        trust('/r/root/sub', 'untrusted') + trust('/w/root', 'trusted'): false,
        trust('/w/root/sub', 'untrusted') + trust('/r/main', 'trusted'): false,
        trust('/r/root/sub', 'trusted') + trust('/w/root/sub', 'untrusted'):
            true,
        '[projects."/r/root/sub"]\nx = 1\n${trust('/r/main', 'trusted')}': true,
      };
      for (final MapEntry(key: projects, value: counts) in cases.entries) {
        expect(
          _names(parseCodexSkills(out(projects))),
          counts ? isEmpty : ['s'],
          reason: projects,
        );
      }
    });

    String pluginRecs(String name) {
      final dir = '/h/codex/plugins/cache/m/$name/1.0.0';
      return [
        _rec('codex-plugin', dir),
        _rec('codex-plugin-skill', '$dir/skills/k/SKILL.md', 'description: d'),
      ].join('\n');
    }

    test("trusted project configs merge over CODEX_HOME's table by table, "
        'the nearest last; one that does not parse is left out', () {
      String layer(String dir, String toml) => [
        _rec('codex-project-config', '$dir/.codex/config.toml', toml),
        _rec('real', dir),
      ].join('\n');
      final out = [
        configRec(
          '[plugins."a@m"]\nenabled = true\n\n'
          '[plugins."b@m"]\nenabled = true\n\n'
          '${trust('/w', 'trusted')}',
        ),
        _rec('codex-project-root', '/w'),
        layer('/w/near', '[plugins."b@m"]\nenabled = false'),
        layer('/w/mid', '[plugins'),
        layer(
          '/w',
          '[plugins."b@m"]\nenabled = true\n[plugins."c@m"]\nenabled = true\n'
              '[skills.bundled]\nenabled = false',
        ),
        for (final p in ['a', 'b', 'c']) pluginRecs(p),
        systemRec(),
      ].join('\n');
      expect(_names(parseCodexSkills(out)), ['a:k', 'c:k']);
    });

    test('random project configs that nothing trusts never change what '
        'counts', () {
      final random = Random(77);
      String config() => [
        if (random.nextBool())
          '[skills.bundled]\nenabled = ${random.nextBool()}\n',
        for (final p in ['a', 'b'])
          if (random.nextBool())
            '[plugins."$p@m"]\nenabled = ${random.nextBool()}\n',
        if (random.nextInt(6) == 0)
          '[[skills.config]]\nname = "s"\nenabled = false\n',
        if (random.nextInt(6) == 0) '[skills\n',
      ].join('\n');
      var changed = 0;
      for (var round = 0; round < 500; round++) {
        final user = config().replaceAll('[skills\n', '');
        final layers = [
          _rec('codex-project-root', '/w/p'),
          _rec('real', '/w/p'),
          for (final dir in ['/w/p/q', '/w/p'])
            if (random.nextInt(4) > 0) ...[
              _rec('codex-project-config', '$dir/.codex/config.toml', config()),
              _rec('real', dir),
            ],
        ];
        final rest = [pluginRecs('a'), pluginRecs('b'), systemRec()];
        List<String> names(String projects, {bool withLayers = true}) => _names(
          parseCodexSkills(
            [
              configRec('$user\n$projects'),
              if (withLayers) ...layers,
              ...rest,
            ].join('\n'),
          ),
        );
        final alone = names('', withLayers: false);
        final untrusted = [
          '',
          trust('/w/p', 'untrusted'),
          trust('/w/other', 'trusted'),
          trust('/w/p/q', 'no'),
        ][random.nextInt(4)];
        expect(names(untrusted), alone, reason: '$user\n$untrusted\n$layers');
        if ('${names(trust('/w/p', 'trusted'))}' != '$alone') changed++;
      }
      // Trusted, the same layers did change the list: they were read.
      expect(changed, greaterThan(100));
    });
  });

  group('codexPluginRoots', () {
    String plugin(String name, String manifest) {
      final dir = '/h/codex/plugins/cache/m/$name/1.0.0';
      return [
        _rec('codex-plugin', dir),
        _rec(
          'codex-plugin-manifest',
          '$dir/.codex-plugin/plugin.json',
          manifest,
        ),
      ].join('\n');
    }

    String config(List<String> on) => _rec(
      'codex-config',
      '/h/codex/config.toml',
      [for (final p in on) '[plugins."$p@m"]\nenabled = true\n'].join('\n'),
    );

    test("the directories a counting plugin's manifest names, but skills/, "
        'and none with a control character or a backslash', () {
      final out = [
        plugin(
          'a',
          r'{"skills": ["./skills", "./w", "./x\ny", "./w/", "./b\\"]}',
        ),
        plugin('off', '{"skills": "./w"}'),
        plugin('plain', '{"name": "n"}'),
        config(['a', 'plain']),
      ].join('\n');
      expect(codexPluginRoots(out), ['/h/codex/plugins/cache/m/a/1.0.0/w']);
      expect(
        codexPluginRoots(plugin('plain', '{}') + config(['plain'])),
        isEmpty,
      );
    });

    test('under fish, a root with a backslash runs nothing', () async {
      // fish reads \' and \\ inside single quotes: such a root would end
      // its quotes and run the text of the next.
      final fish = await Process.run('sh', ['-c', 'command -v fish']);
      if (fish.exitCode != 0) {
        markTestSkipped('no fish');
        return;
      }
      final out = [
        plugin('a', r'{"skills": ["./a\\", "./x;echo INJECTED;", "./c\\"]}'),
        config(['a']),
      ].join('\n');
      final roots = codexPluginRoots(out);
      final r = await Process.run('fish', [
        '--no-config',
        '-c',
        codexPluginRootsCommand(roots),
      ]);
      expect('${r.stdout}${r.stderr}', isNot(contains('INJECTED')));
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(roots, ['/h/codex/plugins/cache/m/a/1.0.0/x;echo INJECTED;']);
    });

    test('a root that is not read still replaces skills/, as in Codex', () {
      for (final manifest in [
        r'{"skills": ["./b\\"]}',
        r'{"skills": "./x\ty"}',
      ]) {
        final out = [
          plugin('a', manifest),
          _rec(
            'codex-plugin-skill',
            '/h/codex/plugins/cache/m/a/1.0.0/skills/s/SKILL.md',
            'description: d',
          ),
          config(['a']),
        ].join('\n');
        expect(codexPluginRoots(out), isEmpty, reason: manifest);
        expect(parseCodexSkills(out), isEmpty, reason: manifest);
      }
      // A root with none such left: skills/.
      final out = [
        plugin('a', r'{"skills": ["../up", "x"]}'),
        _rec(
          'codex-plugin-skill',
          '/h/codex/plugins/cache/m/a/1.0.0/skills/s/SKILL.md',
          'description: d',
        ),
        config(['a']),
      ].join('\n');
      expect(_names(parseCodexSkills(out)), ['a:s']);
    });

    test('at most 50', () {
      final many = [for (var i = 0; i < 60; i++) '"./r$i"'].join(', ');
      final out = [
        plugin('a', '{"skills": [$many]}'),
        config(['a']),
      ].join('\n');
      expect(codexPluginRoots(out), hasLength(50));
    });
  });

  group('claudePluginPaths', () {
    const dir = '/p/tool';
    String out(String manifest, {bool on = true}) => [
      _settings('user-settings', {'tool@m': on}),
      _plugins({
        'tool@m': [
          {'scope': 'user', 'installPath': dir},
        ],
      }),
      _rec('plugin-manifest', '$dir/.claude-plugin/plugin.json', manifest),
    ].join('\n');

    test("the command paths, the skill folders but skills/ and the map's "
        'files of a counting plugin', () {
      expect(
        claudePluginPaths(
          out(
            _json({
              'commands': ['./cmds', './one.md', './cmds/'],
              'skills': ['.', './skills', './more/', './'],
            }),
          ),
        ),
        [
          ('c', dir, '$dir/cmds'),
          ('c', dir, '$dir/one.md'),
          ('s', dir, dir),
          ('s', dir, '$dir/more'),
        ],
      );
      expect(
        claudePluginPaths(out(_json({'commands': './c', 'skills': './s'}))),
        [('c', dir, '$dir/c'), ('s', dir, '$dir/s')],
      );
      expect(
        claudePluginPaths(
          out(
            _json({
              'commands': {
                'go': {'source': './x/go.md', 'description': 'D'},
                'about': {'content': 'Explain it.'},
              },
            }),
          ),
        ),
        [('f', dir, '$dir/x/go.md')],
      );
      expect(
        claudePluginPaths(out(_json({'commands': './c'}), on: false)),
        isEmpty,
      );
      expect(claudePluginPaths(out('{"commands": "./c"')), isEmpty);
    });

    test('none outside the plugin, without ./, or that the remote shell '
        'could misread', () {
      expect(
        claudePluginPaths(
          out(
            r'{"commands": ["cmds", "/abs", ".", "./", "./../up", '
            r'"./a/../../b", ".//abs", "./a\\", "./x\ny", "./ok"], '
            r'"skills": ["..", "skills", "./a\\b", "./s\ty"]}',
          ),
        ),
        [('c', dir, '$dir/ok')],
      );
      expect(
        claudePluginPaths(
          out(
            _json({
              'commands': {
                'up': {'source': '../x.md'},
                'abs': {'source': '/x.md'},
              },
            }),
          ),
        ),
        isEmpty,
      );
    });

    test('at most 100', () {
      final many = [for (var i = 0; i < 150; i++) '"./c$i"'].join(', ');
      expect(claudePluginPaths(out('{"commands": [$many]}')), hasLength(100));
    });

    test("claudePluginPathsCommand passes each path after its kind and its "
        'plugin, and none the remote shell could misread', () {
      expect(
        claudePluginPathsCommand([
          ('c', "/p's", "/p's/c"),
          ('s', '/p', r'/p/b\'),
          ('f', r'/q\', '/q/f.md'),
          ('f', '/p', '/c\nd'),
          ('x', '/p', '/y'),
          ('f', '/p', '/p/f.md'),
        ]),
        endsWith(" sh 'c' '/p'\\''s' '/p'\\''s/c' 'f' '/p' '/p/f.md'"),
      );
      expect(
        claudePluginPathsCommand(const [('c', '/x', '/x/c')])
            .replaceAll(r"'\''", ''),
        isNot(contains(r'\')),
      );
    });

    test('claudePluginPathsCommand runs under fish', () async {
      final fish = await Process.run('sh', ['-c', 'command -v fish']);
      if (fish.exitCode != 0) {
        markTestSkipped('no fish');
        return;
      }
      final root = await Directory.systemTemp.createTemp('shellherd-fish-');
      addTearDown(() => root.delete(recursive: true));
      final dir = "${root.path}/it's";
      File('$dir/a.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('---\ndescription: a\n---\n');
      final r = await Process.run('fish', [
        '--no-config',
        '-c',
        claudePluginPathsCommand([('c', dir, dir)]),
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(
        r.stdout,
        '${slashMarker}plugin-command $dir/./a.md\n| description: a\n',
      );
    });

    test("a manifest's commands replace commands/, its skills add to "
        'skills/', () {
      final output = [
        out(
          _json({
            'commands': {
              'go': {'source': './x/go.md', 'description': 'From the map'},
              'hint': {'source': './x/hint.md', 'argumentHint': '[n]'},
              'about': {'content': 'Explain it.', 'description': 'About'},
              'both': {'source': './x/go.md', 'content': 'x'},
              'neither': {'description': 'x'},
              'bad name': {'content': 'x'},
            },
            'skills': './more',
          }),
        ),
        _rec('plugin', '$dir/commands/./old.md', 'description: replaced'),
        _rec('plugin', '$dir/skills/kept/SKILL.md', 'description: k'),
        _rec(
          'plugin-source',
          '$dir/x/go.md',
          'description: from the file\nargument-hint: [f]',
        ),
        _rec('plugin-source', '$dir/x/hint.md', 'description: hinted'),
        _rec('plugin-skill', '$dir/more/extra/SKILL.md', 'description: e'),
        // Not under a path of the manifest.
        _rec('plugin-skill', '$dir/other/x/SKILL.md', 'description: x'),
      ].join('\n');
      expect(parseSlashCommands(output), const [
        SlashCommand('tool:about', description: 'About'),
        SlashCommand('tool:extra', description: 'e'),
        SlashCommand(
          'tool:go',
          description: 'From the map',
          argumentHint: '[f]',
        ),
        SlashCommand('tool:hint', description: 'hinted', argumentHint: '[n]'),
        SlashCommand('tool:kept', description: 'k'),
      ]);
    });

    test("a plugin's components are named after its manifest's name, where "
        'it is one, else after its entry', () {
      List<String> names(Object? name) => _names(
        parseSlashCommands(
          [
            out(
              _json({
                'name': ?name,
                'commands': ['./cmds'],
                'skills': './more',
              }),
            ),
            _rec('plugin', '$dir/skills/kept/SKILL.md'),
            _rec('plugin-command', '$dir/cmds/./a.md'),
            _rec('plugin-skill', '$dir/more/extra/SKILL.md'),
          ].join('\n'),
        ),
      );
      List<String> mapped(Object? name) => _names(
        parseSlashCommands(
          [
            out(
              _json({
                'name': ?name,
                'commands': {
                  'about': {'content': 'x'},
                  'go': {'source': './go.md'},
                },
              }),
            ),
            _rec('plugin', '$dir/commands/./old.md'),
            _rec('plugin-source', '$dir/go.md'),
          ].join('\n'),
        ),
      );
      expect(names('deploy-tools'), [
        'deploy-tools:a',
        'deploy-tools:extra',
        'deploy-tools:kept',
      ]);
      expect(mapped('deploy-tools'), ['deploy-tools:about', 'deploy-tools:go']);
      for (final name in [null, 'a:b', 'has space', '', 'x/y', 'a@b', 5]) {
        expect(names(name), [
          'tool:a',
          'tool:extra',
          'tool:kept',
        ], reason: '$name');
        expect(mapped(name), ['tool:about', 'tool:go'], reason: '$name');
      }
      // A control character, which the JSON escapes.
      expect(
        _names(
          parseSlashCommands(
            [
              out(r'{"name": "a\u0007b", "skills": "./more"}'),
              _rec('plugin-skill', '$dir/more/extra/SKILL.md'),
            ].join('\n'),
          ),
        ),
        ['tool:extra'],
      );
    });

    test("a manifest's command paths: a directory as commands/, a file by "
        'its name', () {
      final output = [
        out(
          _json({
            'commands': ['./cmds', './single/one.md'],
          }),
        ),
        _rec('plugin', '$dir/commands/./old.md'),
        _rec('plugin-command', '$dir/cmds/./a.md'),
        _rec('plugin-command', '$dir/cmds/./sub/b.md'),
        _rec('plugin-command', '$dir/single/./one.md'),
        _rec('plugin-command', '$dir/elsewhere/./c.md'),
      ].join('\n');
      expect(_names(parseSlashCommands(output)), [
        'tool:a',
        'tool:one',
        'tool:sub:b',
      ]);
      // Without a commands key, commands/ counts.
      expect(
        _names(
          parseSlashCommands(
            [
              out(_json({'skills': './s'})),
              _rec('plugin', '$dir/commands/./old.md'),
            ].join('\n'),
          ),
        ),
        ['tool:old'],
      );
    });
  });

  group('slashCommandLookupBy', () {
    const dir = '/h/codex/plugins/cache/m/r/1.0.0';
    final first = [
      _rec(
        'codex-config',
        '/h/codex/config.toml',
        '[plugins."r@m"]\nenabled = true',
      ),
      _rec(
        'codex-skill',
        '/h/codex/skills/mine/SKILL.md',
        'name: mine\ndescription: d',
      ),
      _rec('codex-plugin', dir),
      _rec(
        'codex-plugin-manifest',
        '$dir/.codex-plugin/plugin.json',
        '{"skills": "./w"}',
      ),
    ].join('\n');

    /// What [lookup] throws for a second read that failed: what the first
    /// found.
    Future<List<String>> incomplete(Future<List<SlashCommand>> lookup) async {
      try {
        await lookup;
      } on SlashCommandsIncomplete catch (e) {
        expect(e.cause, isA<TimeoutException>());
        return _names(e.found);
      }
      fail('the lookup did not fail');
    }

    test("a failed read of a plugin's own skills roots fails the lookup "
        'with what the first read found', () async {
      final commands = <String>[];
      final lookup = slashCommandLookupBy((command) async {
        commands.add(command);
        if (commands.length == 1) return first;
        throw TimeoutException('second read');
      });
      expect(await incomplete(lookup(AgentKind.codex, null)), ['mine']);
      expect(commands, [
        codexSkillsCommand(null),
        codexPluginRootsCommand(['$dir/w']),
      ]);
    });

    test("a Claude Code plugin's manifest paths take a second read; a "
        'failed one fails the lookup with what the first read found', () async {
      const tool = '/p/tool';
      final claude = [
        _settings('user-settings', {'tool@m': true}),
        _plugins({
          'tool@m': [
            {'scope': 'user', 'installPath': tool},
          ],
        }),
        _rec(
          'plugin-manifest',
          '$tool/.claude-plugin/plugin.json',
          '{"commands": "./cmds"}',
        ),
        _rec('plugin', '$tool/skills/kept/SKILL.md'),
      ].join('\n');
      final commands = <String>[];
      final lookup = slashCommandLookupBy((command) async {
        commands.add(command);
        if (commands.length == 1) return claude;
        throw TimeoutException('second read');
      });
      expect(await incomplete(lookup(AgentKind.claude, null)), ['tool:kept']);
      expect(commands, [
        slashCommandsCommand(null),
        claudePluginPathsCommand([('c', tool, '$tool/cmds')]),
      ]);
    });

    test('slashOutput: a read that stopped at the cap is cut, one that did '
        'not exit 0 failed', () {
      expect(slashOutput('ok'.codeUnits, 0), 'ok');
      final full = List.filled(maxSlashOutput, 0x61);
      expect(
        () => slashOutput(full, null),
        throwsA(
          isA<SlashReadCut>().having(
            (e) => e.output.length,
            'output',
            maxSlashOutput,
          ),
        ),
      );
      for (final code in [1, 127, null]) {
        expect(
          () => slashOutput('part'.codeUnits, code),
          throwsA(isA<ExecFailed>()),
          reason: '$code',
        );
      }
    });

    test('a first read cut at the cap is incomplete with what it found; '
        'one that failed fails the lookup', () async {
      final commands = <String>[];
      final cut = slashCommandLookupBy((command) async {
        commands.add(command);
        // Its last record was cut: it does not count.
        if (commands.length == 1) {
          throw SlashReadCut(
            '$first\n${_rec('codex-skill', '/h/codex/skills/cut/SKILL.md', 'name: cut\ndescription: d')}',
          );
        }
        return '';
      });
      try {
        await cut(AgentKind.codex, null);
        fail('the lookup did not fail');
      } on SlashCommandsIncomplete catch (e) {
        expect(_names(e.found), ['mine']);
        expect(e.cause, isA<SlashReadCut>());
      }
      expect(commands, hasLength(2), reason: 'the second read still runs');
      final failed = slashCommandLookupBy(
        (command) async => throw const ExecFailed('read', 1, ''),
      );
      await expectLater(
        failed(AgentKind.codex, null),
        throwsA(isA<ExecFailed>()),
      );
    });

    test('a second read cut at the cap is incomplete with its whole '
        'records, not the cut last one', () async {
      var reads = 0;
      final lookup = slashCommandLookupBy((command) async {
        if (++reads == 1) return first;
        throw SlashReadCut(
          [
            _rec('codex-plugin-skill', '$dir/w/x/SKILL.md', 'description: d'),
            _rec('codex-plugin-skill', '$dir/w/y/SKILL.md', 'description: d'),
          ].join('\n'),
        );
      });
      await expectLater(
        lookup(AgentKind.codex, null),
        throwsA(
          isA<SlashCommandsIncomplete>().having(
            (e) => _names(e.found),
            'found',
            ['mine', 'r:x'],
          ),
        ),
      );
    });

    test('a failed first read fails the lookup', () async {
      final lookup = slashCommandLookupBy(
        (command) async => throw TimeoutException('first read'),
      );
      await expectLater(
        lookup(AgentKind.codex, null),
        throwsA(isA<TimeoutException>()),
      );
    });
  });

  group('menuQuery', () {
    String? slashQuery(String text) => menuQuery(text, AgentKind.claude)?.query;
    test('a slash and a name being typed', () {
      expect(slashQuery('/'), '');
      expect(slashQuery('/comp'), 'comp');
      expect(slashQuery('/codex:re'), 'codex:re');
    });
    test('anything else', () {
      for (final text in [
        '',
        'hi',
        ' /x',
        '/x ',
        '/x y',
        '/x\n',
        '/etc/hosts',
      ]) {
        expect(slashQuery(text), isNull, reason: text);
      }
    });
    test('for Codex, also a dollar sign and a skill\'s name', () {
      expect(menuQuery('/', AgentKind.codex), (sign: '/', query: ''));
      expect(menuQuery(r'$', AgentKind.codex), (sign: r'$', query: ''));
      expect(menuQuery(r'$ima', AgentKind.codex), (sign: r'$', query: 'ima'));
      for (final text in [r'$ima ', r'$a b', r' $a', r'$a/b']) {
        expect(menuQuery(text, AgentKind.codex), isNull, reason: text);
      }
      expect(menuQuery(r'$ima', AgentKind.claude), isNull);
    });
  });

  test('recentSlashCommands: the latest first, once each, only prompts', () {
    final items = <ChatItem>[
      const ChatPrompt('/compact keep the tests'),
      const ChatPrompt('/etc/hosts is broken'),
      const ChatReply('/clear'),
      const ChatPrompt('/review 12'),
      const ChatPrompt('plain'),
      const ChatPrompt('/compact'),
    ];
    expect(recentSlashCommands(items), ['/compact', '/review']);
    expect(recentSlashCommands(items, max: 1), ['/compact']);
    expect(recentSlashCommands(const []), isEmpty);
    expect(
      recentSlashCommands(const [
        ChatPrompt(r'$imagegen a cat'),
        ChatPrompt(r'$5 is the price'),
        ChatPrompt('/compact'),
        ChatPrompt(r'$ no name'),
      ]),
      ['/compact', r'$5', r'$imagegen'],
    );
  });

  group('slashMatches', () {
    const found = [
      SlashCommand('mine'),
      SlashCommand('codex:review'),
      SlashCommand('compare'),
      SlashCommand('clear', description: 'custom'),
    ];

    test('all: found first, then the built-ins; one per name', () {
      final all = slashMatches('', found, agent: AgentKind.claude);
      expect(_names(all), [
        'mine',
        'codex:review',
        'compare',
        'clear',
        'compact',
        'context',
        'init',
        'review',
        'security-review',
      ]);
      expect(all[3].description, 'custom');
    });

    test('starts with, then a part after a colon, then contains; any '
        'case', () {
      expect(_names(slashMatches('REV', found, agent: AgentKind.claude)), [
        'review',
        'codex:review',
        'security-review',
      ]);
      expect(_names(slashMatches('re', found, agent: AgentKind.claude)), [
        'review',
        'codex:review',
        'compare',
        'security-review',
      ]);
      expect(slashMatches('zzz', found, agent: AgentKind.claude), isEmpty);
    });

    test('recent ones first in each group; unknown recent ones do not '
        'show', () {
      expect(
        _names(
          slashMatches(
            'c',
            found,
            agent: AgentKind.claude,
            recent: ['/model', '/compact', '/clear'],
          ),
        ),
        [
          'compact',
          'clear',
          'codex:review',
          'compare',
          'context',
          'security-review',
        ],
      );
    });
  });

  group('slashMatches for Codex', () {
    const skills = [
      SlashCommand('imagegen', description: 'images', sign: r'$'),
      SlashCommand('review', description: 'a skill', sign: r'$'),
      SlashCommand('compact-notes', sign: r'$'),
    ];
    List<String> typed(List<SlashCommand> commands) => [
      for (final c in commands) c.typed,
    ];

    test('after a slash: the built-ins, then the skills; a skill does not '
        'hide a command of its name', () {
      expect(typed(slashMatches('', skills, agent: AgentKind.codex)), [
        '/clear',
        '/compact',
        '/init',
        '/review',
        r'$imagegen',
        r'$review',
        r'$compact-notes',
      ]);
      expect(typed(slashMatches('comp', skills, agent: AgentKind.codex)), [
        '/compact',
        r'$compact-notes',
      ]);
    });

    test('after a dollar sign: only the skills, the recent first', () {
      expect(
        typed(
          slashMatches(
            '',
            skills,
            agent: AgentKind.codex,
            sign: r'$',
            recent: [r'$review', '/compact'],
          ),
        ),
        [r'$review', r'$imagegen', r'$compact-notes'],
      );
      expect(
        slashMatches('zzz', skills, agent: AgentKind.codex, sign: r'$'),
        isEmpty,
      );
    });

    test('Codex has no /goal, /plan, /side nor /new, and no Claude Code '
        'commands', () {
      final names = _names(slashMatches('', const [], agent: AgentKind.codex));
      for (final name in ['goal', 'plan', 'side', 'new', 'context', 'model']) {
        expect(names, isNot(contains(name)));
      }
    });
  });

  group('SlashCommands', () {
    late DateTime now;
    late List<String?> asked;
    late Completer<List<SlashCommand>> answer;
    late SlashCommands commands;

    Future<List<SlashCommand>> lookup(AgentKind agent, String? cwd) {
      asked.add(cwd);
      return answer.future;
    }

    setUp(() {
      now = DateTime(2026);
      asked = [];
      answer = Completer();
      commands = SlashCommands(now: () => now);
    });
    tearDown(() => commands.dispose());

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    test('reads once while current, again when old or for another '
        'directory', () async {
      var notified = 0;
      commands.addListener(() => notified++);
      commands.want(null, AgentKind.claude, '/p');
      expect(asked, isEmpty);
      commands.want(lookup, AgentKind.claude, '/p');
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, ['/p']);
      expect(commands.loading, isTrue);
      answer.complete(const [SlashCommand('a')]);
      await settle();
      expect(commands.loading, isFalse);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('a'),
      ]);
      expect(notified, 2);

      commands.want(lookup, AgentKind.claude, '/p');
      now = now.add(const Duration(seconds: 59));
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, ['/p']);
      now = now.add(const Duration(seconds: 1));
      answer = Completer();
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, ['/p', '/p']);
      answer.complete(const []);
      await settle();
      answer = Completer();
      commands.want(lookup, AgentKind.claude, '/q');
      expect(asked, ['/p', '/p', '/q']);
      answer.complete(const []);
      await settle();
    });

    test("OpenCode's are read once per directory and link, however old; a "
        'failed read is tried again when old', () async {
      commands.want(lookup, AgentKind.opencode, '/p');
      answer.complete(const [SlashCommand('review')]);
      await settle();
      now = now.add(const Duration(days: 1));
      commands.want(lookup, AgentKind.opencode, '/p');
      expect(asked, ['/p'], reason: 'each read starts an OpenCode server');

      answer = Completer()..completeError(StateError('down'));
      commands.want(lookup, AgentKind.opencode, '/q');
      await settle();
      expect(commands.failed, isTrue);
      commands.want(lookup, AgentKind.opencode, '/q');
      expect(asked, ['/p', '/q']);
      now = now.add(const Duration(minutes: 1));
      answer = Completer()..complete(const [SlashCommand('init')]);
      commands.want(lookup, AgentKind.opencode, '/q');
      await settle();
      expect(asked, ['/p', '/q', '/q']);
      expect(commands.foundFor(AgentKind.opencode, '/q'), const [
        SlashCommand('init'),
      ]);
      now = now.add(const Duration(days: 1));
      commands.want(lookup, AgentKind.opencode, '/q');
      expect(asked, hasLength(3));

      Future<List<SlashCommand>> other(AgentKind agent, String? cwd) async {
        asked.add('other link');
        return const [];
      }

      commands.want(other, AgentKind.opencode, '/q');
      await settle();
      expect(asked.last, 'other link', reason: 'a new link reads again');
    });

    test('a failed read keeps what was found for the same directory, not '
        'for another, and is tried again when old', () async {
      commands.want(lookup, AgentKind.claude, '/p');
      answer.complete(const [SlashCommand('a')]);
      await settle();
      now = now.add(const Duration(minutes: 1));
      answer = Completer()..completeError(StateError('down'));
      commands.want(lookup, AgentKind.claude, '/p');
      await settle();
      expect(commands.failed, isTrue);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('a'),
      ]);
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked.length, 2);

      answer = Completer();
      commands.want(lookup, AgentKind.claude, '/q');
      expect(
        commands.foundFor(AgentKind.claude, '/q'),
        isEmpty,
        reason: 'not the commands of /p',
      );
      answer.completeError(StateError('down'));
      await settle();
      expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
      expect(commands.failed, isTrue);

      now = now.add(const Duration(minutes: 1));
      answer = Completer()..complete(const [SlashCommand('b')]);
      commands.want(lookup, AgentKind.claude, '/q');
      await settle();
      expect(commands.failed, isFalse);
      expect(commands.foundFor(AgentKind.claude, '/q'), const [
        SlashCommand('b'),
      ]);
    });

    test('a new lookup, as after a reconnect, reads at once, also after a '
        'failed read', () async {
      Future<List<SlashCommand>> relinked(AgentKind agent, String? cwd) {
        asked.add('relinked $cwd');
        return answer.future;
      }

      commands.want(lookup, AgentKind.claude, '/p');
      answer.completeError(StateError('down'));
      await settle();
      expect(commands.failed, isTrue);
      answer = Completer();
      commands.want(relinked, AgentKind.claude, '/p');
      expect(asked, ['/p', 'relinked /p']);
      answer.complete(const [SlashCommand('a')]);
      await settle();
      expect(commands.failed, isFalse);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('a'),
      ]);
      commands.want(relinked, AgentKind.claude, '/p');
      expect(asked, hasLength(2), reason: 'still current');

      answer = Completer();
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, hasLength(3), reason: 'another link again');
      answer.complete(const []);
      await settle();
    });

    test('a read without its second part keeps the last whole read of the '
        'same lookup, says it failed, and is tried again when old', () async {
      Future<void> read(
        SlashCommandLookup lookup,
        List<SlashCommand> found, {
        bool whole = true,
      }) async {
        answer = Completer();
        commands.want(lookup, AgentKind.claude, '/p');
        whole
            ? answer.complete(found)
            : answer.completeError(
                SlashCommandsIncomplete(found, StateError('down')),
              );
        await settle();
      }

      // None whole yet: what the first part found shows.
      await read(lookup, const [SlashCommand('a')], whole: false);
      expect(commands.failed, isTrue);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('a'),
      ]);
      now = now.add(const Duration(minutes: 1));
      await read(lookup, const [SlashCommand('a'), SlashCommand('b')]);
      expect(commands.failed, isFalse);
      now = now.add(const Duration(seconds: 59));
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, hasLength(2), reason: 'still current');
      now = now.add(const Duration(seconds: 1));
      await read(lookup, const [SlashCommand('a')], whole: false);
      expect(asked, hasLength(3));
      expect(commands.failed, isTrue);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('a'),
        SlashCommand('b'),
      ], reason: 'the last whole read');
      commands.want(lookup, AgentKind.claude, '/p');
      expect(asked, hasLength(3), reason: 'tried again only when old');

      // Another link has no whole read yet.
      Future<List<SlashCommand>> relinked(AgentKind agent, String? cwd) {
        asked.add('relinked $cwd');
        return answer.future;
      }

      await read(relinked, const [SlashCommand('c')], whole: false);
      expect(commands.foundFor(AgentKind.claude, '/p'), const [
        SlashCommand('c'),
      ]);
    });

    test('another agent in the same directory reads again, and starts with '
        'none found', () async {
      final agents = <AgentKind>[];
      Future<List<SlashCommand>> byAgent(AgentKind agent, String? cwd) {
        agents.add(agent);
        return answer.future;
      }

      commands.want(byAgent, AgentKind.claude, '/p');
      answer.complete(const [SlashCommand('a')]);
      await settle();
      answer = Completer();
      commands.want(byAgent, AgentKind.codex, '/p');
      expect(agents, [AgentKind.claude, AgentKind.codex]);
      expect(commands.foundFor(AgentKind.codex, '/p'), isEmpty);
      answer.complete(const [SlashCommand('s', sign: r'$')]);
      await settle();
      expect(commands.foundFor(AgentKind.codex, '/p'), const [
        SlashCommand('s', sign: r'$'),
      ]);
      commands.want(byAgent, AgentKind.codex, '/p');
      expect(agents, hasLength(2), reason: 'still current');
    });

    test('a read that ends after dispose changes nothing', () async {
      final other = SlashCommands();
      other.want(lookup, AgentKind.claude, '/p');
      other.dispose();
      answer.complete(const [SlashCommand('a')]);
      await settle();
      expect(other.foundFor(AgentKind.claude, '/p'), isEmpty);
    });

    group('asked for another agent or directory during a read', () {
      late List<(AgentKind, String?)> asks;
      late List<Completer<List<SlashCommand>>> answers;

      Future<List<SlashCommand>> queued(AgentKind agent, String? cwd) {
        asks.add((agent, cwd));
        answers.add(Completer());
        return answers.last.future;
      }

      setUp(() {
        asks = [];
        answers = [];
      });

      test('shows none of what is read, and reads it after', () async {
        commands.want(queued, AgentKind.claude, '/p');
        answers[0].complete(const [SlashCommand('a')]);
        await settle();
        now = now.add(const Duration(minutes: 1));
        commands.want(queued, AgentKind.claude, '/p');
        commands.want(queued, AgentKind.codex, '/p');
        expect(asks, hasLength(2), reason: 'one read at a time');
        expect(commands.foundFor(AgentKind.codex, '/p'), isEmpty);
        expect(commands.loading, isTrue);

        answers[1].complete(const [SlashCommand('b')]);
        await settle();
        expect(
          commands.foundFor(AgentKind.codex, '/p'),
          isEmpty,
          reason: "Claude Code's",
        );
        expect(commands.foundFor(AgentKind.claude, '/p'), const [
          SlashCommand('b'),
        ]);
        expect(asks, [
          (AgentKind.claude, '/p'),
          (AgentKind.claude, '/p'),
          (AgentKind.codex, '/p'),
        ]);
        expect(commands.loading, isTrue);

        answers[2].complete(const [SlashCommand('s', sign: r'$')]);
        await settle();
        expect(commands.loading, isFalse);
        expect(commands.foundFor(AgentKind.codex, '/p'), const [
          SlashCommand('s', sign: r'$'),
        ]);
      });

      test('the read that ends is not shown for the one asked for', () async {
        commands.want(queued, AgentKind.claude, '/p');
        commands.want(queued, AgentKind.claude, '/q');
        answers[0].complete(const [SlashCommand('a')]);
        await settle();
        expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
        expect(asks.last, (AgentKind.claude, '/q'));
        answers[1].complete(const []);
        await settle();
        expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
      });

      test('only the last asked for is read after, and none when it is the '
          'one being read', () async {
        commands.want(queued, AgentKind.claude, '/p');
        commands.want(queued, AgentKind.claude, '/q');
        commands.want(queued, AgentKind.claude, '/r');
        answers[0].complete(const []);
        await settle();
        expect(asks, [(AgentKind.claude, '/p'), (AgentKind.claude, '/r')]);

        answers[1].complete(const []);
        await settle();
        commands.want(queued, AgentKind.claude, '/q');
        commands.want(queued, AgentKind.claude, '/r');
        commands.want(queued, AgentKind.claude, '/q');
        answers[2].complete(const []);
        await settle();
        expect(asks, hasLength(3));
        expect(commands.loading, isFalse);
      });

      test('a failed read of another leaves it with none found', () async {
        commands.want(queued, AgentKind.claude, '/p');
        answers[0].complete(const [SlashCommand('a')]);
        await settle();
        now = now.add(const Duration(minutes: 1));
        commands.want(queued, AgentKind.claude, '/p');
        commands.want(queued, AgentKind.claude, '/q');
        expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
        answers[1].completeError(StateError('down'));
        await settle();
        expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
        expect(commands.foundFor(AgentKind.claude, '/p'), const [
          SlashCommand('a'),
        ]);
        expect(asks.last, (AgentKind.claude, '/q'));
        answers[2].completeError(StateError('down'));
        await settle();
        expect(commands.failed, isTrue);
        expect(commands.foundFor(AgentKind.claude, '/q'), isEmpty);
      });

      test('none is read after dispose', () async {
        final other = SlashCommands();
        other.want(queued, AgentKind.claude, '/p');
        other.want(queued, AgentKind.claude, '/q');
        other.dispose();
        answers[0].complete(const [SlashCommand('a')]);
        await settle();
        expect(asks, hasLength(1));
      });
    });
  });
}
