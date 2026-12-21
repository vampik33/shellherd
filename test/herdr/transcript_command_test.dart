/// transcriptCommand run by a real sh, as sshd would run it.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/transcript_command.dart';
import 'package:shellherd/herdr/transcript/transcript_stream.dart';
import 'package:shellherd/ssh/ssh_exec.dart';

import '../support/fake_transcripts.dart';
import '../support/poll.dart';

const _id = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';

/// The id of the reads the commands make here, and their header's start.
const _readId = '123456789012345678';
const _h = '$transcriptHeader$_readId ';

void main() {
  group('transcriptCommand', skip: Platform.isLinux ? false : 'needs sh', () {
    late Directory home;

    setUp(() async {
      home = await Directory.systemTemp.createTemp('shellherd-tx-');
      addTearDown(() => home.delete(recursive: true));
    });

    /// A transcript of session [id] in [project] under [config], by
    /// default ~/.claude.
    Future<File> transcript(
      String text, {
      String project = '-home-u-app',
      String? config,
      String id = _id,
    }) async {
      final dir = await Directory(
        '${config ?? '${home.path}/.claude'}/projects/$project',
      ).create(recursive: true);
      return File('${dir.path}/$id.jsonl')..writeAsStringSync(text);
    }

    /// Runs the command as sshd would through the login shell [shell], with
    /// only HOME and PATH and [env] set.
    Future<Process> run(
      String id, {
      String shell = '/bin/sh',
      Map<String, String> env = const {},
      TranscriptMark? from,
    }) => Process.start(
      shell,
      ['-c', transcriptCommand(claudeSession(id), readId: _readId, from: from)],
      environment: {'HOME': home.path, 'PATH': '/usr/bin:/bin', ...env},
      includeParentEnvironment: false,
    );

    /// The lines [process] prints, one at a time.
    StreamIterator<String> lines(Process process) => StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );

    Future<void> expectLines(
      StreamIterator<String> out,
      List<Object> want,
    ) async {
      for (final line in want) {
        expect(await out.moveNext(), isTrue, reason: 'no line $line');
        expect(out.current, line);
      }
    }

    /// A header for a file of [size] bytes read from [start].
    Matcher head(int size, {int start = 0}) => matches(
      RegExp('^${RegExp.escape(_h)}$size $start [0-9]+\$'),
    );

    /// The first line [process] prints.
    Future<String> firstLine(Process process) async {
      final out = lines(process);
      expect(await out.moveNext(), isTrue);
      final line = out.current;
      await process.stdin.close();
      await out.cancel();
      return line;
    }

    for (final shell in ['/bin/sh', '/usr/bin/fish']) {
      test(
        'goes on from a mark in the same file ($shell)',
        skip: File(shell).existsSync() ? false : '$shell is missing',
        () async {
          final file = await transcript('{"a":1}\n{"b":2}\n');
          final inode = await inodeOf(file);
          final process = await run(
            _id,
            shell: shell,
            from: (inode: inode, line: 0, offset: 8),
          );
          final out = lines(process);
          // From the last line read, which the reader checks.
          await expectLines(out, [
            '${_h}16 0 $inode',
            '{"a":1}',
            '{"b":2}',
          ]);
          file.writeAsStringSync('{"c":3}\n', mode: FileMode.append);
          await expectLines(out, ['{"c":3}']);
          await process.stdin.close();
          await out.cancel();
        },
      );
    }

    test('a mark at the start of a file starts at its offset', () async {
      final file = await transcript('{"a":1}\n{"b":2}\n');
      final inode = await inodeOf(file);
      final process = await run(_id, from: (inode: inode, line: 8, offset: 8));
      final out = lines(process);
      await expectLines(out, ['${_h}16 8 $inode', '{"b":2}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('a mark past the end of the file starts over', () async {
      final file = await transcript('{"a":1}\n{"b":2}\n');
      final from = (inode: await inodeOf(file), line: 8, offset: 17);
      final process = await run(_id, from: from);
      final out = lines(process);
      await expectLines(out, [head(16), '{"a":1}', '{"b":2}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('a mark in another file starts over', () async {
      final file = await transcript('{"a":1}\n{"b":2}\n');
      final other = '${int.parse(await inodeOf(file)) + 1}';
      final process = await run(_id, from: (inode: other, line: 8, offset: 16));
      final out = lines(process);
      await expectLines(out, [head(16), '{"a":1}', '{"b":2}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('a mark more than the tail behind starts at the tail', () async {
      final size = transcriptTail + 100;
      final file = await transcript('${'x' * (size - 1)}\n');
      final inode = await inodeOf(file);
      expect(
        await firstLine(
          await run(_id, from: (inode: inode, line: 60, offset: 100)),
        ),
        '$_h$size 60 $inode',
        reason: 'grew by exactly the tail: goes on',
      );
      expect(
        await firstLine(
          await run(_id, from: (inode: inode, line: 40, offset: 50)),
        ),
        '$_h$size 99 $inode',
        reason: 'grew by more: the tail and the byte before it',
      );
    });

    test('a mark with no file yet waits and reads it from the start', () async {
      await Directory('${home.path}/.claude/projects').create(recursive: true);
      final process = await run(_id, from: (inode: '5', line: 0, offset: 3));
      final out = lines(process);
      await expectLines(out, ['${_h}0 0 -']);
      await transcript('{"first":1}\n');
      await expectLines(out, ['{"first":1}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('refuses a mark it cannot pass safely', () {
      for (final from in [
        (inode: '', line: 0, offset: 0),
        (inode: '1;x', line: 0, offset: 0),
        (inode: r'$HOME', line: 0, offset: 0),
        (inode: '1 2', line: 0, offset: 0),
        (inode: '1' * 21, line: 0, offset: 0),
        (inode: '1', line: 0, offset: -1),
        (inode: '1', line: -1, offset: 0),
        (inode: '1', line: -1, offset: 5),
        (inode: '1', line: 6, offset: 5),
      ]) {
        expect(
          () => transcriptCommand(claudeSession(_id), readId: _readId, from: from),
          throwsArgumentError,
          reason: '$from',
        );
      }
    });

    for (final shell in ['/bin/sh', '/usr/bin/fish']) {
      test(
        'prints the size, the file, then each line added ($shell)',
        skip: File(shell).existsSync() ? false : '$shell is missing',
        () async {
          // An odd project directory: spaces, $ and ; stay as they are.
          final file = await transcript(
            '{"a":1}\n{"b":2}\n',
            project: r'-home-a b$HOME; x',
          );
          final process = await run(_id, shell: shell);
          final out = lines(process);
          await expectLines(out, [head(16), '{"a":1}', '{"b":2}']);
          file.writeAsStringSync('{"c":3}\n', mode: FileMode.append);
          await expectLines(out, ['{"c":3}']);
          await process.stdin.close();
          expect(
            await process.exitCode.timeout(const Duration(seconds: 5)),
            isNot(0),
          );
          await out.cancel();
        },
      );
    }

    test('CLAUDE_CONFIG_DIR is where Claude Code keeps it then', () async {
      await transcript('{"home":1}\n');
      final config = '${home.path}/other config';
      await transcript('{"config":1}\n', config: config);
      final process = await run(_id, env: {'CLAUDE_CONFIG_DIR': config});
      final out = lines(process);
      await expectLines(out, [head(13), '{"config":1}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('of two transcripts of one session, the newest', () async {
      final old = await transcript('{"old":1}\n', project: 'a');
      await old.setLastModified(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      await transcript('{"new":1}\n', project: 'b');
      final process = await run(_id);
      final out = lines(process);
      await expectLines(out, [head(10), '{"new":1}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('a big file starts with its last part', () async {
      final line = '${'y' * 1023}\n';
      final size = transcriptTail + 10 * line.length + 5;
      final file = await transcript(
        '${'z' * 5}${line * (size ~/ line.length)}',
      );
      final process = await run(_id);
      final out = <int>[];
      final read = process.stdout.listen(out.addAll);
      final start = size - transcriptTail - 1;
      final header = utf8.encode(
        '$_h$size $start ${await inodeOf(file)}\n',
      );
      await until(
        () => out.length >= header.length + transcriptTail + 1,
        'the tail',
      );
      expect(utf8.decode(out.sublist(0, header.length)), utf8.decode(header));
      // One byte more than the tail: the reader drops the line it is in.
      expect(out.length, header.length + transcriptTail + 1);
      await process.stdin.close();
      await process.exitCode.timeout(const Duration(seconds: 5));
      await read.cancel();
    });

    test('the end of stdin stops tail', () async {
      final file = await transcript('');
      final process = await run(_id);
      final out = lines(process);
      expect(await out.moveNext(), isTrue);
      // The header comes before tail starts.
      await eventually(
        () async => (await _tailsOf(file.path)).isNotEmpty,
        'tail started',
        within: const Duration(seconds: 5),
      );
      await process.stdin.close();
      await process.exitCode.timeout(const Duration(seconds: 5));
      await eventually(
        () async => (await _tailsOf(file.path)).isEmpty,
        'tail stopped',
        within: const Duration(seconds: 5),
      );
      await out.cancel();
    });

    test('follows the file it opened, though another is renamed over it '
        'before tail starts', () async {
      final file = await transcript('{"a":1}\n');
      final inode = await inodeOf(file);
      final other = File('${home.path}/other.jsonl')
        ..writeAsStringSync('{"replacement":1}\n');
      // A tail that renames the other file over the transcript first.
      final bin = await Directory('${home.path}/bin').create();
      final tail = File('${bin.path}/tail')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'mv -f -- ${shQuote(other.path)} ${shQuote(file.path)}\n'
          'exec /usr/bin/tail "\$@"\n',
        );
      await Process.run('chmod', ['+x', tail.path]);
      final process = await run(
        _id,
        env: {'PATH': '${bin.path}:/usr/bin:/bin'},
      );
      final out = lines(process);
      await expectLines(out, ['${_h}8 0 $inode', '{"a":1}']);
      await eventually(
        () async => await inodeOf(file) != inode,
        'renamed over',
        within: const Duration(seconds: 5),
      );
      // What the replacement gets does not come either.
      file.writeAsStringSync('{"later":1}\n', mode: FileMode.append);
      await process.stdin.close();
      expect(await out.moveNext(), isFalse);
      await process.exitCode.timeout(const Duration(seconds: 5));
    });

    test('its header is of the file it opened, though another is renamed '
        'over it first', () async {
      final file = await transcript('{"a":1}\n');
      final inode = await inodeOf(file);
      final other = File('${home.path}/other.jsonl')
        ..writeAsStringSync('{"replacement, longer":1}\n');
      // An ls that renames the other file over the transcript first.
      final bin = await Directory('${home.path}/bin').create();
      final ls = File('${bin.path}/ls')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          '[ -e ${shQuote(other.path)} ] && '
          'mv -f -- ${shQuote(other.path)} ${shQuote(file.path)}\n'
          'exec /usr/bin/ls "\$@"\n',
        );
      await Process.run('chmod', ['+x', ls.path]);
      final process = await run(
        _id,
        env: {'PATH': '${bin.path}:/usr/bin:/bin'},
      );
      final out = lines(process);
      await expectLines(out, ['${_h}8 0 $inode', '{"a":1}']);
      expect(await inodeOf(file), isNot(inode), reason: 'renamed over');
      await process.stdin.close();
      await out.cancel();
    });

    test('reads from the start where a read through /dev/fd moves the '
        'offset of the file it opened, as on macOS', () async {
      final file = await transcript('{"a":1}\n{"b":2}\n');
      final process = await run(
        _id,
        env: {'PATH': '${(await _offsetMovingWc(home)).path}:/usr/bin:/bin'},
      );
      final out = lines(process);
      await expectLines(out, [head(16), '{"a":1}', '{"b":2}']);
      file.writeAsStringSync('{"c":3}\n', mode: FileMode.append);
      await expectLines(out, ['{"c":3}']);
      await process.stdin.close();
      await out.cancel();
    });

    test('ends once another file is renamed over the one it reads', () async {
      final file = await transcript('{"a":1}\n');
      final other = File('${home.path}/other.jsonl')
        ..writeAsStringSync('{"replacement":1}\n');
      final process = await run(_id);
      final out = lines(process);
      await expectLines(out, [head(8), '{"a":1}']);
      other.renameSync(file.path);
      // Stdin stays open: the read ends of itself.
      expect(await process.exitCode.timeout(const Duration(seconds: 8)), 0);
      expect(await out.moveNext(), isFalse);
      // The command ends as it signals tail.
      await eventually(
        () async => (await _tailsOf(file.path)).isEmpty,
        'tail stopped',
        within: const Duration(seconds: 5),
      );
    });

    test(
      'a session whose transcript is not written yet waits for it',
      () async {
        await transcript('{}\n', id: 'another-session');
        final process = await run(_id);
        final out = lines(process);
        await expectLines(out, ['${_h}0 0 -']);
        await transcript('{"first":1}\n', project: 'new');
        await expectLines(out, ['{"first":1}']);
        await process.stdin.close();
        await process.exitCode.timeout(const Duration(seconds: 5));
        await out.cancel();
      },
    );

    test('a transcript that appears with more than transcriptTail + 1 bytes '
        'ends the read, sending none of it; one of that many is read from '
        'its start', () async {
      const cut = transcriptTail + 1;
      await Directory('${home.path}/.claude/projects').create(recursive: true);
      // The sh the command runs in: dash, bash and busybox's.
      final bin = await Directory('${home.path}/bin').create();
      final sh = Link('${bin.path}/sh');
      for (final shell in ['dash', 'bash', 'busybox']
          .map((s) => '/usr/bin/$s')
          .where((s) => File(s).existsSync())) {
        if (sh.existsSync()) sh.deleteSync();
        sh.createSync(shell);
        for (final (size, ends) in [(cut + 1, true), (cut, false)]) {
          final process = await run(
            _id,
            env: {'PATH': '${bin.path}:/usr/bin:/bin'},
          );
          final out = lines(process);
          await expectLines(out, ['${_h}0 0 -']);
          final line = 'a' * (size - 1);
          final file = await transcript('$line\n', project: 'new');
          if (ends) {
            expect(await out.moveNext(), isFalse, reason: '$shell, size $size');
            expect(await process.exitCode.timeout(const Duration(seconds: 5)), 0);
          } else {
            await expectLines(out, [line]);
            await process.stdin.close();
            await process.exitCode.timeout(const Duration(seconds: 5));
          }
          await out.cancel();
          await file.delete();
        }
      }
    });

    test('the end of stdin stops the wait for a transcript', () async {
      await Directory('${home.path}/.claude/projects').create(recursive: true);
      final process = await run(_id);
      final out = lines(process);
      await expectLines(out, ['${_h}0 0 -']);
      await process.stdin.close();
      expect(
        await process.exitCode.timeout(const Duration(seconds: 5)),
        isNot(0),
      );
      await out.cancel();
    });

    test('without the projects directory it exits 66 and says why', () async {
      final process = await run(_id);
      final err = process.stderr.transform(utf8.decoder).join();
      await process.stdout.drain<void>();
      expect(await process.exitCode, 66);
      expect(await err, contains('no Claude Code transcripts in'));
    });

    test('refuses an id it cannot pass safely', () {
      for (final id in [
        '',
        '../x',
        'a b',
        "it's",
        r'back\slash',
        r'$HOME',
        'a*',
        'x' * 129,
      ]) {
        expect(
          () => transcriptCommand(claudeSession(id), readId: _readId),
          throwsArgumentError,
          reason: id,
        );
      }
    });

    test('the three commands refuse a read id that is not digits', () {
      const range = (inode: '1', from: 0, to: 1);
      for (final id in ['', 'a1', '1 2', "1'", r'$x', '1' * 21]) {
        expect(
          () => transcriptCommand(claudeSession(_id), readId: id),
          throwsArgumentError,
          reason: id,
        );
        expect(
          () => transcriptTailCommand(claudeSession(_id), readId: id),
          throwsArgumentError,
          reason: id,
        );
        expect(
          () => transcriptRangeCommand(claudeSession(_id), range, readId: id),
          throwsArgumentError,
          reason: id,
        );
      }
    });
  });

  group(
    'transcriptRangeCommand',
    skip: Platform.isLinux ? false : 'needs sh',
    () {
      late Directory home;

      setUp(() async {
        home = await Directory.systemTemp.createTemp('shellherd-txr-');
        addTearDown(() => home.delete(recursive: true));
      });

      Future<File> transcript(List<int> bytes, {String id = _id}) async {
        final dir = await Directory('${home.path}/.claude/projects/-home-u-app')
            .create(recursive: true);
        return File('${dir.path}/$id.jsonl')..writeAsBytesSync(bytes);
      }

      /// Runs the command as sshd would through [shell], with [path] first
      /// on PATH; its output as bytes.
      Future<(List<int>, int, String)> run(
        TranscriptRange range, {
        String shell = '/bin/sh',
        String? path,
      }) async {
        final r = await Process.run(
          shell,
          ['-c', transcriptRangeCommand(claudeSession(_id), range, readId: _readId)],
          environment: {
            'HOME': home.path,
            'PATH': [?path, '/usr/bin:/bin'].join(':'),
          },
          includeParentEnvironment: false,
          stdoutEncoding: null,
        );
        return (r.stdout as List<int>, r.exitCode, '${r.stderr}');
      }

      final content = utf8.encode('{"a":"é"}\n{"b":"日本"}\n{"c":3}\n');

      for (final shell in ['/bin/sh', '/usr/bin/fish']) {
        test(
          'prints the bytes of the range after its header ($shell)',
          skip: File(shell).existsSync() ? false : '$shell is missing',
          () async {
            final inode = await inodeOf(await transcript(content));
            for (final (from, to) in [(0, content.length), (3, 17), (12, 13)]) {
              final range = (inode: inode, from: from, to: to);
              final (out, code, _) = await run(range, shell: shell);
              expect(code, 0);
              expect(
                utf8.decode(out, allowMalformed: true).split('\n').take(2),
                [
                  '$_h${content.length} $from $inode',
                  '${transcriptBodyHeader}gzip',
                ],
              );
              expect(
                transcriptRangeBody(out, range, _readId),
                content.sublist(from, to),
                reason: '$from-$to',
              );
            }
          },
        );
      }

      test('a shorter file gives only the header; no file of the inode '
          'exits 65', () async {
        final inode = await inodeOf(await transcript(content));
        final short = (inode: inode, from: 0, to: content.length + 1);
        final (out, code, _) = await run(short);
        expect(code, 0);
        expect(
          () => transcriptRangeBody(out, short, _readId),
          throwsA(
            isA<TranscriptRangeFailed>().having(
              (e) => e.changed,
              'changed',
              true,
            ),
          ),
        );
        final (_, gone, err) = await run((
          inode: '${int.parse(inode) + 1}',
          from: 0,
          to: 4,
        ));
        expect(gone, 65);
        expect(err, contains('with inode'));
      });

      test('reads the file of the inode where another of the session is '
          'newer', () async {
        final inode = await inodeOf(await transcript(content));
        final dir = await Directory(
          '${home.path}/.claude/projects/-home-u-other',
        ).create(recursive: true);
        File('${dir.path}/$_id.jsonl')
          ..writeAsStringSync('{"other":1}\n{"other":2}\n{"other":3}\n')
          ..setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
        final range = (inode: inode, from: 3, to: 17);
        final (out, code, _) = await run(range);
        expect(code, 0);
        expect(transcriptRangeBody(out, range, _readId), content.sublist(3, 17));
      });

      test('reads the bytes of the file it checked, though another is '
          'renamed over it before the read', () async {
        final file = await transcript(content);
        final inode = await inodeOf(file);
        final other = File('${home.path}/other.jsonl')
          ..writeAsStringSync('{"x":"replacement, as long as the file"}\n');
        expect(other.lengthSync(), greaterThan(content.length));
        // A tail that renames the other file over the transcript first.
        final bin = await Directory('${home.path}/bin').create();
        final tail = File('${bin.path}/tail')
          ..writeAsStringSync(
            '#!/bin/sh\n'
            'mv -f -- ${shQuote(other.path)} ${shQuote(file.path)}\n'
            'exec /usr/bin/tail "\$@"\n',
          );
        await Process.run('chmod', ['+x', tail.path]);
        final range = (inode: inode, from: 3, to: 17);
        final (out, code, _) = await run(range, path: bin.path);
        expect(code, 0);
        expect(await inodeOf(file), isNot(inode), reason: 'renamed over');
        expect(transcriptRangeBody(out, range, _readId), content.sublist(3, 17));
      });

      test('reads the bytes of the range where a read through /dev/fd moves '
          'the offset of the file it opened, as on macOS', () async {
        final inode = await inodeOf(await transcript(content));
        final bin = await _offsetMovingWc(home);
        for (final (from, to) in [(0, content.length), (3, 17)]) {
          final range = (inode: inode, from: from, to: to);
          final (out, code, _) = await run(range, path: bin.path);
          expect(code, 0);
          expect(
            transcriptRangeBody(out, range, _readId),
            content.sublist(from, to),
            reason: '$from-$to',
          );
        }
      });

      test('without a transcript it exits 65, without projects 66', () async {
        final range = (inode: '1', from: 0, to: 4);
        var (_, code, err) = await run(range);
        expect(code, 66);
        expect(err, contains('no Claude Code transcripts in'));
        await transcript(content, id: 'another-session');
        (_, code, err) = await run(range);
        expect(code, 65);
        expect(err, contains('no transcript of session $_id'));
      });

      test('refuses an id or a range it cannot take', () {
        const ok = (inode: '12', from: 0, to: 4);
        expect(
          () => transcriptRangeCommand(claudeSession('a b'), ok, readId: _readId),
          throwsArgumentError,
        );
        for (final range in [
          (inode: '1;x', from: 0, to: 4),
          (inode: '', from: 0, to: 4),
          (inode: '12', from: -1, to: 4),
          (inode: '12', from: 4, to: 4),
          (inode: '12', from: 5, to: 4),
        ]) {
          expect(
            () => transcriptRangeCommand(claudeSession(_id), range, readId: _readId),
            throwsArgumentError,
            reason: '$range',
          );
        }
      });
    },
  );

  group('transcriptRangeBody', () {
    const range = (inode: '7', from: 10, to: 14);

    test('skips what startup files print before the header', () {
      final out = utf8.encode(
        'Welcome!\nnoise $_h${20} 10 7\n'
        '${transcriptBodyHeader}plain\nabcd',
      );
      expect(transcriptRangeBody(out, range, _readId), utf8.encode('abcd'));
    });

    test('skips a header line of no id or another read\'s', () {
      // Of another file: either, taken for the header, would fail the read.
      final out = utf8.encode(
        '${transcriptHeader}20 10 8\n'
        '${transcriptHeader}9$_readId 20 10 8\n'
        '${_h}20 10 7\n${transcriptBodyHeader}plain\nabcd',
      );
      expect(transcriptRangeBody(out, range, _readId), utf8.encode('abcd'));
    });

    test('reads past many short startup lines in linear time', () {
      final out = utf8.encode(
        '${'\n' * (256 * 1024)}$_h${20} 10 7\n'
        '${transcriptBodyHeader}plain\nabcd',
      );
      final watch = Stopwatch()..start();
      expect(transcriptRangeBody(out, range, _readId), utf8.encode('abcd'));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('fails without a header, for another file, or bytes missing', () {
      const plain = '${transcriptBodyHeader}plain';
      for (final text in [
        'abcd',
        '${_h}20 10 8\n$plain\nabcd',
        '${_h}13 10 7\n$plain\nabcd',
        '${_h}20 10 -\n$plain\nabcd',
        '${_h}20 10 7\n$plain\nabc',
        '${_h}20 10 7\n$plain\nabcde',
        '${_h}20 10 7\nabcd',
        '${_h}20 10 7',
      ]) {
        expect(
          () => transcriptRangeBody(utf8.encode(text), range, _readId),
          throwsA(isA<TranscriptRangeFailed>()),
          reason: text,
        );
      }
    });
  });

  group('transcriptBody', () {
    List<int> gzipped(List<int> bytes) => [
      ...utf8.encode('${transcriptBodyHeader}gzip\n'),
      ...gzip.encode(bytes),
    ];
    List<int> plain(List<int> bytes) => [
      ...utf8.encode('${transcriptBodyHeader}plain\n'),
      ...bytes,
    ];
    final content = utf8.encode('{"a":"é"}\n' * 1000);

    test('plain or gzipped, the bytes', () {
      expect(transcriptBody(plain(content), content.length), content);
      expect(transcriptBody(gzipped(content), content.length), content);
      expect(transcriptBody(gzipped(const []), 0), isEmpty);
    });

    Matcher fails(String why) => throwsA(
      isA<TranscriptRangeFailed>().having((e) => e.why, 'why', contains(why)),
    );

    test('a gzip that unpacks to more than the length stops there', () {
      // 64 MiB of zeros: a gzip of 64 KiB.
      final bomb = gzipped(Uint8List(64 * 1024 * 1024));
      expect(bomb.length, lessThan(100 * 1024));
      expect(() => transcriptBody(bomb, 2 * 1024 * 1024), fails('more than'));
      expect(
        () => transcriptBody(gzipped(content), content.length - 1),
        fails('more than'),
      );
    });

    test('a tail header cannot raise the gzip cap past the first tail', () {
      // A header that claims 4 GB, over 64 MiB of zeros in a 64 KiB gzip.
      final out = [
        ...utf8.encode('${_h}4000000000 0 123\n'),
        ...gzipped(Uint8List(64 * 1024 * 1024)),
      ];
      expect(() => transcriptTailBody(out, _readId), fails('longer than'));
    });

    test('a gzip cut short, or not a gzip, fails', () {
      final whole = gzipped(content);
      expect(
        () =>
            transcriptBody(whole.sublist(0, whole.length - 12), content.length),
        throwsA(isA<TranscriptRangeFailed>()),
      );
      expect(
        () => transcriptBody([
          ...utf8.encode('${transcriptBodyHeader}gzip\n'),
          ...content,
        ], content.length),
        fails('does not read'),
      );
    });

    test('fewer bytes than the length, or no body line, fails', () {
      expect(
        () => transcriptBody(gzipped(content), content.length + 1),
        fails('bytes of'),
      );
      expect(
        () => transcriptBody(plain(content), content.length + 1),
        fails('bytes of'),
      );
      expect(() => transcriptBody(content, content.length), fails('no body'));
      expect(() => transcriptBody(const [], 0), fails('no body'));
      expect(
        () => transcriptBody(utf8.encode('${transcriptBodyHeader}zstd\n'), 0),
        fails('no body'),
      );
    });

    test('property: any bytes come back, plain or gzipped, and only at their '
        'length', () {
      for (var seed = 0; seed < 200; seed++) {
        final random = Random(seed);
        // From a single byte value, which packs well, to any byte.
        final values = 1 + random.nextInt(256);
        final bytes = Uint8List.fromList([
          for (var i = random.nextInt(200000); i > 0; i--)
            random.nextInt(values),
        ]);
        for (final out in [plain(bytes), gzipped(bytes)]) {
          expect(
            transcriptBody(out, bytes.length),
            bytes,
            reason: 'seed $seed',
          );
          expect(
            () => transcriptBody(out, bytes.length + 1),
            throwsA(isA<TranscriptRangeFailed>()),
            reason: 'seed $seed: one byte more',
          );
          if (bytes.isNotEmpty) {
            expect(
              () => transcriptBody(out, bytes.length - 1),
              throwsA(isA<TranscriptRangeFailed>()),
              reason: 'seed $seed: one byte less',
            );
          }
        }
      }
    });
  });

  group(
    'transcriptTailCommand',
    skip: Platform.isLinux ? false : 'needs sh',
    () {
      late Directory home;

      setUp(() async {
        home = await Directory.systemTemp.createTemp('shellherd-txt-');
        addTearDown(() => home.delete(recursive: true));
      });

      Future<File> transcript(List<int> bytes) async {
        final dir = await Directory('${home.path}/.claude/projects/-home-u-app')
            .create(recursive: true);
        return File('${dir.path}/$_id.jsonl')..writeAsBytesSync(bytes);
      }

      /// Runs [command], by default the tail read, as sshd would through
      /// [shell], with [path] as PATH; its output as bytes.
      Future<(List<int>, int, String)> run({
        String shell = '/bin/sh',
        String path = '/usr/bin:/bin',
        String? command,
      }) async {
        final r = await Process.run(
          shell,
          ['-c', command ?? transcriptTailCommand(claudeSession(_id), readId: _readId)],
          environment: {'HOME': home.path, 'PATH': path},
          includeParentEnvironment: false,
          stdoutEncoding: null,
        );
        return (r.stdout as List<int>, r.exitCode, '${r.stderr}');
      }

      /// The first two lines of [out]: the header and the body's.
      List<String> heads(List<int> out) =>
          utf8.decode(out, allowMalformed: true).split('\n').take(2).toList();

      final small = utf8.encode('{"a":"é"}\n{"b":"日本"}\n{"c":3}\n');

      test('a header line that startup text prints, of no id or another '
          'read\'s, does not pass for the read\'s',
          skip: File('/usr/bin/bash').existsSync() ? false : 'bash is missing',
          () async {
        final inode = await inodeOf(await transcript(small));
        final rc = File('${home.path}/rc')
          ..writeAsStringSync(
            "echo '${transcriptHeader}999 0 1'\n"
            "echo '${transcriptHeader}9$_readId 999 0 1'\n",
          );
        // bash reads BASH_ENV before the command, as a login shell reads
        // its startup files.
        final r = await Process.run(
          '/usr/bin/bash',
          ['-c', transcriptTailCommand(claudeSession(_id), readId: _readId)],
          environment: {
            'HOME': home.path,
            'PATH': '/usr/bin:/bin',
            'BASH_ENV': rc.path,
          },
          includeParentEnvironment: false,
          stdoutEncoding: null,
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        final out = r.stdout as List<int>;
        expect(
          utf8.decode(out, allowMalformed: true),
          startsWith('${transcriptHeader}999 0 1\n'),
        );
        final tail = transcriptTailBody(out, _readId)!;
        expect((tail.size, tail.start, tail.inode), (small.length, 0, inode));
        expect(tail.bytes, small);
      });

      for (final shell in ['/bin/sh', '/usr/bin/bash', '/usr/bin/fish']) {
        test(
          'a small transcript comes whole, gzipped ($shell)',
          skip: File(shell).existsSync() ? false : '$shell is missing',
          () async {
            final inode = await inodeOf(await transcript(small));
            final (out, code, err) = await run(shell: shell);
            expect(code, 0, reason: err);
            expect(heads(out), [
              '$_h${small.length} 0 $inode',
              '${transcriptBodyHeader}gzip',
            ]);
            final tail = transcriptTailBody(out, _readId)!;
            expect(
              (tail.size, tail.start, tail.inode),
              (small.length, 0, inode),
            );
            expect(tail.bytes, small);
          },
        );
      }

      /// Three MiB of transcript lines, which pack as JSONL does.
      List<int> big() => utf8.encode(
        [
          for (var i = 0; i < 20000; i++)
            '${claudeUser('prompt $i: ${'word ' * (i % 50)}', uuid: 'u$i')}\n',
        ].join(),
      );

      test('a big transcript comes from its last part, a fraction of it on the '
          'wire', () async {
        final content = big();
        expect(content.length, greaterThan(transcriptFirstTail + 1));
        final inode = await inodeOf(await transcript(content));
        final (out, code, err) = await run();
        expect(code, 0, reason: err);
        final tail = transcriptTailBody(out, _readId)!;
        final start = content.length - transcriptFirstTail - 1;
        expect(
          (tail.size, tail.start, tail.inode),
          (content.length, start, inode),
        );
        expect(tail.bytes, content.sublist(start));
        expect(out.length, lessThan(tail.bytes.length ~/ 4));
      });

      /// A directory of links, each [tools] name to its target, for a PATH of
      /// only those.
      Future<String> onlyTools(Map<String, String> tools) async {
        final bin = await Directory('${home.path}/bin').create();
        for (final MapEntry(key: name, value: target) in tools.entries) {
          await Link('${bin.path}/$name').create(target);
        }
        return bin.path;
      }

      test('without gzip, the bytes come plain; a range too', () async {
        final content = big();
        final inode = await inodeOf(await transcript(content));
        final path = await onlyTools({
          'sh': '/usr/bin/dash',
          for (final t in ['ls', 'tail', 'head']) t: '/usr/bin/$t',
        });
        final (out, code, err) = await run(path: path);
        expect(code, 0, reason: err);
        expect(heads(out)[1], '${transcriptBodyHeader}plain');
        final tail = transcriptTailBody(out, _readId)!;
        expect(tail.bytes, content.sublist(tail.start));
        final range = (inode: inode, from: 100, to: 300000);
        final (ranged, rangeCode, rangeErr) = await run(
          path: path,
          command: transcriptRangeCommand(claudeSession(_id), range, readId: _readId),
        );
        expect(rangeCode, 0, reason: rangeErr);
        expect(heads(ranged)[1], '${transcriptBodyHeader}plain');
        expect(
          transcriptRangeBody(ranged, range, _readId),
          content.sublist(100, 300000),
        );
      });

      test(
        "with busybox's sh and tools; a range too",
        skip: File('/usr/bin/busybox').existsSync() ? false : 'no busybox',
        () async {
          final content = big();
          final inode = await inodeOf(await transcript(content));
          final path = await onlyTools({
            for (final t in ['sh', 'ls', 'tail', 'head', 'gzip'])
              t: '/usr/bin/busybox',
          });
          final (out, code, err) = await run(shell: '$path/sh', path: path);
          expect(code, 0, reason: err);
          expect(heads(out)[1], '${transcriptBodyHeader}gzip');
          final tail = transcriptTailBody(out, _readId)!;
          expect(tail.inode, inode);
          expect(tail.bytes, content.sublist(tail.start));
          final range = (inode: inode, from: 100, to: 300000);
          final (ranged, rangeCode, rangeErr) = await run(
            shell: '$path/sh',
            path: path,
            command: transcriptRangeCommand(claudeSession(_id), range, readId: _readId),
          );
          expect(rangeCode, 0, reason: rangeErr);
          expect(heads(ranged)[1], '${transcriptBodyHeader}gzip');
          expect(
            transcriptRangeBody(ranged, range, _readId),
            content.sublist(100, 300000),
          );
        },
      );

      test('an empty transcript gives no bytes', () async {
        await transcript(const []);
        final (out, code, err) = await run();
        expect(code, 0, reason: err);
        final tail = transcriptTailBody(out, _readId)!;
        expect((tail.size, tail.start), (0, 0));
        expect(tail.bytes, isEmpty);
      });

      test(
        'no transcript yet: a header of none; no projects: exit 66',
        () async {
          var (out, code, err) = await run();
          expect(code, 66);
          expect(err, contains('no Claude Code transcripts in'));
          await Directory('${home.path}/.claude/projects')
              .create(recursive: true);
          (out, code, err) = await run();
          expect(code, 0, reason: err);
          expect(heads(out).first, '${_h}0 0 -');
          expect(transcriptTailBody(out, _readId), isNull);
        },
      );

      test('refuses an id it cannot pass safely', () {
        for (final id in ['a b', "a'b", r'a\b', '', 'x' * 129]) {
          expect(
            () => transcriptTailCommand(claudeSession(id), readId: _readId),
            throwsArgumentError,
            reason: id,
          );
        }
      });
    },
  );

  group('transcriptTailBody', () {
    const plain = '${transcriptBodyHeader}plain';

    test('skips what startup files print before the header', () {
      final out = utf8.encode(
        'Welcome!\nnoise ${_h}20 16 7\n$plain\nabcd',
      );
      final tail = transcriptTailBody(out, _readId)!;
      expect((tail.size, tail.start, tail.inode), (20, 16, '7'));
      expect(tail.bytes, utf8.encode('abcd'));
    });

    test('skips a huge line that only looks like a header', () {
      final out = utf8.encode(
        '$_h${'1 ' * (2 * 1024 * 1024)}\n'
        '${_h}20 16 7\n$plain\nabcd',
      );
      final tail = transcriptTailBody(out, _readId)!;
      expect((tail.size, tail.start, tail.inode), (20, 16, '7'));
      expect(tail.bytes, utf8.encode('abcd'));
    });

    test('reads past many short startup lines in linear time', () {
      // 256 Ki empty lines: a search of the rest of the output for each
      // took over 20 s.
      final out = utf8.encode(
        '${'\n' * (256 * 1024)}${_h}20 16 7\n$plain\nabcd',
      );
      final watch = Stopwatch()..start();
      final tail = transcriptTailBody(out, _readId)!;
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect((tail.size, tail.start, tail.inode), (20, 16, '7'));
      expect(tail.bytes, utf8.encode('abcd'));
    });

    test('fails without a header, a start past the end, or bytes missing', () {
      for (final text in [
        'abcd',
        '${_h}20 21 7\n$plain\n',
        '${_h}20 16 7\n$plain\nabc',
        '${_h}20 16 7\nabcd',
      ]) {
        expect(
          () => transcriptTailBody(utf8.encode(text), _readId),
          throwsA(isA<TranscriptRangeFailed>()),
          reason: text,
        );
      }
    });
  });

  group('a Codex session', skip: Platform.isLinux ? false : 'needs sh', () {
    late Directory home;
    const id = '01a22b65-fe94-7cf0-9fb3-79c1c4597309';
    const rewindId = '01a22b65-5829-7cb0-9d96-7ab0d288c868';

    setUp(() async {
      home = await Directory.systemTemp.createTemp('shellherd-txc-');
      addTearDown(() => home.delete(recursive: true));
    });

    /// A rollout of session [sessionId] in the date folders of [codexHome],
    /// by default ~/.codex; with [rewind], the one a rewind writes, of that
    /// rollout id.
    Future<File> rollout(
      String text, {
      String? codexHome,
      String day = '2026/11/30',
      String sessionId = id,
      String? rewind,
    }) async {
      final dir = await Directory(
        '${codexHome ?? '${home.path}/.codex'}/sessions/$day',
      ).create(recursive: true);
      final suffix = rewind == null ? '' : '_$rewind';
      return File(
        '${dir.path}/rollout-2026-11-30T08-40-34-$sessionId$suffix.jsonl',
      )..writeAsStringSync(text);
    }

    /// Sets the time [file] was last written to [ago] before now.
    void writtenAgo(File file, Duration ago) =>
        file.setLastModifiedSync(DateTime.now().subtract(ago));

    Future<ProcessResult> runRead(
      String command, {
      Map<String, String> env = const {},
    }) => Process.run(
      '/bin/sh',
      ['-c', command],
      environment: {'HOME': home.path, 'PATH': '/usr/bin:/bin', ...env},
      includeParentEnvironment: false,
      stdoutEncoding: null,
    );

    /// The first lines of a read of [session], then ends it.
    Future<List<String>> read(
      TranscriptSession session, {
      Map<String, String> env = const {},
      int count = 2,
    }) async {
      final process = await Process.start(
        '/bin/sh',
        ['-c', transcriptCommand(session, readId: _readId)],
        environment: {'HOME': home.path, 'PATH': '/usr/bin:/bin', ...env},
        includeParentEnvironment: false,
      );
      final out = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      final lines = <String>[];
      while (lines.length < count && await out.moveNext()) {
        lines.add(out.current);
      }
      await process.stdin.close();
      await out.cancel();
      return lines;
    }

    test('finds its rollout in the date folders of ~/.codex', () async {
      await rollout(
        '{"other":1}\n',
        sessionId: '01a22b65-0000-7000-8000-000000000000',
      );
      final file = await rollout('{"a":1}\n', day: '2026/10/01');
      final inode = await inodeOf(file);
      expect(await read(codexSession(id)), [
        '${_h}8 0 $inode',
        '{"a":1}',
      ]);
    });

    test('in CODEX_HOME when it is set', () async {
      final codexHome = '${home.path}/elsewhere';
      await rollout('{"home":1}\n');
      final file = await rollout('{"set":1}\n', codexHome: codexHome);
      final inode = await inodeOf(file);
      expect(await read(codexSession(id), env: {'CODEX_HOME': codexHome}), [
        '${_h}10 0 $inode',
        '{"set":1}',
      ]);
    });

    test('not that of a Claude Code session with its id', () async {
      await rollout('{"a":1}\n');
      final dir = await Directory('${home.path}/.claude/projects/p')
          .create(recursive: true);
      File('${dir.path}/$id.jsonl').writeAsStringSync('{"claude":1}\n');
      expect((await read(claudeSession(id))).last, '{"claude":1}');
      expect((await read(codexSession(id))).last, '{"a":1}');
    });

    test('waits for a rollout not written yet', () async {
      await Directory('${home.path}/.codex/sessions').create(recursive: true);
      expect(await read(codexSession(id), count: 1), [
        '${_h}0 0 -',
      ]);
    });

    test('exits 66 without the sessions folder', () async {
      final r = await runRead(transcriptCommand(codexSession(id), readId: _readId));
      expect(r.exitCode, 66);
      expect('${r.stderr}', contains('no Codex transcripts in'));
    });

    test('of an exit-66 message over the stderr cap, sends the first '
        'execStderrMax + 1 bytes, and still exits 66', () async {
      final codexHome = '${home.path}/${'d' * 8000}';
      final r = await runRead(
        transcriptCommand(codexSession(id), readId: _readId),
        env: {'CODEX_HOME': codexHome},
      );
      final message = 'no Codex transcripts in $codexHome/sessions\n';
      expect(
        (r.exitCode, '${r.stderr}'),
        (66, message.substring(0, execStderrMax + 1)),
      );
    });

    test('a tail or range read sends the first execStderrMax + 1 bytes of '
        'an exit-66 message over the stderr cap, and still exits 66', () async {
      final codexHome = '${home.path}/${'d' * 8000}';
      final message = 'no Codex transcripts in $codexHome/sessions\n';
      for (final command in [
        transcriptTailCommand(codexSession(id), readId: _readId),
        transcriptRangeCommand(
          codexSession(id),
          (inode: '7', from: 0, to: 4),
          readId: _readId,
        ),
      ]) {
        final r = await runRead(command, env: {'CODEX_HOME': codexHome});
        expect(
          (r.exitCode, '${r.stderr}'),
          (66, message.substring(0, execStderrMax + 1)),
        );
      }
    });

    test('a range of its rollout', () async {
      final file = await rollout('{"a":1}\n{"b":2}\n');
      final inode = await inodeOf(file);
      final range = (inode: inode, from: 8, to: 16);
      final r = await runRead(transcriptRangeCommand(codexSession(id), range, readId: _readId));
      expect(r.exitCode, 0);
      expect(
        utf8.decode(transcriptRangeBody(r.stdout as List<int>, range, _readId)),
        '{"b":2}\n',
      );
      final none = await runRead(
        transcriptRangeCommand(codexSession('01a22b65-0000'), range, readId: _readId),
      );
      expect(none.exitCode, 65);
    });

    test('after a rewind, reads the newest rollout of the session', () async {
      final first = await rollout('{"old":1}\n');
      final rewound = await rollout('{"new":1}\n', rewind: rewindId);
      // Another session's rewind, written last.
      await rollout(
        '{"other":1}\n',
        sessionId: '01a22b65-0000-7000-8000-000000000000',
        rewind: rewindId,
      );
      writtenAgo(first, const Duration(hours: 1));
      writtenAgo(rewound, const Duration(minutes: 1));
      final inode = await inodeOf(rewound);
      expect(await read(codexSession(id)), [
        '${_h}10 0 $inode',
        '{"new":1}',
      ]);
    });

    test('a read ends once a rewind writes a newer rollout', () async {
      final first = await rollout('{"old":1}\n');
      writtenAgo(first, const Duration(hours: 1));
      final process = await Process.start(
        '/bin/sh',
        ['-c', transcriptCommand(codexSession(id), readId: _readId)],
        environment: {'HOME': home.path, 'PATH': '/usr/bin:/bin'},
        includeParentEnvironment: false,
      );
      final out = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      for (final line in [
        '${_h}10 0 ${await inodeOf(first)}',
        '{"old":1}',
      ]) {
        expect(await out.moveNext(), isTrue, reason: 'no line $line');
        expect(out.current, line);
      }
      await rollout('{"new":1}\n', rewind: rewindId);
      // Stdin stays open: the read ends of itself.
      expect(await process.exitCode.timeout(const Duration(seconds: 8)), 0);
      expect(await out.moveNext(), isFalse);
      // The command ends as it signals tail.
      await eventually(
        () async => (await _tailsOf(first.path)).isEmpty,
        'tail stopped',
        within: const Duration(seconds: 5),
      );
    });

    test('a range of a rewound rollout, by its inode', () async {
      final first = await rollout('{"old":1}\n');
      writtenAgo(first, const Duration(hours: 1));
      final file = await rollout('{"a":1}\n{"b":2}\n', rewind: rewindId);
      final range = (inode: await inodeOf(file), from: 8, to: 16);
      final r = await runRead(transcriptRangeCommand(codexSession(id), range, readId: _readId));
      expect(r.exitCode, 0);
      expect(
        utf8.decode(transcriptRangeBody(r.stdout as List<int>, range, _readId)),
        '{"b":2}\n',
      );
    });

    test('refuses an id it cannot pass safely', () {
      for (final bad in ['', '../x', 'a*', '*', 'a b']) {
        expect(
          () => transcriptCommand(codexSession(bad), readId: _readId),
          throwsArgumentError,
          reason: bad,
        );
      }
    });
  });
}

/// Whether one of the descriptors in [fds], a `/proc/<pid>/fd`, is [path].
bool _opens(String fds, String path) {
  try {
    return Directory(fds).listSync().any((fd) {
      try {
        return Link(fd.path).targetSync() == path;
      } on FileSystemException {
        return false;
      }
    });
  } on FileSystemException {
    return false;
  }
}

/// The inode of [file], as the command prints it.
Future<String> inodeOf(File file) async => (await Process.run('stat', [
  '-c',
  '%i',
  file.path,
])).stdout.toString().trim();

/// The pids of tail processes that follow [path], by name or open.
Future<List<int>> _tailsOf(String path) async {
  final found = <int>[];
  // A process that ends while /proc is listed fails its entry: the listing
  // goes on past it, and it is no tail to find.
  final entries = Directory('/proc').list().handleError(
    (_) {},
    test: (e) => e is PathNotFoundException,
  );
  await for (final dir in entries.where((e) => e is Directory)) {
    final pid = int.tryParse(
      dir.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
    );
    if (pid == null) continue;
    try {
      final args = File('${dir.path}/cmdline').readAsStringSync().split('\x00');
      if (!args.first.endsWith('tail')) continue;
      if (args.contains(path) || _opens('${dir.path}/fd', path)) found.add(pid);
    } on FileSystemException {
      // Gone, or not ours to read.
    }
  }
  return found;
}

/// A bin directory in [home] with a wc that first reads its descriptors 3
/// and 4 to the end, as opening `/dev/fd` on macOS shares their offset.
Future<Directory> _offsetMovingWc(Directory home) async {
  final bin = await Directory('${home.path}/bin').create();
  final wc = File('${bin.path}/wc')
    ..writeAsStringSync(
      '#!/bin/sh\n'
      'cat <&4 >/dev/null 2>&1; cat <&3 >/dev/null 2>&1\n'
      'exec /usr/bin/wc "\$@"\n',
    );
  await Process.run('chmod', ['+x', wc.path]);
  return bin;
}
