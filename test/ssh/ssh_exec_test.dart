import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
// ignore: implementation_imports
import 'package:dartssh2/src/ssh_channel.dart' show SSHChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/ssh_exec.dart';

import '../support/poll.dart';

Stream<List<int>> _chunks(List<List<int>> chunks) => Stream.fromIterable(chunks);

void main() {
  group('sshExecBytes', () {
    const timeout = Duration(seconds: 1);
    const mib = 1024 * 1024;

    test('reads and drops a flood of stderr while the command runs, as the '
        'login shell\'s startup files can print, and still gives stdout and '
        'the exit code', () async {
      final ssh = _FloodingSsh(stderrBytes: 64 * mib);
      final (out, code) = await sshExecBytes(ssh, 'cmd', timeout);
      expect((utf8.decode(out), code), ('out\n', 3));
      expect(ssh.session.taken, 64 * mib);
      // Taken as it came, not kept until stdout ended.
      expect(ssh.session.mostKept, lessThanOrEqualTo(_FloodingSession.chunk));
    });

    test('a failed stderr stream fails nothing', () async {
      final ssh = _FloodingSsh(stderrBytes: mib, stderrFails: true);
      final (out, code) = await sshExecBytes(ssh, 'cmd', timeout);
      expect((utf8.decode(out), code), ('out\n', 3));
    });

    test('stops reading stderr once the read ends at maxBytes', () async {
      final ssh = _FloodingSsh();
      final (out, code) = await sshExecBytes(ssh, 'cmd', timeout, maxBytes: 4);
      expect((utf8.decode(out), code), ('out\n', null));
      expect(ssh.session.taken, greaterThan(0), reason: 'read before the cut');
      await until(() => ssh.session.stderrCancelled, 'stderr cancelled');
    });
  });

  group('stderrExcerpt', () {
    test('keeps stderr under the limit whole, across chunks', () async {
      expect(
        await stderrExcerpt(_chunks([utf8.encode('no such '), utf8.encode('pane')])),
        'no such pane',
      );
      expect(await stderrExcerpt(_chunks([])), '');
    });

    test('keeps exactly maxBytes uncut, and marks one byte more', () async {
      expect(await stderrExcerpt(_chunks([utf8.encode('abcd')]), maxBytes: 4), 'abcd');
      expect(await stderrExcerpt(_chunks([utf8.encode('abcde')]), maxBytes: 4), 'abcd…');
      expect(
        await stderrExcerpt(_chunks([utf8.encode('abcd'), utf8.encode('e')]), maxBytes: 4),
        'abcd…',
      );
    });

    test('reads the rest to the end without keeping it, and keeps '
        'execStderrMax by default', () async {
      var cancelled = false;
      final input = StreamController<List<int>>(onCancel: () => cancelled = true);
      final excerpt = stderrExcerpt(input.stream);
      final kib = List.filled(1024, 0x61);
      for (var i = 0; i < 1024; i++) {
        input.add(kib);
      }
      // Not done until the stream ends: it is still being read.
      var done = false;
      unawaited(excerpt.then((_) => done = true));
      await pumpEventQueue();
      expect(done, isFalse);
      expect(cancelled, isFalse);
      await input.close();
      final text = await excerpt;
      expect(text, '${'a' * execStderrMax}…');
    });

    test('a character cut at the limit, or bad UTF-8, is U+FFFD, not an '
        'error', () async {
      expect(await stderrExcerpt(_chunks([utf8.encode('aé')]), maxBytes: 2), 'a\uFFFD…');
      expect(await stderrExcerpt(_chunks([[0x61, 0xFF, 0x62]])), 'a\uFFFDb');
    });

    test('a read that fails keeps what came before', () async {
      final input = StreamController<List<int>>();
      final excerpt = stderrExcerpt(input.stream);
      input
        ..add(utf8.encode('broken '))
        ..addError(StateError('channel closed'));
      await input.close();
      expect(await excerpt, 'broken ');
    });

    test('property: equals the first maxBytes of all of stderr, marked when '
        'there was more', () async {
      for (var seed = 0; seed < 300; seed++) {
        final random = Random(seed);
        final chunks = [
          for (var i = random.nextInt(6); i > 0; i--)
            [for (var j = random.nextInt(12); j > 0; j--) 0x61 + random.nextInt(3)],
        ];
        final maxBytes = random.nextInt(20);
        final all = [for (final c in chunks) ...c];
        final oracle =
            '${utf8.decode(all.take(maxBytes).toList(), allowMalformed: true)}'
            '${all.length > maxBytes ? '…' : ''}';
        expect(
          await stderrExcerpt(_chunks(chunks), maxBytes: maxBytes),
          oracle,
          reason: 'seed $seed',
        );
      }
    });
  });

  group('cappedStderr', skip: Platform.isLinux ? false : 'needs sh', () {
    const sent = execStderrMax + 1;

    // The shells a PC's sh can be: dash, bash and busybox's.
    for (final shell in ['/usr/bin/dash', '/usr/bin/bash', '/usr/bin/busybox']) {
      final missing = File(shell).existsSync() ? false : '$shell is missing';

      /// The stdout, stderr and exit code of [lines] under [shell], with
      /// stdin closed and SIGPIPE at its default, as sshd leaves it.
      Future<(String, List<int>, int)> run(List<String> lines) async {
        final process = await Process.start('env', [
          '--default-signal=PIPE',
          shell,
          if (shell.endsWith('busybox')) 'sh',
          '-c',
          cappedStderr(lines).join('\n'),
        ]);
        await process.stdin.close();
        final out = process.stdout.transform(utf8.decoder).join();
        final err = process.stderr.expand((b) => b).toList();
        final code = await process.exitCode.timeout(const Duration(seconds: 10));
        return (await out, await err, code);
      }

      test('sends the first execStderrMax + 1 bytes of stderr, all of '
          'stdout in order, and the exit status ($shell)', skip: missing,
          () async {
        for (final (size, status) in [(0, 0), (sent - 1, 65), (sent, 3), (3 * sent, 66)]) {
          final (out, err, code) = await run([
            'echo header',
            if (size > 0) 'printf %0${size}d 0 >&2',
            'echo body',
            'exit $status',
          ]);
          // A list, not a record: equals compares the bytes deeply.
          expect(
            [out, err, code],
            ['header\nbody\n', utf8.encode('0' * min(size, sent)), status],
            reason: 'size $size',
          );
        }
      });

      test('a program that goes on writing to stderr past the cap is not '
          'stopped by it, and fds 6 and 7 are not open in it ($shell)',
          skip: missing, () async {
        final (out, err, code) = await run([
          r'i=0; while [ $i -lt 300 ]; do printf %01024d 0 >&2; i=$((i + 1)); done',
          r'for n in 6 7; do (: >&$n) 2>/dev/null && echo $n; done',
          'echo out',
        ]);
        expect((out, err.length, code), ('out\n', sent, 0));
      });
    }
  });

  group('untilStdinEnds', skip: Platform.isLinux ? false : 'needs sh', () {
    /// What the PC sends of the program's stderr.
    const sent = execStderrMax + 1;
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('shellherd-until-');
      addTearDown(() => dir.delete(recursive: true));
    });

    // The shells a PC's sh can be: dash, bash and busybox's.
    for (final shell in ['/usr/bin/dash', '/usr/bin/bash', '/usr/bin/busybox']) {
      final missing = File(shell).existsSync() ? false : '$shell is missing';

      /// Runs [command] through the lines under [shell]. Its stdin stays
      /// open, as the SSH channel's does, until the test closes it. SIGPIPE
      /// is back to its default, as sshd leaves it: the Dart VM ignores it,
      /// and a child inherits that.
      Future<Process> start(
        String command, {
        String? path,
        List<String> first = const [],
      }) async {
        final process = await Process.start('env', [
          '--default-signal=PIPE',
          if (path != null) 'PATH=$path',
          shell,
          if (shell.endsWith('busybox')) 'sh',
          '-c',
          untilStdinEnds(command, first: first).join('\n'),
        ]);
        addTearDown(() => process.stdin.close().catchError((Object _) {}));
        return process;
      }

      /// The stdout, stderr and exit code of [process], which must exit on
      /// its own.
      Future<(List<int>, List<int>, int)> outcome(Process process) async {
        final out = process.stdout.expand((b) => b).toList();
        final err = process.stderr.expand((b) => b).toList();
        final code = await process.exitCode.timeout(const Duration(seconds: 10));
        return (await out, await err, code);
      }

      test('property: sends the first execStderrMax + 1 bytes of stderr, '
          'all of stdout and the exit status, without stdin ending ($shell)',
          skip: missing, () async {
        final random = Random(1);
        final sizes = [
          0, 1, execStderrMax, sent, sent + 1, 1 << 20,
          for (var i = 0; i < 6; i++) random.nextInt(3 * sent),
        ];
        for (final size in sizes) {
          final bytes = [for (var i = 0; i < size; i++) random.nextInt(256)];
          final file = File('${dir.path}/err')..writeAsBytesSync(bytes);
          final (out, err, code) = await outcome(
            await start('{ cat ${shQuote(file.path)} >&2; echo out; exit 3; }'),
          );
          // A list, not a record: equals compares the bytes deeply.
          expect(
            [utf8.decode(out), err, code],
            ['out\n', bytes.take(sent).toList(), 3],
            reason: 'size $size',
          );
        }
      });

      test('a program that goes on writing to stderr past the cap is not '
          'stopped by it ($shell)', skip: missing, () async {
        // One process writes 300 KiB to stderr, then stdout: SIGPIPE on a
        // write past the cap would end it before "out".
        final (out, err, code) = await outcome(await start(
          r'{ i=0; while [ $i -lt 300 ]; do printf %01024d 0 >&2; '
          r'i=$((i + 1)); done; echo out; exit 3; }',
        ));
        expect((utf8.decode(out), err.length, code), ('out\n', sent, 3));
      });

      test('needs no head -c, which BusyBox can be built without ($shell)',
          // busybox sh runs its own head, not the one on the PATH.
          skip: shell.endsWith('busybox') ? 'busybox ignores the stub' : missing,
          () async {
        final bin = await Directory('${dir.path}/bin').create();
        final head = File('${bin.path}/head')
          ..writeAsStringSync('#!/bin/sh\necho "head: invalid option" >&2\nexit 1\n');
        await Process.run('chmod', ['+x', head.path]);
        final (out, err, code) = await outcome(await start(
          r'{ i=0; while [ $i -lt 16 ]; do printf %01024d 0 >&2; '
          r'i=$((i + 1)); done; echo out; exit 3; }',
          path: '${bin.path}:/usr/bin:/bin',
        ));
        expect((utf8.decode(out), utf8.decode(err), code), ('out\n', '0' * sent, 3));
      });

      test('lines first run before the program and set what it sees '
          '($shell)', skip: missing, () async {
        final (out, err, code) = await outcome(
          await start(r'echo "$v"', first: ['v=set', 'echo header']),
        );
        expect((utf8.decode(out), err.length, code), ('header\nset\n', 0, 0));
      });

      test('lines first run under the same cap, and their exit is the '
          'status ($shell)', skip: missing, () async {
        final (out, err, code) = await outcome(await start(
          'echo never',
          first: [r'printf %08192d 0 >&2', 'echo before', 'exit 66'],
        ));
        expect(
          (utf8.decode(out), utf8.decode(err), code),
          ('before\n', '0' * sent, 66),
        );
      });

      test('leaves neither fd 6 nor fd 7 open in the program ($shell)',
          skip: missing, () async {
        final (out, _, code) = await outcome(await start(
          r'{ for n in 6 7; do (: >&$n) 2>/dev/null && echo $n; done; exit 0; }',
        ));
        expect((utf8.decode(out), code), ('', 0));
      });

      test('the end of stdin stops a program that wrote past the cap '
          '($shell)', skip: missing, () async {
        final pidFile = '${dir.path}/pid';
        final process = await start(
          'sh -c ${shQuote('printf %0${4 * sent}d 0 >&2; '
              'echo \$\$ >${shQuote(pidFile)}; echo ready; exec sleep 60')}',
        );
        final lines = StreamIterator(
          process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
        );
        expect(await lines.moveNext(), isTrue);
        expect(lines.current, 'ready');
        final pid = int.parse((await File(pidFile).readAsString()).trim());
        // A failed check must not leave the sleep running; once it has
        // stopped, its pid may be another process's.
        var stopped = false;
        addTearDown(() => stopped || Process.killPid(pid));
        final err = process.stderr.expand((b) => b).toList();
        await process.stdin.close();
        expect(
          await process.exitCode.timeout(const Duration(seconds: 5)),
          isNot(0),
        );
        expect((await err).length, sent);
        await eventually(
          () async => (await Process.run('kill', ['-0', '$pid'])).exitCode != 0,
          'the program stopped',
          within: const Duration(seconds: 5),
        );
        stopped = true;
        await lines.cancel();
      });
    }
  });
}

/// An SSH link whose one exec prints "out" and exits 3, with stderr as
/// below.
class _FloodingSsh extends Fake implements SSHClient {
  _FloodingSsh({this.stderrBytes, this.stderrFails = false});

  /// How much the exec writes to stderr; without end when null.
  final int? stderrBytes;
  final bool stderrFails;

  late final _FloodingSession session = _FloodingSession(
    stderrBytes,
    stderrFails,
  );

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) async => session;
}

/// A session whose stderr, as dartssh2 4.4.1's `SSHSession`, is a
/// `StreamController` that keeps what nobody reads, filled as the command
/// runs whether anyone listens or not; done once stdout ended.
class _FloodingSession extends Fake implements SSHSession {
  _FloodingSession(this._stderrBytes, this._stderrFails);

  static const chunk = 64 * 1024;

  final int? _stderrBytes;
  final bool _stderrFails;

  late final _stderr = StreamController<Uint8List>(
    onCancel: () => stderrCancelled = true,
  );

  /// The stderr bytes written, and those the reader took.
  var _written = 0;
  var taken = 0;

  /// The most stderr bytes kept unread at once.
  var mostKept = 0;
  var stderrCancelled = false;
  final _done = Completer<void>();

  void _write(Uint8List bytes) {
    _stderr.add(bytes);
    _written += bytes.length;
    if (_written - taken > mostKept) mostKept = _written - taken;
  }

  @override
  late final Stream<Uint8List> stdout = () async* {
    final bytes = Uint8List(chunk);
    try {
      if (_stderrBytes case final total?) {
        // The startup files' flood, then the command's output.
        while (_written < total) {
          _write(bytes);
          if (_stderrFails) _stderr.addError(StateError('channel failed'));
          // A turn of the event loop, as a link's packets take.
          await Future<void>.delayed(Duration.zero);
        }
        yield utf8.encode('out\n');
      } else {
        // Output that reaches the cap once stderr is being read, and stderr
        // that never ends.
        _write(bytes);
        while (taken == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        unawaited(() async {
          while (!stderrCancelled) {
            _write(bytes);
            await Future<void>.delayed(Duration.zero);
          }
        }());
        yield utf8.encode('out\n');
      }
    } finally {
      if (!_done.isCompleted) _done.complete();
    }
  }();

  @override
  late final Stream<Uint8List> stderr = _stderr.stream.map((bytes) {
    taken += bytes.length;
    return bytes;
  });

  @override
  Future<void> get done => _done.future;

  @override
  int get exitCode => 3;

  @override
  // Drained, so that closing it completes.
  StreamSink<Uint8List> get stdin =>
      (StreamController<Uint8List>()..stream.listen(null)).sink;

  @override
  SSHChannel get channel => _Channel();
}

class _Channel extends Fake implements SSHChannel {
  @override
  void destroy() {}
}
