/// The first read of a chat over a real SSH connection to a throwaway sshd,
/// through a [NetProxy] that counts the bytes: the tail read brings the end
/// of a big transcript gzipped, and the live read goes on from its last
/// line. The transcripts live in a throwaway CLAUDE_CONFIG_DIR. Skipped
/// when sshd is missing.
@Tags(['sshd'])
@Timeout(Duration(seconds: 90))
library;

import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';
import 'package:shellherd/herdr/transcript/transcript_command.dart';
import 'package:shellherd/herdr/transcript/transcript_stream.dart';

import '../support/fake_transcripts.dart';
import '../support/net_proxy.dart';
import '../support/poll.dart';
import '../support/test_sshd.dart';

void main() {
  final skip = TestSshd.binary == null ? 'sshd is not installed' : null;

  late Directory config;
  late Directory dir;
  late TestSshd sshd;
  late NetProxy proxy;
  late SSHClient ssh;

  setUp(() async {
    if (skip != null) return;
    config = await Directory.systemTemp.createTemp('shellherd-claude-');
    dir = await Directory('${config.path}/projects/-tmp-app')
        .create(recursive: true);
    sshd = await TestSshd.start(env: {'CLAUDE_CONFIG_DIR': config.path});
    proxy = await NetProxy.start(sshd.port);
    ssh = await sshd.connect(via: proxy.port);
  });
  tearDown(() async {
    if (skip != null) return;
    ssh.close();
    await proxy.close();
    await sshd.stop();
    await config.delete(recursive: true);
  });

  /// Three MiB of transcript, past the tail.
  final lines = [
    for (var i = 0; i < 20000; i++)
      claudeUser('prompt $i: ${'word ' * (i % 50)}', uuid: 'u$i'),
  ];

  /// Reads session [id] with or without [tails] until the chat is live,
  /// and gives the bytes that came over the wire for it.
  Future<(TranscriptStream, int)> firstRead(
    String id, {
    required bool tails,
  }) async {
    final opener = sshTranscriptOpener(ssh);
    final tailReader = sshTranscriptTailReader(ssh);
    final before = proxy.downloaded;
    final stream = TranscriptStream(
      () => opener,
      () => claudeSession(id),
      changes: ValueNotifier(0),
      tails: tails ? () => tailReader : null,
    )..running = true;
    addTearDown(stream.dispose);
    await until(
      () => stream.live.value,
      'a live chat',
      within: const Duration(seconds: 30),
    );
    return (stream, proxy.downloaded - before);
  }

  group('the first read of a chat', skip: skip ?? false, () {
    test('brings a fraction of the end of a big transcript, the end of the '
        'chat of a read of it all, and follows the file', () async {
      final file = File('${dir.path}/big.jsonl')
        ..writeAsStringSync(lines.map((l) => '$l\n').join());
      final size = file.lengthSync();
      expect(size, greaterThan(transcriptTail + 1));

      final (plain, plainBytes) = await firstRead('big', tails: false);
      final (tailed, tailBytes) = await firstRead('big', tails: true);
      expect(plainBytes, greaterThan(transcriptTail), reason: 'the baseline');
      expect(tailBytes, lessThan(plainBytes ~/ 4));
      final all = plain.view.value.items!;
      final end = tailed.view.value.items!;
      expect(end.length, inInclusiveRange(firstReadMessages, all.length - 1));
      expect(end, all.sublist(all.length - end.length));
      expect(tailed.view.value.startsCut, isTrue);

      // The read from the mark follows the file.
      file.writeAsStringSync(
        '${claudeUser('the next one', uuid: 'n1')}\n',
        mode: FileMode.append,
      );
      await until(
        () => tailed.view.value.items!.last == const ChatPrompt('the next one'),
        'the next record',
      );
    });

    test('a small transcript comes whole, and its chat is the same as the '
        'file', () async {
      final few = lines.take(20).toList();
      File('${dir.path}/small.jsonl')
          .writeAsStringSync(few.map((l) => '$l\n').join());
      final (stream, _) = await firstRead('small', tails: true);
      final want = Transcript(AgentKind.claude);
      few.forEach(want.add);
      expect(stream.view.value.items, want.items);
      expect(stream.view.value.startsCut, isFalse);
    });

    test('an earlier load comes gzipped too', () async {
      File('${dir.path}/early.jsonl')
          .writeAsStringSync(lines.map((l) => '$l\n').join());
      final ranges = sshTranscriptRangeReader(ssh);
      final before = proxy.downloaded;
      final bytes = await ranges(claudeSession('early'), (
        inode: await _inodeOf('${dir.path}/early.jsonl'),
        from: 0,
        to: transcriptTail,
      ));
      expect(bytes, hasLength(transcriptTail));
      expect(proxy.downloaded - before, lessThan(transcriptTail ~/ 4));
    });

    test('a range past the end of the file fails as changed, through the '
        'isolate that unpacks it', () async {
      final path = '${dir.path}/short.jsonl';
      File(path).writeAsStringSync('${claudeUser('one')}\n');
      final ranges = sshTranscriptRangeReader(ssh);
      await expectLater(
        ranges(claudeSession('short'), (
          inode: await _inodeOf(path),
          from: 0,
          to: 1000,
        )),
        throwsA(
          isA<TranscriptRangeFailed>().having(
            (e) => e.changed,
            'changed',
            true,
          ),
        ),
      );
    });
  });
}

Future<String> _inodeOf(String path) async =>
    (await Process.run('stat', ['-c', '%i', path])).stdout.toString().trim();
