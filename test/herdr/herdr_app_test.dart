import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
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
  /// [shell] (a program and its arguments), with [path] as PATH and [dir]
  /// as HOME.
  Future<ProcessResult> run(
    String command, {
    String shell = 'sh',
    String? path,
  }) {
    final [program, ...args] = shell.split(' ');
    return Process.run(
      program,
      [...args, '-c', command],
      environment: {
        'PATH': path ?? '${dir.path}/bin:/usr/bin:/bin',
        'HOME': dir.path,
      },
      includeParentEnvironment: false,
    );
  }

  test('a command that starts a terminal waits for the launch', () {
    Duration wait(String command) => herdrAppTimeout(
      command,
      timeout: const Duration(seconds: 30),
      launch: const Duration(seconds: 50),
    );
    for (final command in ['space.new', 'tab.new', 'pane.split', 'terminal.open']) {
      expect(wait(command), const Duration(seconds: 50), reason: command);
    }
    for (final command in ['space.close', 'tab.close', 'terminal.kill']) {
      expect(wait(command), const Duration(seconds: 30), reason: command);
    }
  });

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

    test(
      'needs no base64, whose decode flag older macOS does not take',
      () async {
        await fakeApp('${dir.path}/bin/herdr-app');
        await File('${dir.path}/bin/base64').writeAsString(
          '#!/bin/sh\necho "base64: invalid option -- d" >&2\nexit 64\n',
        );
        await Process.run('chmod', ['+x', '${dir.path}/bin/base64']);
        final r = await run(herdrAppCommand('space.close', {'id': 'sp1'}));
        expect(r.exitCode, 0, reason: '${r.stdout}');
        expect((r.stdout as String).split('\n')[2], '{"id":"sp1"}');
      },
    );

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
      // shQuote's own quotes are the only ones, and each backslash starts
      // an octal escape, never \' or \\: so fish reads it as sh does.
      final inner = command.substring("sh -c '".length, command.length - 1);
      expect(inner, isNot(contains("'")));
      expect(inner, contains(r'\'));
      expect(inner, isNot(matches(RegExp(r'\\(?![0-7]{3})'))));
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
      String? find(String program) {
        final r = Process.runSync('sh', ['-c', 'command -v $program']);
        return r.exitCode == 0 ? (r.stdout as String).trim() : null;
      }

      final shells = [
        for (final s in ['sh', 'dash', 'bash', 'fish']) ?find(s),
        if (find('busybox') case final path?) '$path sh',
      ];
      // The shells run by their full paths with a PATH of the fake and sh
      // alone: no run reaches a real herdr-app, also once tearDown deletes
      // the fake.
      await Link('${dir.path}/bin/sh').create(shells.first);
      final random = Random(11);
      // A timeout does not stop this body: it stops at the test's end.
      var ended = false;
      addTearDown(() => ended = true);
      for (var i = 0; i < 60 && !ended; i++) {
        final args = {'name': randomText(random), 'folder': randomText(random), 'focus': false};
        Future<void> check(String shell) async {
          final r = await run(herdrAppCommand('space.new', args), shell: shell, path: '${dir.path}/bin');
          expect(r.exitCode, 0, reason: '$shell: ${r.stdout}');
          final lines = const LineSplitter().convert(r.stdout as String);
          // The JSON has no raw newline: jsonEncode escapes it.
          expect(jsonDecode(lines[2]), args, reason: '$shell: ${jsonEncode(args)}');
        }

        // Each run starts about four processes: 60 cases × 5 shells one
        // after another near the test's 30 s on a loaded machine.
        await Future.wait([for (final shell in shells) check(shell)]);
      }
    });
  });

  group('sshHerdrApp', () {
    Matcher fails(Object message) => throwsA(
      isA<HerdrAppException>().having((e) => e.message, 'message', message),
    );

    for (final error in [
      SSHChannelOpenError(2, 'open failed'),
      SSHStateError('Transport is closed'),
    ]) {
      test('a link that fails with ${error.runtimeType} is a '
          'HerdrAppException', () async {
        await expectLater(
          sshHerdrApp(_Ssh(error))('space.close', {'id': 'sp1'}),
          fails(
            allOf(contains('$error'), endsWith('It may have happened anyway.')),
          ),
        );
      });
    }

    test('no answer says that it may have happened anyway', () async {
      await expectLater(
        sshHerdrApp(
          _Ssh(null),
          timeout: const Duration(seconds: 1),
          launchTimeout: const Duration(seconds: 1),
        )(
          'space.new',
          {'name': 'api'},
        ),
        fails(
          'The Herdr app did not answer within 1 s. It may have happened '
          'anyway.',
        ),
      );
    });
  });

  group('checkHerdrAppReply', () {
    Matcher says(Object message) =>
        throwsA(isA<HerdrAppException>().having((e) => e.message, 'message', message));

    test('a command that worked gives its reply, or none', () {
      expect(
        checkHerdrAppReply('{"space":"sp1","tab":"tb1","terminal":"t7"}\n', 0),
        {'space': 'sp1', 'tab': 'tb1', 'terminal': 't7'},
      );
      expect(checkHerdrAppReply('', 0), isEmpty);
      expect(checkHerdrAppReply('done\n', 0), isEmpty);
      expect(checkHerdrAppReply('["t7"]', 0), isEmpty);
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

    test('says when nothing ran, and only then', () {
      bool? nothingRan(String out, int? code) {
        try {
          checkHerdrAppReply(out, code);
          return null;
        } on HerdrAppException catch (e) {
          return e.nothingRan;
        }
      }

      expect(nothingRan('herdr-app: no Herdr window at /x.sock\n', 2), isTrue);
      expect(nothingRan('herdr-app is not on the PATH or in ~/.local/bin\n', 127), isTrue);
      expect(nothingRan('{"error":"no running terminal \\"t5\\""}\n', 1), isTrue);
      expect(nothingRan('{"error":"no running terminal \\"t5\\""}\n', null), isTrue);
      // Other refusals are not known to come before the window acts.
      expect(nothingRan('{"error":"no space sp9"}\n', 1), isFalse);
      // The window took the command and may still run it.
      expect(nothingRan('{"error":"the window did not answer"}\n', 1), isFalse);
      expect(nothingRan('', null), isFalse);
      expect(nothingRan('{"space":"sp1"', null), isFalse);
      expect(nothingRan('herdr-app: bad flag\n', 2), isFalse);
      expect(nothingRan('', 1), isFalse);
      expect(nothingRan('{}', 0), isNull);
    });

    test('a window that did not answer may have done it', () {
      expect(
        () => checkHerdrAppReply('{"error":"the window did not answer"}\n', 1),
        says('The Herdr app did not answer in time. It may have happened anyway.'),
      );
    });

    test('anything else shows as it came', () {
      expect(() => checkHerdrAppReply('herdr-app: bad flag\n', 2), says('herdr-app: bad flag'));
      expect(() => checkHerdrAppReply('{"error":3}', 1), says('{"error":3}'));
      expect(() => checkHerdrAppReply('', 1), says('herdr-app ended with exit code 1.'));
    });

    // sshExec gives no exit status when the link drops after the command
    // started, which may have made the change.
    test('no exit status may have done it', () {
      expect(
        () => checkHerdrAppReply('', null),
        says('herdr-app gave no exit status. It may have happened anyway.'),
      );
      expect(
        () => checkHerdrAppReply('{"space":"sp1"', null),
        says(
          'herdr-app gave no exit status: {"space":"sp1". It may have '
          'happened anyway.',
        ),
      );
      expect(
        () => checkHerdrAppReply('{"error":"no space sp9"}\n', null),
        says('no space sp9'),
      );
    });
  });
}

/// An SSH link whose exec fails with [error], or never answers without
/// one.
class _Ssh extends Fake implements SSHClient {
  _Ssh(this.error);

  final Object? error;

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) => switch (error) {
    final error? => Future.error(error),
    null => Completer<SSHSession>().future,
  };
}
