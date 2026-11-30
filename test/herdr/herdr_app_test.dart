import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/herdr_app.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('herdr_app_test');
  });

  tearDown(() => dir.delete(recursive: true));

  /// A herdr-app at [path] that prints each argument on a line of its own,
  /// and something on stderr, which must come back too.
  Future<void> fakeApp(String path) async {
    await File(path).parent.create(recursive: true);
    await File(path).writeAsString(
      '#!/bin/sh\nprintf "%s\\n" "\$@"\necho "from stderr" >&2\n',
    );
    await Process.run('chmod', ['+x', path]);
  }

  /// Runs [command] as the SSH server would, through a login shell
  /// [shell], with [path] as PATH and [dir] as HOME.
  Future<ProcessResult> run(String command, {String shell = 'sh', String? path}) =>
      Process.run(
        shell,
        ['-c', command],
        environment: {'PATH': path ?? '${dir.path}/bin:/usr/bin:/bin', 'HOME': dir.path},
        includeParentEnvironment: false,
      );

  group('herdrAppCommand', () {
    test('runs herdr-app do with the arguments as one JSON object', () async {
      await fakeApp('${dir.path}/bin/herdr-app');
      final r = await run(herdrAppCommand('space.new', {'name': 'api', 'focus': false}));
      expect(r.exitCode, 0);
      expect(r.stdout, 'do\nspace.new\n{"name":"api","focus":false}\nfrom stderr\n');
    });

    test('finds herdr-app in ~/.local/bin when the PATH has none', () async {
      await fakeApp('${dir.path}/.local/bin/herdr-app');
      final r = await run(herdrAppCommand('space.close', {'id': 'sp1'}));
      expect(r.exitCode, 0);
      expect((r.stdout as String).split('\n')[1], 'space.close');
    });

    test('says so when there is no herdr-app', () async {
      final r = await run(herdrAppCommand('space.close', {'id': 'sp1'}));
      expect(r.exitCode, 127);
      expect(
        () => checkHerdrAppReply(r.stdout as String, r.exitCode),
        throwsA(
          isA<HerdrAppException>().having(
            (e) => e.message,
            'message',
            contains('not on the PATH'),
          ),
        ),
      );
    });

    test('takes only command names', () {
      for (final bad in ['', 'space.new; rm -rf ~', 'Space.New', 'space.', '.x', 'a b']) {
        expect(() => herdrAppCommand(bad, {}), throwsArgumentError, reason: bad);
      }
    });

    test('nothing the user types reaches the shell as a quote or backslash', () {
      final command = herdrAppCommand('space.new', {
        'name': "it's \\ \"\$(rm -rf ~)\" `id`",
        'folder': '~/a b/\n',
      });
      // shQuote's own quotes are the only ones, so fish reads it as sh does.
      final inner = command.substring("sh -c '".length, command.length - 1);
      expect(inner, isNot(contains("'")));
      expect(inner, isNot(contains(r'\')));
    });

    /// Text with what shells treat as special, and any Unicode.
    String randomText(Random random) {
      const special = ['\'', '"', r'\', r'$', '`', '\n', ' ', ';', '&', '|', '*', '~', '#', '!', '%'];
      return [
        for (var i = 0; i < random.nextInt(24); i++)
          random.nextBool()
              ? special[random.nextInt(special.length)]
              : String.fromCharCode(0x20 + random.nextInt(0x2000)),
      ].join();
    }

    test('any name and folder arrive as they were typed', () async {
      await fakeApp('${dir.path}/bin/herdr-app');
      final shells = [
        'sh',
        for (final s in ['bash', 'fish'])
          if (Process.runSync('sh', ['-c', 'command -v $s']).exitCode == 0) s,
      ];
      final random = Random(11);
      for (var i = 0; i < 60; i++) {
        final args = {'name': randomText(random), 'folder': randomText(random), 'focus': false};
        for (final shell in shells) {
          final r = await run(herdrAppCommand('space.new', args), shell: shell, path: '${dir.path}/bin:${Platform.environment['PATH']}');
          expect(r.exitCode, 0, reason: '$shell: ${r.stdout}');
          final lines = const LineSplitter().convert(r.stdout as String);
          // The JSON has no raw newline: jsonEncode escapes it.
          expect(jsonDecode(lines[2]), args, reason: '$shell: ${jsonEncode(args)}');
        }
      }
    });
  });

  group('checkHerdrAppReply', () {
    Matcher says(Object message) =>
        throwsA(isA<HerdrAppException>().having((e) => e.message, 'message', message));

    test('a command that worked', () {
      checkHerdrAppReply('{"space":"sp1","tab":"tb1","terminal":"t7"}\n', 0);
    });

    test('no window', () {
      expect(
        () => checkHerdrAppReply(
          'herdr-app: no Herdr window at /home/u/.config/herdr-app/herdr-app.sock: '
          'No such file or directory (os error 2)\n',
          2,
        ),
        says('The Herdr app is not open on the PC.'),
      );
    });

    test("the window's refusal", () {
      expect(() => checkHerdrAppReply('{"error":"no space sp9"}\n', 1), says('no space sp9'));
    });

    test('anything else shows as it came', () {
      expect(() => checkHerdrAppReply('herdr-app: bad flag\n', 2), says('herdr-app: bad flag'));
      expect(() => checkHerdrAppReply('{"error":3}', 1), says('{"error":3}'));
      expect(() => checkHerdrAppReply('', 1), says('herdr-app ended with exit code 1.'));
      expect(
        () => checkHerdrAppReply('', null),
        says('herdr-app ended with exit code unknown.'),
      );
    });
  });
}
