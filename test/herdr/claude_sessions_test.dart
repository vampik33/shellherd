/// The Claude Code session lookup for the Herdr app: the remote command
/// run by a local `sh`, and its parser.
@Timeout(Duration(seconds: 30))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/transcript/claude_sessions.dart';


const _id1 = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
const _id2 = '8215e075-8c72-44b7-85df-f7793bc23d03';
const _id3 = '142989e8-15e1-4adb-9046-7d45cb8b3666';

String _file(int pid, String session) =>
    jsonEncode({'pid': pid, 'sessionId': session, 'kind': 'interactive'});

String _line(int pid, String json) => '$claudeSessionMarker$pid $json';

void main() {
  group('claudeSessionsCommand', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('claude-sessions'));
    tearDown(() => dir.deleteSync(recursive: true));

    void session(String configDir, int pid, String body) {
      File('$configDir/sessions/$pid.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(body);
    }

    Future<Map<int, String>> run(
      List<int> pids,
      Map<String, String> environment,
    ) async {
      final r = await Process.run('sh', [
        '-c',
        claudeSessionsCommand(pids),
      ], environment: environment);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return parseClaudeSessions(r.stdout as String, pids);
    }

    test('reads the session of each pid that has a file', () async {
      final config = '${dir.path}/config';
      session(config, 101, _file(101, _id1));
      // Pretty-printed: its newlines are dropped.
      session(
        config,
        102,
        const JsonEncoder.withIndent('  ').convert({
          'pid': 102,
          'sessionId': _id2,
          'note': 'a "quoted" \\ line\nwith a newline',
        }),
      );
      // A file left by an earlier process with the same pid.
      session(config, 104, _file(999, _id3));
      session(config, 105, _file(105, "x'; touch ${dir.path}/pwned; '"));
      session(config, 106, 'not json');
      session(config, 107, '[107]');
      final found = await run(
        [101, 102, 103, 104, 105, 106, 107],
        {'CLAUDE_CONFIG_DIR': config},
      );
      expect(found, {101: _id1, 102: _id2});
      expect(File('${dir.path}/pwned').existsSync(), isFalse);
    });

    test('without CLAUDE_CONFIG_DIR it reads ~/.claude', () async {
      session('${dir.path}/.claude', 7, _file(7, _id1));
      final found = await run(
        [7],
        {'HOME': dir.path, 'PATH': Platform.environment['PATH']!},
      );
      expect(found, {7: _id1});
    });

    test('takes only process ids', () {
      expect(() => claudeSessionsCommand([]), throwsArgumentError);
      expect(() => claudeSessionsCommand([1, 0]), throwsArgumentError);
      expect(() => claudeSessionsCommand([-3]), throwsArgumentError);
    });
  });

  group('parseClaudeSessions', () {
    test('takes asked pids only, and text before the marker', () {
      final out = [
        'Welcome to the box',
        'motd ${_line(5, _file(5, _id1))}',
        _line(6, _file(6, _id2)),
        _line(8, _file(8, _id3)),
        '${claudeSessionMarker}9',
        '${claudeSessionMarker}x {}',
        _line(10, '{"pid":10,"sessionId":7}'),
        _line(11, '{"pid":"11","sessionId":"$_id1"}'),
      ].join('\n');
      expect(parseClaudeSessions(out, [5, 6, 9, 10, 11]), {5: _id1, 6: _id2});
    });

    test('random output: exactly the valid entries of asked pids', () {
      final random = Random(7);
      const ids = [_id1, _id2, _id3, 'abc_DEF-1'];
      for (var round = 0; round < 300; round++) {
        final expected = <int, String>{};
        final asked = <int>{};
        final lines = <String>[];
        final used = <int>{};
        for (var i = random.nextInt(8); i > 0; i--) {
          final pid = 1 + random.nextInt(50);
          if (!used.add(pid)) continue;
          final ask = random.nextBool();
          if (ask) asked.add(pid);
          final id = ids[random.nextInt(ids.length)];
          final noise = random.nextInt(4) == 0 ? 'banner ' : '';
          switch (random.nextInt(4)) {
            case 0:
              lines.add('$noise${_line(pid, _file(pid, id))}');
              if (ask) expected[pid] = id;
            case 1:
              lines.add(_line(pid, _file(pid + 1, id)));
            case 2:
              lines.add(_line(pid, _file(pid, '$id/../x')));
            default:
              lines.add('just text $pid');
          }
        }
        lines.shuffle(random);
        expect(
          parseClaudeSessions(lines.join('\n'), asked),
          expected,
          reason: lines.join('\n'),
        );
      }
    });
  });
}
