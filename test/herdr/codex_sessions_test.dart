/// The Codex session lookup for the Herdr app: the remote command run by a
/// local `sh` against processes that hold Codex's files open, and its
/// parser.
@Timeout(Duration(seconds: 60))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/transcript/codex_sessions.dart';

import '../support/poll.dart';

/// A UUIDv7 made at [at], as Codex's thread ids are.
String _v7(DateTime at, [int n = 0]) {
  final ms = at.millisecondsSinceEpoch.toRadixString(16).padLeft(12, '0');
  final tail = n.toRadixString(16).padLeft(12, '0');
  return '${ms.substring(0, 8)}-${ms.substring(8)}-7abc-8def-$tail';
}

/// The first line of a rollout of thread [id], as Codex writes it.
String _meta(String id, {String? session, bool subagent = false}) =>
    jsonEncode({
      'timestamp': '2026-11-30T08:50:45.064Z',
      'ordinal': 0,
      'type': 'session_meta',
      'payload': {
        'account_scoped': true,
        'session_id': ?session,
        'id': id,
        'cwd': '/work',
        'originator': 'codex-tui',
        'source': subagent
            ? {
                'subagent': {
                  'thread_spawn': {'parent_thread_id': session, 'depth': 1},
                },
              }
            : 'cli',
        'thread_source': subagent ? 'subagent' : 'user',
        // Long, and with JSON in it, as Codex's instructions are.
        'base_instructions': '${'x' * 40000} {"id":"not-this-one"}',
        'history_mode': 'paginated',
      },
    });

String _line(int pid, String rest) => '$codexSessionMarker$pid $rest';

void main() {
  final now = DateTime.now();
  final a = _v7(now.subtract(const Duration(hours: 2)), 1);
  final b = _v7(now.subtract(const Duration(hours: 1)), 2);
  final sub = _v7(now.subtract(const Duration(minutes: 30)), 3);

  group('codexSessionsCommand', () {
    late Directory home;
    final held = <Process>[];
    setUp(() => home = Directory.systemTemp.createTempSync('codex-home'));
    tearDown(() async {
      for (final p in held) {
        p.kill();
        await p.exitCode;
      }
      held.clear();
      home.deleteSync(recursive: true);
    });

    String lock(String id) => (File(
      '${home.path}/thread-writer-locks/$id.lock',
    )..createSync(recursive: true)).path;

    String rollout(
      String id, {
      String? session,
      bool subagent = false,
      String suffix = '',
      required DateTime changed,
    }) {
      final f =
          File(
              '${home.path}/sessions/2026/11/30/rollout-2026-11-30T09-50-28-$id$suffix.jsonl',
            )
            ..createSync(recursive: true)
            ..writeAsStringSync(
              '${_meta(id, session: session ?? id, subagent: subagent)}\n'
              '{"ordinal":1,"type":"response_item","payload":{}}\n',
            )
            ..setLastModifiedSync(changed);
      return f.path;
    }

    /// A process that holds [files] open; with [child], a process under
    /// it holds those, as node's child does in an npm install of Codex.
    Future<int> hold(List<String> files, {List<String>? child}) async {
      String open(List<String> names, int from) =>
          [for (final (i, _) in names.indexed) '${i + 3}<"\${${from + i + 1}}"']
              .join(' ');
      final mine = open(files, 0);
      final script = child == null
          ? 'exec $mine; exec sleep 60'
          : "trap 'kill \$! 2>/dev/null; exit 0' TERM; "
                '(exec ${open(child, files.length)}; exec sleep 60) & '
                'exec $mine; wait';
      final p = await Process.start('sh', [
        '-c',
        script,
        'sh',
        ...files,
        ...?child,
      ]);
      held.add(p);
      return p.pid;
    }

    Future<Map<int, String>> run(List<int> pids, {bool lsof = false}) async {
      var command = codexSessionsCommand(pids);
      if (lsof) {
        // As on macOS, where there is no /proc.
        command = command.replaceFirst('[ -d /proc/self/fd ]', 'false');
        expect(command, isNot(codexSessionsCommand(pids)));
      }
      final r = await Process.run('sh', ['-c', command]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return parseCodexSessions(r.stdout as String, pids);
    }

    Future<void> finds(
      List<int> pids,
      Map<int, String> expected, {
      bool lsof = false,
    }) => eventually(() async {
      final found = await run(pids, lsof: lsof);
      if (found.toString() != expected.toString()) {
        printOnFailure('found $found');
        return false;
      }
      return true;
    }, 'the sessions $expected');

    test('finds the thread a process holds, and one held under it', () async {
      final old = now.subtract(const Duration(minutes: 10));
      final p1 = await hold([lock(a), rollout(a, changed: old)]);
      final p2 = await hold(
        [],
        child: [
          lock(b),
          rollout(b, changed: old),
        ],
      );
      final p3 = await hold([]);
      await finds([p1, p2, p3], {p1: a, p2: b});
    });

    test('without /proc it asks lsof', () async {
      if (!File('/usr/bin/lsof').existsSync() &&
          !File('/usr/sbin/lsof').existsSync()) {
        markTestSkipped('no lsof');
        return;
      }
      final old = now.subtract(const Duration(minutes: 10));
      final p1 = await hold([lock(a), rollout(a, changed: old)]);
      final p2 = await hold([], child: [lock(b)]);
      await finds([p1, p2], {p1: a, p2: b}, lsof: true);
    });

    test('only the files of the first process that holds a lock', () async {
      final old = now.subtract(const Duration(minutes: 10));
      // A Codex run by a tool, with its own thread.
      final nested = await hold(
        [lock(a), rollout(a, changed: old)],
        child: [
          lock(b),
          rollout(b, changed: now),
        ],
      );
      // A tool that reads another thread's rollout.
      final reader = await hold(
        [lock(a), rollout(a, changed: old)],
        child: [rollout(sub, changed: now)],
      );
      // Rollouts without a lock: no Codex.
      final none = await hold([rollout(b, changed: now)]);
      await finds([nested, reader, none], {nested: a, reader: a});
    });

    test('after /new the new thread, before its first message', () async {
      final pid = await hold([
        lock(a),
        rollout(a, changed: now.subtract(const Duration(minutes: 90))),
        lock(b),
      ]);
      await finds([pid], {pid: b});
    });

    test('a subagent counts for the thread that started it', () async {
      final pid = await hold([
        lock(a),
        rollout(a, changed: now.subtract(const Duration(minutes: 100))),
        lock(sub),
        rollout(sub, session: a, subagent: true, changed: now),
      ]);
      await finds([pid], {pid: a});
    });

    test('a resumed older thread, once it changes', () async {
      final pid = await hold([
        lock(a),
        rollout(a, changed: now),
        lock(b),
        rollout(b, changed: now.subtract(const Duration(minutes: 50))),
      ]);
      await finds([pid], {pid: a});
    });

    test('a rewound thread: its newer rollout counts for it', () async {
      final pid = await hold([
        lock(a),
        rollout(a, suffix: '_$b', changed: now),
        lock(sub),
        rollout(sub, changed: now.subtract(const Duration(minutes: 20))),
      ]);
      await finds([pid], {pid: a});
    });

    test('a lock whose name is not a session id is left out', () async {
      final pid = await hold([lock("x'; touch pwned; '"), lock('a b')]);
      final found = await run([pid]);
      expect(found, isEmpty);
      expect(File('${home.path}/pwned').existsSync(), isFalse);
      expect(File('pwned').existsSync(), isFalse);
    });

    test('takes only process ids', () {
      expect(() => codexSessionsCommand([]), throwsArgumentError);
      expect(() => codexSessionsCommand([1, 0]), throwsArgumentError);
      expect(() => codexSessionsCommand([-3]), throwsArgumentError);
    });
  });

  group('parseCodexSessions', () {
    String rollout(
      String id,
      int changed, {
      String? session,
      bool sub = false,
    }) =>
        'rollout $changed "session_id":"${session ?? id}" "id":"$id" '
        '"thread_source":"${sub ? 'subagent' : 'user'}" '
        '${sub ? '"source":{"subagent"' : ''}';

    final t = now.millisecondsSinceEpoch ~/ 1000;

    test('takes asked pids only, and text before the marker', () {
      final out = [
        'Welcome to the box',
        'motd ${_line(5, 'lock $a')}',
        _line(6, 'lock $b'),
        _line(6, rollout(b, t)),
        _line(8, 'lock $sub'),
        '${codexSessionMarker}9',
        '${codexSessionMarker}x lock $a',
        _line(10, 'lock a b'),
        _line(11, 'rollout soon "id":"$a"'),
        _line(12, 'rollout $t "id":"../x"'),
      ].join('\n');
      expect(parseCodexSessions(out, [5, 6, 9, 10, 11, 12]), {5: a, 6: b});
    });

    test('a rollout counts only with its lock', () {
      final out = [
        _line(5, 'lock $a'),
        _line(5, rollout(b, t)),
        _line(6, rollout(b, t)),
      ].join('\n');
      expect(parseCodexSessions(out, [5, 6]), {5: a});
    });

    test('a thread seen only by its lock counts a little before its start', () {
      // On whole seconds, as a rollout's last change is.
      final start = DateTime.fromMillisecondsSinceEpoch(t * 1000 + 900);
      final spawned = _v7(start, 4);
      final started = _v7(start.add(const Duration(minutes: 1)), 5);
      // A subagent whose rollout is not there yet: the spawn call changed
      // the foreground thread's rollout a second before it started.
      expect(
        parseCodexSessions(
          [
            _line(5, 'lock $a'),
            _line(5, rollout(a, t - 1)),
            _line(5, 'lock $spawned'),
          ].join('\n'),
          [5],
        ),
        {5: a},
      );
      // A thread started with /new a minute later.
      expect(
        parseCodexSessions(
          [
            _line(5, 'lock $a'),
            _line(5, rollout(a, t)),
            _line(5, 'lock $started'),
          ].join('\n'),
          [5],
        ),
        {5: started},
      );
    });

    test('a subagent without the thread that started it counts for none', () {
      final out = [
        _line(5, 'lock $a'),
        _line(5, 'lock $sub'),
        _line(5, rollout(sub, t, session: sub, sub: true)),
      ].join('\n');
      expect(parseCodexSessions(out, [5]), {5: a});
    });

    test('an id that is not UUIDv7 counts by its rollout only', () {
      const v4 = '8215e075-8c72-44b7-85df-f7793bc23d03';
      final out = [
        _line(5, 'lock $v4'),
        _line(5, rollout(v4, t)),
        _line(5, 'lock $a'),
      ].join('\n');
      expect(parseCodexSessions(out, [5]), {5: v4});
    });

    test('random output: order and noise change nothing, and the session is '
        'a thread of its own pid that is no subagent', () {
      final random = Random(11);
      for (var round = 0; round < 300; round++) {
        final lines = <String>[];
        final mains = <int, Set<String>>{};
        for (final pid in [1, 2, 3]) {
          for (var i = random.nextInt(4); i > 0; i--) {
            final id = _v7(
              now.subtract(Duration(minutes: random.nextInt(600))),
              random.nextInt(1 << 20),
            );
            final changed = t - random.nextInt(36000);
            switch (random.nextInt(3)) {
              case 0:
                lines.add(_line(pid, 'lock $id'));
                (mains[pid] ??= {}).add(id);
              case 1:
                lines
                  ..add(_line(pid, 'lock $id'))
                  ..add(_line(pid, rollout(id, changed)));
                (mains[pid] ??= {}).add(id);
              default:
                final parent = mains[pid]?.firstOrNull;
                if (parent == null) continue;
                lines
                  ..add(_line(pid, 'lock $id'))
                  ..add(
                    _line(
                      pid,
                      rollout(id, changed, session: parent, sub: true),
                    ),
                  );
            }
          }
        }
        final found = parseCodexSessions(lines.join('\n'), [1, 2, 3]);
        for (final MapEntry(key: pid, value: id) in found.entries) {
          expect(mains[pid], contains(id), reason: lines.join('\n'));
        }
        expect(found.keys.toSet(), mains.keys.toSet());
        final noisy = [
          ...lines,
          'banner',
          _line(4, 'lock $a'),
          _line(1, 'lock not/an/id'),
          _line(1, rollout(_v7(now, 1 << 30), t + 60)),
        ]..shuffle(random);
        expect(
          parseCodexSessions(noisy.join('\n'), [1, 2, 3]),
          found,
          reason: lines.join('\n'),
        );
      }
    });
  });
}
