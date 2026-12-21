/// TranscriptStream with a fake opener, on the real clock.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/earlier_load.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';
import 'package:shellherd/herdr/transcript/transcript_stream.dart';
import 'package:shellherd/ssh/ssh_exec.dart';

import '../support/fake_transcripts.dart';
import '../support/poll.dart';

/// Long enough for a step that should not happen to show.
const _settle = Duration(milliseconds: 30);

void main() {
  late FakeTranscripts transcripts;
  late ValueNotifier<int> changes;
  TranscriptOpener? opener;
  TranscriptRangeReader? rangeReader;
  TranscriptSession? session;
  late TranscriptStream stream;

  setUp(() {
    transcripts = FakeTranscripts();
    changes = ValueNotifier(0);
    opener = transcripts.open;
    rangeReader = null;
    session = claudeSession('s1');
    stream = TranscriptStream(
      () => opener,
      () => session,
      changes: changes,
      ranges: () => rangeReader,
      openTimeout: const Duration(milliseconds: 300),
      retryDelay: const Duration(milliseconds: 10),
    );
  });
  tearDown(() => stream.dispose());

  List<ChatItem>? items() => stream.view.value.items;
  void change() => changes.value++;

  test(
    'reads nothing until it runs, then the transcript of the pane',
    () async {
      await Future<void>.delayed(_settle);
      expect(transcripts.opened, isEmpty);
      stream.running = true;
      await until(
        () => transcripts.opened.isNotEmpty,
        'transcripts.opened.isNotEmpty',
      );
      expect(transcripts.last.session, session);
      transcripts.last.file([
        claudeUser('hi'),
        claudeAssistant([claudeText('hello')]),
      ]);
      await until(() => items()?.length == 2, 'items()?.length == 2');
      expect(items(), const [ChatPrompt('hi'), ChatReply('hello')]);
      expect(stream.view.value.startsCut, isFalse);
    },
  );

  test('lines before the header are the shell talking', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last
      ..text('Welcome!\n${claudeUser('not read')}\n')
      ..file([claudeUser('read')]);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('read')]);
  });

  test('a header line from startup text, of no id or another read\'s, is '
      'the shell talking', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final other = '${transcripts.last.readId}9';
    transcripts.last
      ..text(
        '${transcriptHeader}999999 0 1\n'
        '$transcriptHeader$other 999999 0 1\n',
      )
      ..file([claudeUser('read')]);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('read')]);
  });

  test('each read has an id of its own', () async {
    stream.running = true;
    await until(() => transcripts.opened.isNotEmpty, 'a read');
    transcripts.last
      ..file([claudeUser('one')])
      ..close();
    await until(() => transcripts.opened.length == 2, 'a second read');
    final [first, second] = [for (final r in transcripts.opened) r.readId];
    expect(transcriptReadId.hasMatch(first), isTrue);
    expect(second, isNot(first));
  });

  test(
    'shows nothing until the end of the file came, then each record',
    () async {
      stream.running = true;
      await until(
        () => transcripts.opened.isNotEmpty,
        'transcripts.opened.isNotEmpty',
      );
      final first = '${claudeUser('one')}\n';
      final second = '${claudeUser('two')}\n';
      final channel = transcripts.last
        ..header(utf8.encode(first + second).length)
        ..text(first);
      await Future<void>.delayed(_settle);
      expect(items(), isNull, reason: 'half of the start is not shown');
      channel.text(second);
      await until(() => items()?.length == 2, 'items()?.length == 2');
      channel.text('${claudeUser('three')}\n');
      await until(() => items()?.length == 3, 'items()?.length == 3');
    },
  );

  test('a last record without its newline does not hold back the ones '
      'before it, and shows once its newline comes', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final whole = '${claudeUser('one')}\n';
    final partial = claudeUser('two');
    transcripts.last
      ..header(utf8.encode(whole + partial).length)
      ..text(whole)
      ..text(partial);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('one')]);
    transcripts.last.text('\n');
    await until(() => items()?.length == 2, 'items()?.length == 2');
    expect(items(), const [ChatPrompt('one'), ChatPrompt('two')]);
  });

  test('a line over the cap is dropped and the chat still loads', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final huge = '${'x' * maxTranscriptLine}x\n';
    // Longer than the tail: the read starts cut, and the records after
    // the dropped line show once all of its bytes came.
    final body = 'cut"}}\n$huge${claudeUser('one')}\n';
    transcripts.last
      ..header(utf8.encode(body).length)
      ..text(body);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('one')]);
    expect(stream.view.value.startsCut, isTrue);
    transcripts.last.text('$huge${claudeUser('two')}\n');
    await until(() => items()?.length == 2, 'items()?.length == 2');
  });

  test('a cut start drops its first line and says so', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final rest = '${claudeUser('whole')}\n';
    final cut = 'er", "content": "cut"}}\n';
    // A file bigger than the tail: the read starts with its last part.
    // The read starts one byte before the tail.
    final tail =
        '${'x' * (transcriptTail + 1 - cut.length - rest.length - 1)}\n';
    expect(utf8.encode(cut + tail + rest).length, transcriptTail + 1);
    transcripts.last
      ..header(transcriptTail * 3)
      ..text(cut)
      ..text(tail)
      ..text(rest);
    // The first line, cut, is dropped whatever it holds; the filler line
    // is no record.
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('whole')]);
    expect(stream.view.value.startsCut, isTrue);
  });

  test('a cut that falls where a record starts keeps that record', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final first = '${claudeUser('first')}\n';
    final rest = '${claudeUser('whole')}\n';
    final filler =
        '${'x' * (transcriptTail - first.length - rest.length - 1)}\n';
    // The byte before the tail is the newline of the record before it.
    final read = '\n$first$filler$rest';
    expect(utf8.encode(read).length, transcriptTail + 1);
    transcripts.last
      ..header(transcriptTail * 3)
      ..text(read);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('first'), ChatPrompt('whole')]);
    expect(stream.view.value.startsCut, isTrue);
  });

  test('a file one byte longer than the tail is read whole', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    final first = '${claudeUser('first')}\n';
    final body = '$first${'x' * (transcriptTail - first.length)}\n';
    expect(utf8.encode(body).length, transcriptTail + 1);
    transcripts.last
      ..header(transcriptTail + 1)
      ..text(body);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('first')]);
    expect(stream.view.value.startsCut, isFalse);
  });

  test('a huge line that only looks like a header is skipped, and the '
      'header after it opens the chat', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last
      ..text('${transcripts.last.marker}${'1 ' * (2 * 1024 * 1024)}\n')
      ..file([claudeUser('read')]);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('read')]);
  });

  test('a huge malformed line that ends in a plausible header does not '
      'pass for the header after it', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last
      ..text(
        '${transcripts.last.marker}${'1 ' * (2 * 1024 * 1024)}'
        '${transcripts.last.marker}999999 0 1\n',
      )
      ..file([claudeUser('read')]);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('read')]);
  });

  test('startup text without a newline before the header', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last
      ..text('Welcome!')
      ..file([claudeUser('read')]);
    await until(() => items() != null, 'items() != null');
    expect(items(), const [ChatPrompt('read')]);
  });

  test('retryWait doubles from the second failure, up to the most', () {
    const first = Duration(seconds: 1);
    const most = Duration(seconds: 30);
    expect(
      [for (var f = 0; f <= 7; f++) retryWait(f, first, most).inSeconds],
      [1, 1, 2, 4, 8, 16, 30, 30],
    );
    expect(retryWait(1000, first, most), most);
  });

  test('reads that end with nothing new start again ever later; one that '
      'brings a record makes the next wait short again', () async {
    stream.dispose();
    stream = TranscriptStream(
      () => opener,
      () => session,
      changes: changes,
      retryDelay: const Duration(milliseconds: 100),
      maxRetryDelay: const Duration(seconds: 10),
    )..running = true;
    Future<void> opened(int n) => until(
      () => transcripts.opened.length == n,
      '$n reads',
      within: const Duration(seconds: 10),
    );
    await opened(1);
    // Five reads that end at once, with an empty file.
    for (var n = 1; n <= 5; n++) {
      transcripts.last
        ..header(0)
        ..close();
      await opened(n + 1);
    }
    // One that brings a record.
    transcripts.last
      ..header(0)
      ..text('${claudeUser('new')}\n')
      ..close();
    await opened(7);
    final at = transcripts.openedAt;
    final gaps = [
      for (var i = 1; i < at.length; i++)
        at[i].difference(at[i - 1]).inMilliseconds,
    ];
    const waits = [100, 200, 400, 800, 1600];
    for (var i = 0; i < waits.length; i++) {
      expect(gaps[i], greaterThanOrEqualTo(waits[i]), reason: 'gaps $gaps');
    }
    expect(gaps.last, lessThan(1600), reason: 'gaps $gaps');
  });

  test('a new link after a failed read opens one read', () async {
    // As the pane screen does: no read runs while the read is unavailable,
    // so clearing it starts one at once.
    stream.unavailable.addListener(
      () => stream.running = !stream.unavailable.value,
    );
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last.fail(StateError('exit 66: cannot read'));
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    final next = FakeTranscripts();
    opener = next.open;
    change();
    await until(() => next.opened.isNotEmpty, 'the new read');
    await Future<void>.delayed(_settle);
    expect(next.opened, hasLength(1));
  });

  test(
    'a read that fails before its header falls back; a new link clears it',
    () async {
      stream.running = true;
      await until(
        () => transcripts.opened.isNotEmpty,
        'transcripts.opened.isNotEmpty',
      );
      transcripts.last.fail(
        const HerdrConnectException('transcript read', 'exit 66: cannot read'),
      );
      await until(() => stream.unavailable.value, 'stream.unavailable.value');
      expect(stream.whyUnavailable, contains('cannot read'));
      expect(stream.canRead, isFalse);
      opener = FakeTranscripts().open;
      change();
      expect(stream.unavailable.value, isFalse);
    },
  );

  test('a read that fails before its header is tried again ever later '
      'while the pane shows its text, until one has its header', () async {
    // As the pane screen does: no read runs while the read is unavailable.
    stream.unavailable.addListener(
      () => stream.running = !stream.unavailable.value,
    );
    stream.running = true;
    Future<void> opened(int n) =>
        until(() => transcripts.opened.length == n, '$n reads');
    await opened(1);
    final failed = [DateTime.now()];
    // Before the agent's first transcript, its directory can be missing.
    transcripts.last.fail(
      const ExecFailed('transcript read', 66, 'no Claude Code transcripts'),
    );
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    expect(stream.whyUnavailable, contains('no Claude Code transcripts'));
    await opened(2);
    expect(stream.unavailable.value, isTrue, reason: 'no header yet');
    failed.add(DateTime.now());
    transcripts.last.fail(StateError('channel refused'));
    await opened(3);
    expect(stream.whyUnavailable, contains('channel refused'));
    transcripts.last.file([claudeUser('hi')]);
    await until(() => !stream.unavailable.value, 'the read works again');
    expect(stream.whyUnavailable, isNull);
    await until(() => items()?.length == 1, 'items()?.length == 1');
    expect(transcripts.opened, hasLength(3), reason: 'the same read goes on');
    expect(transcripts.last.closed, isFalse);
    // From each failure to the next try: retryDelay, then twice that.
    final waits = [
      for (var i = 0; i < 2; i++)
        transcripts.openedAt[i + 1].difference(failed[i]).inMilliseconds,
    ];
    expect(waits[0], greaterThanOrEqualTo(10), reason: '$waits');
    expect(waits[1], greaterThanOrEqualTo(20), reason: '$waits');
  });

  test('a try that has its header while the chat does not run ends, and '
      'the next run reads', () async {
    stream.running = true;
    await until(() => transcripts.opened.length == 1, 'the read');
    transcripts.last.fail(StateError('channel refused'));
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    stream.running = false;
    await until(() => transcripts.opened.length == 2, 'the try');
    transcripts.last.file([claudeUser('hi')]);
    await until(() => !stream.unavailable.value, 'the read works again');
    expect(transcripts.last.closed, isTrue);
    stream.running = true;
    await until(() => transcripts.opened.length == 3, 'the next read');
    transcripts.last.file([claudeUser('hi')]);
    await until(() => items()?.length == 1, 'items()?.length == 1');
  });

  test('a try on its way when the chat stops running goes on, and its '
      'header ends the failure', () async {
    stream.running = true;
    await until(() => transcripts.opened.length == 1, 'the read');
    transcripts.last.fail(StateError('channel refused'));
    await until(() => transcripts.opened.length == 2, 'the try');
    stream.running = false;
    transcripts.last.file([claudeUser('hi')]);
    await until(() => !stream.unavailable.value, 'the read works again');
    expect(transcripts.last.closed, isTrue);
  });

  test('a read whose command cannot be made for the session is not tried '
      'again', () async {
    transcripts.failOpen = ArgumentError.value('x', 'session');
    stream.running = true;
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    await Future<void>.delayed(_settle * 3);
    expect(transcripts.opened, isEmpty);
  });

  test('a read without a header in time falls back', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    expect(transcripts.last.closed, isTrue);
  });

  test('an open that fails falls back with the reason', () async {
    transcripts.failOpen = StateError('channel refused');
    stream.running = true;
    await until(() => stream.unavailable.value, 'stream.unavailable.value');
    expect(stream.whyUnavailable, contains('channel refused'));
  });

  test('a read that ends after its header starts again and keeps the chat '
      'until the new one is in', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last.file([claudeUser('one')]);
    await until(() => items()?.length == 1, 'items()?.length == 1');
    final shown = <List<ChatItem>?>[];
    stream.view.addListener(() => shown.add(items()));
    transcripts.last.close();
    await until(
      () => transcripts.opened.length == 2,
      'transcripts.opened.length == 2',
    );
    final body = '${claudeUser('one')}\n${claudeUser('two')}\n';
    transcripts.last
      ..header(utf8.encode(body).length)
      ..text(body.substring(0, 10));
    await Future<void>.delayed(_settle);
    expect(items(), const [ChatPrompt('one')]);
    transcripts.last.text(body.substring(10));
    await until(() => items()?.length == 2, 'items()?.length == 2');
    expect(shown.every((s) => s != null && s.isNotEmpty), isTrue);
    expect(stream.unavailable.value, isFalse);
  });

  test('a new session clears the chat and reads its transcript', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    transcripts.last.file([claudeUser('old')]);
    await until(() => items() != null, 'items() != null');
    final old = transcripts.last;
    session = claudeSession('s2');
    change();
    expect(items(), isNull);
    expect(old.closed, isTrue);
    await until(
      () => transcripts.opened.length == 2,
      'transcripts.opened.length == 2',
    );
    expect(transcripts.last.session, session);
  });

  group('a parse off the UI isolate', () {
    late Completer<void> gate;
    late int runs;

    setUp(() {
      gate = Completer();
      runs = 0;
      stream.dispose();
      stream = TranscriptStream(
        () => opener,
        () => session,
        changes: changes,
        ranges: () => rangeReader,
        openTimeout: const Duration(milliseconds: 300),
        retryDelay: const Duration(milliseconds: 10),
        parseRunner: (parse) async {
          runs++;
          await gate.future;
          return parse();
        },
      );
    });

    final big = 'x' * offIsolateLine;

    /// Starts a read of a file of one small line, then sends [big] and a
    /// small line, and waits until the large one is in the runner.
    Future<void> sendBig() async {
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      transcripts.last.file([claudeUser('first')]);
      await until(() => items()?.length == 1, 'the first line');
      expect(runs, 0, reason: 'a small line is parsed in place');
      transcripts.last.text('${claudeUser(big)}\n${claudeUser('second')}\n');
      await until(() => runs == 1, 'the large line in the runner');
    }

    test('takes a large line, and no later line overtakes it', () async {
      await sendBig();
      transcripts.last.text('${claudeUser('third')}\n');
      await Future<void>.delayed(_settle);
      expect(items(), const [ChatPrompt('first')], reason: 'none overtakes it');
      gate.complete();
      await until(() => items()?.length == 4, 'all lines');
      expect(items(), [
        const ChatPrompt('first'),
        ChatPrompt(big),
        const ChatPrompt('second'),
        const ChatPrompt('third'),
      ]);
      expect(runs, 1, reason: 'small lines are parsed in place');
    });

    test('a line parsed after a new session started is dropped', () async {
      await sendBig();
      session = claudeSession('s2');
      change();
      await until(() => transcripts.opened.length == 2, 'the next read');
      transcripts.last.file([claudeUser('new')]);
      await until(() => items()?.length == 1, 'the new chat');
      gate.complete();
      await Future<void>.delayed(_settle);
      expect(items(), const [ChatPrompt('new')]);
    });

    test('a line parsed after dispose changes nothing', () async {
      await sendBig();
      stream.dispose();
      gate.complete();
      await Future<void>.delayed(_settle);
      // tearDown disposes again: build a fresh stream for it.
      stream = TranscriptStream(() => null, () => null, changes: changes);
    });

    test('takes the lines that loadEarlier reads', () async {
      final ranges = FakeTranscriptRanges();
      rangeReader = ranges.read;
      final lines = [for (var i = 0; i < 3; i++) claudeUser('m$i')];
      ranges.file = transcriptFile(lines);
      final cut = transcriptFile(lines.take(1).toList()).length + 2;
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      transcripts.last
        ..header(ranges.file.length, start: cut)
        ..bytes(ranges.file.sublist(cut));
      await until(() => items() != null, 'the chat');
      expect(runs, 0);
      final load = stream.loadEarlier();
      await until(() => runs == 1, 'the earlier lines in the runner');
      expect(items(), const [ChatPrompt('m2')]);
      gate.complete();
      await load;
      expect(items(), const [
        ChatPrompt('m0'),
        ChatPrompt('m1'),
        ChatPrompt('m2'),
      ]);
    });

    test(
      'earlier lines parsed after the session changed are dropped',
      () async {
        final ranges = FakeTranscriptRanges();
        rangeReader = ranges.read;
        final lines = [for (var i = 0; i < 3; i++) claudeUser('m$i')];
        ranges.file = transcriptFile(lines);
        final cut = transcriptFile(lines.take(1).toList()).length + 2;
        stream.running = true;
        await until(() => transcripts.opened.isNotEmpty, 'a read');
        transcripts.last
          ..header(ranges.file.length, start: cut)
          ..bytes(ranges.file.sublist(cut));
        await until(() => items() != null, 'the chat');
        final load = stream.loadEarlier();
        await until(() => runs == 1, 'the earlier lines in the runner');
        session = claudeSession('s2');
        change();
        gate.complete();
        await load;
        expect(items(), isNull);
      },
    );
  });

  test(
    'a session change in the middle of a chunk drops the rest of it',
    () async {
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      final file = transcriptFile([
        for (var i = 0; i < 50; i++) claudeUser('m$i'),
      ]);
      // One chunk, header and lines.
      transcripts.last.bytes([
        ...utf8.encode('${transcripts.last.marker}${file.length} 0 1\n'),
        ...file,
      ]);
      // Runs while the chunk's lines are taken.
      scheduleMicrotask(() {
        session = claudeSession('s2');
        change();
      });
      await Future<void>.delayed(_settle);
      expect(items(), isNull, reason: "no line of s1's read shows");
    },
  );

  test('a pane without a transcript reads nothing', () async {
    session = null;
    change();
    stream.running = true;
    await Future<void>.delayed(_settle);
    expect(transcripts.opened, isEmpty);
    expect(stream.canRead, isFalse);
  });

  test('stopping closes the read; a late open is closed', () async {
    stream.running = true;
    await until(
      () => transcripts.opened.isNotEmpty,
      'transcripts.opened.isNotEmpty',
    );
    stream.running = false;
    expect(transcripts.last.closed, isTrue);
    transcripts.holdOpen = Completer();
    stream.running = true;
    await Future<void>.delayed(_settle);
    stream.dispose();
    transcripts.holdOpen!.complete();
    await until(
      () => transcripts.opened.length == 2,
      'transcripts.opened.length == 2',
    );
    await until(() => transcripts.last.closed, 'transcripts.last.closed');
    // tearDown disposes again: build a fresh stream for it.
    stream = TranscriptStream(() => null, () => null, changes: changes);
  });

  group('a new read goes on where the last stopped', () {
    String line(String text) => '${claudeUser(text)}\n';
    int length(String s) => utf8.encode(s).length;

    Future<void> opened(int n) =>
        until(() => transcripts.opened.length == n, '$n reads');

    test('after a new link, without what the last read had', () async {
      stream.running = true;
      await opened(1);
      final first = line('one') + line('two');
      transcripts.last
        ..header(length(first), inode: '7')
        ..text(first)
        // Half a record: the next read has to send it again.
        ..text(line('three').substring(0, 5));
      await until(() => items()?.length == 2, 'two items');
      expect(transcripts.last.from, isNull);
      final next = FakeTranscripts();
      opener = next.open;
      change();
      await until(() => next.opened.isNotEmpty, 'the new read');
      expect(next.last.from, (
        inode: '7',
        line: length(line('one')),
        offset: length(first),
      ));
      // The read sends the last line read again.
      final rest = line('three') + line('four');
      next.last
        ..header(length(first + rest), start: length(line('one')), inode: '7')
        ..text(line('two') + rest);
      await until(() => items()?.length == 4, 'four items');
      expect(items(), const [
        ChatPrompt('one'),
        ChatPrompt('two'),
        ChatPrompt('three'),
        ChatPrompt('four'),
      ]);
      expect(stream.view.value.startsCut, isFalse);
    });

    test('after the chat was hidden', () async {
      stream.running = true;
      await opened(1);
      transcripts.last.file([claudeUser('one')]);
      await until(() => items()?.length == 1, 'one item');
      stream.running = false;
      stream.running = true;
      await opened(2);
      expect(transcripts.last.from, (
        inode: '1',
        line: 0,
        offset: length(line('one')),
      ));
    });

    test('a read the command starts elsewhere starts over', () async {
      stream.running = true;
      await opened(1);
      transcripts.last.file([claudeUser('one')]);
      await until(() => items()?.length == 1, 'one item');
      transcripts.last.close();
      await opened(2);
      expect(transcripts.last.from, isNotNull);
      // Another file, or the mark was too far behind: the whole file.
      final body = line('one') + line('two');
      transcripts.last
        ..header(length(body), inode: '2')
        ..text(body);
      await until(() => items()?.length == 2, 'two items');
      expect(items(), const [ChatPrompt('one'), ChatPrompt('two')]);
    });

    test('a cut read has a mark only once its first line ended', () async {
      stream.running = true;
      await opened(1);
      const start = 1000;
      transcripts.last
        ..header(start + 50, start: start, inode: '7')
        ..text('end of a cut record');
      await Future<void>.delayed(_settle);
      transcripts.last.close();
      await opened(2);
      expect(transcripts.last.from, isNull);
      final cut = 'end of a cut record\n';
      transcripts.last
        ..header(start + 50, start: start, inode: '7')
        ..text(cut)
        ..close();
      await opened(3);
      expect(transcripts.last.from, (
        inode: '7',
        line: start,
        offset: start + length(cut),
      ));
    });

    test('the line a read goes on with is not shown twice', () async {
      stream.running = true;
      await opened(1);
      final first = line('one') + line('two');
      transcripts.last
        ..header(length(first), inode: '7')
        ..text(first);
      await until(() => items()?.length == 2, 'two items');
      transcripts.last.close();
      await opened(2);
      expect(transcripts.last.from, (
        inode: '7',
        line: length(line('one')),
        offset: length(first),
      ));
      final rest = line('three');
      transcripts.last
        ..header(length(first + rest), start: length(line('one')), inode: '7')
        ..text(line('two'))
        ..text(rest);
      await until(() => items()?.length == 3, 'three items');
      expect(items(), const [
        ChatPrompt('one'),
        ChatPrompt('two'),
        ChatPrompt('three'),
      ]);
      transcripts.last.close();
      await opened(3);
      expect(transcripts.last.from, (
        inode: '7',
        line: length(first),
        offset: length(first + rest),
      ));
    });

    test('a resumed read whose first line differs starts over', () async {
      stream.running = true;
      await opened(1);
      final first = line('one') + line('two');
      transcripts.last
        ..header(length(first), inode: '7')
        ..text(first);
      await until(() => items()?.length == 2, 'two items');
      final shown = <List<ChatItem>?>[];
      stream.view.addListener(() => shown.add(items()));
      transcripts.last.close();
      await opened(2);
      final from = transcripts.last.from!;
      // The file was written again in place, longer than before.
      final other = line('other') + line('three') + line('four');
      transcripts.last
        ..header(from.line + length(other), start: from.line, inode: '7')
        ..text(other);
      await opened(3);
      expect(transcripts.last.from, isNull);
      expect(
        shown,
        isEmpty,
        reason: 'the read that started over shows nothing',
      );
      expect(transcripts.opened[1].closed, isTrue);
      final body = line('new one') + other;
      transcripts.last
        ..header(length(body), inode: '7')
        ..text(body);
      await until(() => items()?.length == 4, 'four items');
      expect(items(), const [
        ChatPrompt('new one'),
        ChatPrompt('other'),
        ChatPrompt('three'),
        ChatPrompt('four'),
      ]);
    });

    test(
      'a resumed read whose first line is over the cap starts over',
      () async {
        stream.running = true;
        await opened(1);
        transcripts.last
          ..header(length(line('one')), inode: '7')
          ..text(line('one'));
        await until(() => items()?.length == 1, 'one item');
        transcripts.last.close();
        await opened(2);
        expect(transcripts.last.from, (
          inode: '7',
          line: 0,
          offset: length(line('one')),
        ));
        final huge = '${'x' * maxTranscriptLine}x\n';
        transcripts.last
          ..header(length(huge), start: 0, inode: '7')
          ..text(huge);
        await opened(3);
        expect(transcripts.last.from, isNull);
      },
    );

    test('a line over the cap leaves no mark until the next line', () async {
      stream.running = true;
      await opened(1);
      final huge = '${'x' * maxTranscriptLine}x\n';
      final body = line('one') + huge;
      transcripts.last
        ..header(length(body), start: 0, inode: '7')
        ..text(body);
      await until(() => items()?.length == 1, 'one item');
      transcripts.last.close();
      await opened(2);
      expect(transcripts.last.from, isNull);
      final more = body + line('two');
      transcripts.last
        ..header(length(more), start: 0, inode: '7')
        ..text(more)
        ..close();
      await opened(3);
      expect(transcripts.last.from, (
        inode: '7',
        line: length(body),
        offset: length(more),
      ));
    });

    test('a read that waited for the file has no mark', () async {
      stream.running = true;
      await opened(1);
      transcripts.last
        ..header(0, inode: '-')
        ..text(line('one'));
      await until(() => items()?.length == 1, 'one item');
      transcripts.last.close();
      await opened(2);
      expect(transcripts.last.from, isNull);
    });

    test('a new session starts from its end', () async {
      stream.running = true;
      await opened(1);
      transcripts.last.file([claudeUser('one')]);
      await until(() => items()?.length == 1, 'one item');
      session = claudeSession('s2');
      change();
      await opened(2);
      expect(transcripts.last.from, isNull);
    });

    test('reads that drop anywhere end with the chat of one read', () async {
      // Reads that started over after one went on in a file written again.
      var startedOver = 0;
      for (var seed = 0; seed < 40; seed++) {
        final random = Random(seed);
        // The command's tail, small so that reads are cut and marks fall
        // too far behind.
        final tail = 60 + random.nextInt(500);
        final file = <int>[];
        var records = 0;
        void grow() {
          for (var n = random.nextInt(4); n > 0; n--) {
            // No uuid: a record read twice shows twice.
            file.addAll(
              utf8.encode(line('m${records++} ü€ ${'x' * random.nextInt(90)}')),
            );
          }
        }

        grow();
        final drops = random.nextInt(5);
        var reads = 0;
        // Where the last read that did not go on started.
        var fresh = 0;
        // The last read went on in a file written again since its mark.
        var wentOnRewritten = false;
        Future<TranscriptChannel> open(
          TranscriptSession session,
          TranscriptMark? from,
          String readId,
        ) async {
          final last = ++reads > drops;
          if (from == null && wentOnRewritten) startedOver++;
          // Reads after the last that drops change nothing: they come only
          // after a read whose first line differed.
          var rewrote = false;
          if (reads <= drops + 1) {
            if (reads > 1 && random.nextInt(3) == 0) {
              // Written again in place, with new records.
              file.clear();
              grow();
              grow();
              rewrote = true;
            }
            grow();
          }
          final size = file.length;
          var start = size > tail + 1 ? size - tail - 1 : 0;
          wentOnRewritten = false;
          if (from != null &&
              from.inode == '7' &&
              size >= from.offset &&
              size - from.offset <= tail) {
            start = from.line;
            wentOnRewritten = rewrote && from.line < from.offset;
          } else {
            fresh = start;
          }
          final channel = FakeTranscriptChannel(session, from, readId);
          final header = utf8.encode('${channel.marker}$size $start 7\n');
          final bytes = [...header, ...file.sublist(start)];
          // A read that drops before its header would fall back.
          final end = last
              ? bytes.length
              : header.length +
                    random.nextInt(bytes.length - header.length + 1);
          for (var at = 0; at < end;) {
            final next = min(end, at + 1 + random.nextInt(80));
            channel.bytes(bytes.sublist(at, next));
            at = next;
          }
          if (!last) channel.close();
          return channel;
        }

        final reader = TranscriptStream(
          () => open,
          () => claudeSession('s'),
          changes: changes,
          retryDelay: const Duration(milliseconds: 1),
          maxRetryDelay: const Duration(milliseconds: 4),
        )..running = true;
        await until(() => reads > drops, 'seed $seed: the last read');
        // A read that went on in a file written again starts over: the
        // read that does is the last that did not go on.
        List<ChatItem>? want() {
          if (fresh > file.length) return null;
          final want = Transcript(AgentKind.claude);
          final lines = utf8
              .decode(file.sublist(fresh), allowMalformed: true)
              .split('\n');
          lines.skip(fresh > 0 ? 1 : 0).forEach(want.add);
          return want.items;
        }

        await until(
          () => listEquals(reader.view.value.items, want()),
          'seed $seed: the chat of one read from $fresh, '
          'got ${reader.view.value.items}, want ${want()}',
        );
        reader.dispose();
      }
      expect(startedOver, greaterThan(0), reason: 'no read started over');
    });
  });

  test(
    'live while a read runs and its start shows; not once it ended',
    () async {
      expect(stream.live.value, isFalse);
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      final body = '${claudeUser('hi')}\n';
      transcripts.last.header(utf8.encode(body).length * 2);
      transcripts.last.text(body);
      await Future<void>.delayed(_settle);
      expect(stream.live.value, isFalse, reason: 'half the start came');
      transcripts.last.text(body);
      await until(() => stream.live.value, 'live');
      transcripts.last.fail(StateError('link stalled'));
      await until(() => !stream.live.value, 'not live');
      expect(items(), isNotEmpty);
      await until(() => transcripts.opened.length == 2, 'the next read');
      transcripts.last.header(0, start: 0, inode: '-');
      await until(() => stream.live.value, 'live, waiting for the file');
      stream.running = false;
      expect(stream.live.value, isFalse);
    },
  );

  group('loadEarlier', () {
    late FakeTranscriptRanges ranges;
    setUp(() {
      ranges = FakeTranscriptRanges();
      rangeReader = ranges.read;
    });

    String prompt(int i) => claudeUser('m$i', uuid: 'u$i');

    /// The keys of the prompts of [prompt] at [at].
    List<Object> keysOf(Iterable<int> at) => [for (final i in at) ('u$i', 0)];

    /// The items shown, by their keys.
    Map<Object, ChatItem> byKey() => {
      for (final (i, key) in stream.view.value.keys!.indexed) key: items()![i],
    };

    List<ChatItem> prompts(Iterable<int> at) => [
      for (final i in at) ChatPrompt('m$i'),
    ];

    /// Where line [n] of [lines] starts.
    int lineStart(List<String> lines, int n) =>
        transcriptFile(lines.take(n).toList()).length;

    /// Serves [lines] as the file, read from [cut], as the command does
    /// for a file bigger than its tail, and waits until it shows.
    Future<void> readCut(List<String> lines, int cut) async {
      ranges.file = transcriptFile(lines);
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      transcripts.last
        ..header(ranges.file.length, start: cut)
        ..bytes(ranges.file.sublist(cut));
      await until(() => items() != null, 'the chat');
    }

    test('puts the messages before a cut read in front', () async {
      final lines = [for (var i = 0; i < 4; i++) prompt(i)];
      // The read starts inside line 1, which it drops.
      await readCut(lines, lineStart(lines, 1) + 3);
      expect(items(), prompts([2, 3]));
      expect(stream.view.value.startsCut, isTrue);
      expect(stream.view.value.keys, keysOf([2, 3]));
      await stream.loadEarlier();
      expect(ranges.asked, [
        (claudeSession('s1'), (inode: '1', from: 0, to: lineStart(lines, 2))),
      ]);
      expect(items(), prompts([0, 1, 2, 3]));
      expect(stream.view.value.startsCut, isFalse);
      expect(stream.view.value.keys, keysOf([0, 1, 2, 3]));
      expect(stream.view.value.earlier, EarlierLoad.idle);
      // Nothing is before the start.
      await stream.loadEarlier();
      expect(ranges.asked, hasLength(1));
    });

    test('earlier lines that drop a later copy of a record keep each key '
        'on its item', () async {
      final lines = [
        prompt(0),
        prompt(1),
        prompt(2),
        // A later copy of record u1, which the earlier lines hold.
        claudeUser('m1', uuid: 'u1'),
        prompt(3),
        prompt(4),
      ];
      await readCut(lines, lineStart(lines, 2) + 3);
      final was = byKey();
      expect(was.values, prompts([1, 3, 4]));
      await stream.loadEarlier();
      expect(items(), prompts([0, 1, 2, 3, 4]));
      final now = byKey();
      expect(now, hasLength(5), reason: 'no key twice');
      for (final MapEntry(:key, :value) in was.entries) {
        expect(now[key], value, reason: 'key $key');
      }
    });

    test('a cut that falls on a line start loads from it', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      // One byte before line 1: the newline of line 0.
      await readCut(lines, lineStart(lines, 1) - 1);
      expect(items(), prompts([1, 2]));
      await stream.loadEarlier();
      expect(ranges.asked.single.$2.to, lineStart(lines, 1));
      expect(items(), prompts([0, 1, 2]));
    });

    test('goes back the tail at a time, up to the cap', () async {
      final big = 'x' * (1024 * 1024);
      final lines = [
        for (var i = 0; i < 24; i++) claudeUser('$i$big', uuid: 'u$i'),
        prompt(99),
      ];
      await readCut(lines, lineStart(lines, 24) - 1);
      expect(items(), prompts([99]));
      final lastKey = stream.view.value.keys!.single;
      var loads = 0;
      while (stream.view.value.earlier == EarlierLoad.idle) {
        await stream.loadEarlier();
        expect(++loads, lessThan(30));
      }
      expect(stream.view.value.earlier, EarlierLoad.capped);
      expect(stream.view.value.startsCut, isTrue);
      final loaded = lineStart(lines, 24) - ranges.asked.last.$2.from - 1;
      expect(loaded, greaterThanOrEqualTo(maxEarlierBytes - big.length));
      expect(loaded, lessThan(maxEarlierBytes + transcriptTail));
      // Each read ends inside the one before, at the line after its cut
      // first line, and is at most the tail and the byte before it.
      for (var i = 0; i < ranges.asked.length; i++) {
        final range = ranges.asked[i].$2;
        expect(range.to - range.from, lessThanOrEqualTo(transcriptTail + 1));
        if (i > 0) {
          final before = ranges.asked[i - 1].$2;
          expect(range.to, inInclusiveRange(before.from + 1, before.to));
        }
      }
      // Whole messages, in order, and the key of the last kept.
      final shown = items()!;
      expect(shown.last, const ChatPrompt('m99'));
      expect(stream.view.value.keys!.last, lastKey);
      expect(byKey(), hasLength(shown.length), reason: 'no key twice');
      final first = int.parse((shown.first as ChatPrompt).text.split('x')[0]);
      expect(shown, [
        for (var i = first; i < 24; i++) ChatPrompt('$i$big'),
        const ChatPrompt('m99'),
      ]);
      final asked = ranges.asked.length;
      await stream.loadEarlier();
      expect(ranges.asked, hasLength(asked), reason: 'no read past the cap');
    });

    test('lines that come during a load stay after the earlier ones', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.hold = Completer();
      final load = stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.loading);
      transcripts.last.text('${prompt(3)}\n');
      await until(() => items()?.length == 2, 'the new line');
      ranges.hold!.complete();
      await load;
      expect(items(), prompts([0, 1, 2, 3]));
    });

    test('one load at a time', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.hold = Completer();
      final first = stream.loadEarlier();
      await stream.loadEarlier();
      expect(ranges.asked, hasLength(1));
      ranges.hold!.complete();
      await first;
      expect(items(), prompts([0, 1, 2]));
    });

    test('a failed load says so and can be tried again', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.failNext = StateError('link stalled');
      await stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.failed);
      expect(items(), prompts([2]));
      expect(stream.view.value.startsCut, isTrue);
      await stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.idle);
      expect(items(), prompts([0, 1, 2]));
    });

    test(
      'a file that is not the one read any more starts the read over',
      () async {
        final lines = [for (var i = 0; i < 3; i++) prompt(i)];
        await readCut(lines, lineStart(lines, 1) + 2);
        ranges.inode = '2';
        await stream.loadEarlier();
        expect(transcripts.opened.first.closed, isTrue);
        await until(() => transcripts.opened.length == 2, 'a new read');
        expect(transcripts.last.from, isNull, reason: 'from the end again');
        transcripts.last.file([prompt(7)]);
        await until(() => listEquals(items(), prompts([7])), 'the new file');
        expect(stream.view.value.earlier, EarlierLoad.idle);
      },
    );

    test('a read that has not found where its lines start cannot load '
        'earlier ones, and says so', () async {
      final lines = [for (var i = 0; i < 2; i++) prompt(i)];
      ranges.file = transcriptFile(lines);
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      // The cut falls in the last line, which has not ended yet.
      final cut = lineStart(lines, 1) + 2;
      transcripts.last
        ..header(ranges.file.length - 1, start: cut)
        ..bytes(ranges.file.sublist(cut, ranges.file.length - 1));
      await until(() => items() != null, 'the chat');
      expect(stream.view.value.startsCut, isTrue);
      expect(stream.view.value.earlier, EarlierLoad.none);
      await stream.loadEarlier();
      expect(ranges.asked, isEmpty);
      // Once it ends, they can.
      transcripts.last.text('\n${prompt(2)}\n');
      await until(() => items()?.length == 1, 'the next line');
      expect(stream.view.value.earlier, EarlierLoad.idle);
    });

    test('a range read that finds no file of the inode starts over', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.failNext = const TranscriptRangeFailed('gone', changed: true);
      await stream.loadEarlier();
      await until(() => transcripts.opened.length == 2, 'a new read');
    });

    test('a load that ends after the session changed is dropped', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.hold = Completer();
      final load = stream.loadEarlier();
      session = claudeSession('s2');
      change();
      expect(items(), isNull);
      ranges.hold!.complete();
      await load;
      expect(items(), isNull);
      expect(stream.view.value.earlier, EarlierLoad.idle);
    });

    test('a load that ends after the read started over is dropped', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.hold = Completer();
      final load = stream.loadEarlier();
      // The next read finds another file: it starts over.
      transcripts.last.close();
      await until(() => transcripts.opened.length == 2, 'the next read');
      transcripts.last.file([prompt(7)]);
      await until(() => listEquals(items(), prompts([7])), 'the new file');
      ranges.hold!.complete();
      await load;
      expect(items(), prompts([7]));
      expect(stream.view.value.earlier, EarlierLoad.idle);
      expect(stream.view.value.keys, keysOf([7]));
    });

    /// Starts a load, changes the link while it runs, loads over the new
    /// link, then ends the first load with [lateError], or its lines.
    Future<void> loadAcrossNewLink({Object? lateError}) async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      ranges.hold = Completer();
      final load = stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.loading);
      final next = FakeTranscripts();
      final nextRanges = FakeTranscriptRanges()..file = ranges.file;
      opener = next.open;
      rangeReader = nextRanges.read;
      change();
      expect(stream.view.value.earlier, EarlierLoad.idle);
      await until(() => next.opened.isNotEmpty, 'the new read');
      final from = next.last.from!;
      next.last
        ..header(ranges.file.length, start: from.line)
        ..bytes(ranges.file.sublist(from.line));
      await until(() => stream.live.value, 'the new read up');
      await stream.loadEarlier();
      expect(nextRanges.asked, hasLength(1));
      expect(items(), prompts([0, 1, 2]));
      ranges.failNext = lateError;
      ranges.hold!.complete();
      await load;
      await Future<void>.delayed(_settle);
      expect(next.opened, hasLength(1), reason: 'no read started over');
      expect(next.last.closed, isFalse);
      expect(items(), prompts([0, 1, 2]));
      expect(stream.view.value.keys, keysOf([0, 1, 2]));
      expect(stream.view.value.earlier, EarlierLoad.idle);
    }

    test('a load that ends after the link changed is dropped, and the new '
        'link loads at once', () => loadAcrossNewLink());

    test('a load that fails after the link changed, as for a file gone, is '
        'dropped', () {
      return loadAcrossNewLink(
        lateError: const TranscriptRangeFailed('gone', changed: true),
      );
    });

    test('a read that goes on keeps what loaded', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      await stream.loadEarlier();
      expect(items(), prompts([0, 1, 2]));
      transcripts.last.close();
      await until(() => transcripts.opened.length == 2, 'the next read');
      final from = transcripts.last.from!;
      final more = transcriptFile([...lines, prompt(3)]);
      transcripts.last
        ..header(more.length, start: from.line)
        ..bytes(more.sublist(from.line));
      await until(() => items()?.length == 4, 'the line added');
      expect(items(), prompts([0, 1, 2, 3]));
      expect(stream.view.value.startsCut, isFalse);
      expect(stream.view.value.keys, keysOf([0, 1, 2, 3]));
    });

    test('does nothing for a read from the start', () async {
      final lines = [for (var i = 0; i < 2; i++) prompt(i)];
      await readCut(lines, 0);
      await stream.loadEarlier();
      expect(ranges.asked, isEmpty);
      expect(stream.view.value.earlier, EarlierLoad.idle);
    });

    test('does nothing without a range reader, and says so', () async {
      rangeReader = null;
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      await readCut(lines, lineStart(lines, 1) + 2);
      await stream.loadEarlier();
      expect(ranges.asked, isEmpty);
      expect(stream.view.value.earlier, EarlierLoad.none);
    });

    test('does nothing before the read showed what it started with', () async {
      final lines = [for (var i = 0; i < 3; i++) prompt(i)];
      ranges.file = transcriptFile(lines);
      stream.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'a read');
      final cut = lineStart(lines, 1) + 2;
      // Only part of what the read starts with.
      transcripts.last
        ..header(ranges.file.length, start: cut)
        ..bytes(ranges.file.sublist(cut, lineStart(lines, 2) + 1));
      await Future<void>.delayed(_settle);
      await stream.loadEarlier();
      expect(ranges.asked, isEmpty);
    });
  });

  group('a read that starts with a tail read', () {
    late FakeTranscriptTails tails;
    late TranscriptStream tailed;

    setUp(() {
      tails = FakeTranscriptTails();
      tailed = TranscriptStream(
        () => opener,
        () => session,
        changes: changes,
        ranges: () => rangeReader,
        tails: () => tails.read,
        openTimeout: const Duration(milliseconds: 300),
        retryDelay: const Duration(milliseconds: 10),
      );
    });
    tearDown(() => tailed.dispose());

    List<ChatItem>? shown() => tailed.view.value.items;
    final lines = [for (var i = 0; i < 3; i++) claudeUser('m$i')];
    final file = transcriptFile(lines);
    int lineStart(int n) => transcriptFile(lines.take(n).toList()).length;

    test('shows the end of the file from the tail read, then follows the '
        'file from its last line', () async {
      tails.files['s1'] = file;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(tails.asked, [claudeSession('s1')]);
      expect(shown(), const [
        ChatPrompt('m0'),
        ChatPrompt('m1'),
        ChatPrompt('m2'),
      ]);
      expect(tailed.live.value, isFalse, reason: 'nothing follows yet');
      expect(transcripts.last.from, (
        inode: '1',
        line: lineStart(2),
        offset: file.length,
      ));
      transcripts.last.serve(file);
      await until(() => tailed.live.value, 'live');
      transcripts.last.text('${claudeUser('m3')}\n');
      await until(() => shown()?.length == 4, 'the next record');
      expect(shown()!.last, const ChatPrompt('m3'));
    });

    test('a last record not ended yet comes with the live read', () async {
      final partial = claudeUser('m3');
      tails.files['s1'] = [...file, ...utf8.encode(partial)];
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(shown(), hasLength(3));
      expect(transcripts.last.from?.offset, file.length);
      transcripts.last.serve(transcriptFile([...lines, partial]));
      await until(() => shown()?.length == 4, 'the record');
      expect(shown()!.last, const ChatPrompt('m3'));
    });

    test('a failed tail read, or no transcript yet, reads it all in the live '
        'read', () async {
      tails.failNext = StateError('link stalled');
      tails.files['s1'] = file;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(transcripts.last.from, isNull);
      expect(shown(), isNull);
      transcripts.last.serve(file);
      await until(() => shown()?.length == 3, 'the chat');

      session = claudeSession('s2');
      change();
      await until(() => transcripts.opened.length == 2, 'the next read');
      expect(tails.asked.last, claudeSession('s2'));
      expect(transcripts.last.from, isNull);
    });

    test('a read that waited for the file keeps its chat on the next read, '
        'and later reads take tail reads again', () async {
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      transcripts.last
        ..header(0, inode: '-')
        ..bytes(file);
      await until(() => shown()?.length == 3, 'the chat');
      tails.files['s1'] = file;
      tailed.running = false;
      tailed.running = true;
      await until(() => transcripts.opened.length == 2, 'the next read');
      expect(tails.asked, hasLength(1), reason: 'a tail would cut the chat');
      expect(transcripts.last.from, isNull);
      transcripts.last.serve(file);
      await until(() => tailed.live.value, 'live');
      expect(shown(), hasLength(3));
      // Another file under the mark: the read starts over, from a tail.
      final other = transcriptFile([lines[0], lines[1], claudeUser('mX')]);
      tails.files['s1'] = other;
      tailed.running = false;
      tailed.running = true;
      await until(() => transcripts.opened.length == 3, 'the read after');
      transcripts.last.serve(other);
      await until(() => tails.asked.length == 2, 'a tail read');
    });

    test('a read that waited for the file and got none of it takes no '
        'tail read again', () async {
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      transcripts.last.header(0, inode: '-');
      await until(() => tailed.live.value, 'live');
      tailed.running = false;
      tailed.running = true;
      await until(() => transcripts.opened.length == 2, 'the next read');
      expect(tails.asked, hasLength(1), reason: 'one exec a retry');
      expect(transcripts.last.from, isNull);
    });

    test('a file changed since the tail read starts over', () async {
      tails.files['s1'] = file;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      // As long, but another line where the read goes on.
      final other = transcriptFile([lines[0], lines[1], claudeUser('mX')]);
      expect(other.length, file.length);
      tails.files['s1'] = other;
      transcripts.last.serve(other);
      await until(() => tails.asked.length == 2, 'a new tail read');
      await until(() => transcripts.opened.length == 2, 'its live read');
      expect(shown()!.last, const ChatPrompt('mX'));
    });

    test('another file in the live read starts a new chat', () async {
      tails.files['s1'] = file;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      transcripts.last.serve(transcriptFile([claudeUser('new')]), inode: '2');
      await until(() => shown()?.length == 1, 'the new chat');
      expect(shown(), const [ChatPrompt('new')]);
      await until(() => tailed.live.value, 'live');
    });

    test(
      'a tail read that ends after the session changed is dropped',
      () async {
        tails
          ..files['s1'] = file
          ..files['s2'] = transcriptFile([claudeUser('other')])
          ..hold = Completer();
        tailed.running = true;
        await until(() => tails.asked.length == 1, 'the tail read');
        session = claudeSession('s2');
        change();
        await until(() => tails.asked.length == 2, 'the tail read of s2');
        tails.hold!.complete();
        await until(() => transcripts.opened.isNotEmpty, 'the live read');
        expect(transcripts.opened.single.session, claudeSession('s2'));
        expect(shown(), const [ChatPrompt('other')]);
      },
    );

    test('the lines of a big tail read leave the UI turns, and a stop '
        'between them ends it', () async {
      final many = [for (var i = 0; i < 20000; i++) claudeUser('m$i')];
      tails
        ..files['s1'] = transcriptFile(many)
        ..hold = Completer();
      tailed.running = true;
      await until(() => tails.asked.length == 1, 'the tail read');
      // The stop runs at the first turn the UI gets after the read is in.
      Timer.run(() {
        tails.hold!.complete();
        Timer.run(() => tailed.running = false);
      });
      await Future<void>.delayed(_settle);
      expect(transcripts.opened, isEmpty);
      expect(shown(), isNull);
    });

    test('a read that stops and starts again during a tail read waits for '
        'it, not for a second', () async {
      tails
        ..files['s1'] = file
        ..hold = Completer();
      tailed.running = true;
      await until(() => tails.asked.length == 1, 'the tail read');
      tailed.running = false;
      tailed.running = true;
      await Future<void>.delayed(_settle);
      tails.hold!.complete();
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(tails.asked, hasLength(1));
      expect(shown(), hasLength(3));
      expect(transcripts.opened, hasLength(1));
      // Once it ended, a read that starts over makes a new one.
      tails.hold = null;
      transcripts.last.serve(
        transcriptFile([lines[0], lines[1], claudeUser('mX')]),
      );
      await until(() => tails.asked.length == 2, 'a new tail read');
    });

    test('after the live read is up, an earlier load takes the lines before '
        'the tail once', () async {
      final ranges = FakeTranscriptRanges()..file = file;
      rangeReader = ranges.read;
      tails
        ..files['s1'] = file
        ..start = lineStart(1) + 2;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      transcripts.last.serve(file);
      await until(() => tailed.live.value, 'live');
      await tailed.loadEarlier();
      expect(ranges.asked.first.$2.to, lineStart(2));
      expect(shown(), const [
        ChatPrompt('m0'),
        ChatPrompt('m1'),
        ChatPrompt('m2'),
      ]);
    });

    test('a session whose tail read brought nothing takes no more until the '
        'link changes', () async {
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(tails.asked, hasLength(1), reason: 'no transcript yet');
      expect(transcripts.last.from, isNull);
      // The read fails before its header: the retry reads it all.
      transcripts.last.fail(StateError('exit 66'));
      await until(() => transcripts.opened.length == 2, 'the retry');
      expect(tails.asked, hasLength(1));
      // A new link tries a tail read again.
      final other = FakeTranscripts();
      opener = other.open;
      change();
      await until(() => tails.asked.length == 2, 'a tail read on the new link');
    });

    test(
      'a tail with no whole line goes on with a read of it all, once',
      () async {
        // One record, longer than the tail: the cut leaves no line to go on
        // from.
        tails
          ..files['s1'] = utf8.encode('x' * 100)
          ..start = 10;
        tailed.running = true;
        await until(() => transcripts.opened.isNotEmpty, 'the live read');
        expect(transcripts.last.from, isNull);
        transcripts.last.close();
        await until(() => transcripts.opened.length == 2, 'the next read');
        expect(tails.asked, hasLength(1));
      },
    );

    test('stopped during the tail read, it opens no live read', () async {
      tails
        ..files['s1'] = file
        ..hold = Completer();
      tailed.running = true;
      await until(() => tails.asked.length == 1, 'the tail read');
      tailed.running = false;
      tails.hold!.complete();
      await Future<void>.delayed(_settle);
      expect(transcripts.opened, isEmpty);
      expect(shown(), isNull);
    });

    test(
      'a cut tail loads earlier messages from its first whole line',
      () async {
        final ranges = FakeTranscriptRanges()..file = file;
        rangeReader = ranges.read;
        tails
          ..files['s1'] = file
          ..start = lineStart(1) + 2;
        tailed.running = true;
        await until(() => transcripts.opened.isNotEmpty, 'the live read');
        expect(tailed.view.value.startsCut, isTrue);
        expect(shown(), const [ChatPrompt('m2')]);
        await tailed.loadEarlier();
        expect(ranges.asked, hasLength(1));
        expect(ranges.asked.first.$2.to, lineStart(2));
        expect(shown(), const [
          ChatPrompt('m0'),
          ChatPrompt('m1'),
          ChatPrompt('m2'),
        ]);
        expect(tailed.view.value.startsCut, isFalse);
      },
    );

    test('a tail inside one long record shows it once an earlier load '
        'brings its start, and the live read adds it no second time', () async {
      final long = [
        claudeUser('short'),
        claudeUser('long ${'x' * (transcriptFirstTail + 1000)}'),
      ];
      final longFile = transcriptFile(long);
      final ranges = FakeTranscriptRanges()..file = longFile;
      rangeReader = ranges.read;
      tails.files['s1'] = longFile;
      tailed.running = true;
      await until(() => transcripts.opened.isNotEmpty, 'the live read');
      expect(shown(), isEmpty);
      expect(tailed.view.value.startsCut, isTrue);
      transcripts.last.serve(longFile);
      await until(() => tailed.live.value, 'live');
      await tailed.loadEarlier();
      final whole = Transcript(AgentKind.claude);
      long.forEach(whole.add);
      expect(shown(), whole.items);
      transcripts.last.text('${claudeUser('next')}\n');
      await until(() => shown()!.length == 3, 'the next record');
      expect(shown()!.last, const ChatPrompt('next'));
    });

    // The oracle is the whole file's chat: for any transcript, the chat
    // that the tail read and the live read after it show is its end.
    test('property: the end of the chat of the whole file', () async {
      var cuts = 0;
      for (var seed = 0; seed < 40; seed++) {
        final random = Random(seed);
        final lines = [
          for (var i = random.nextInt(30); i > 0; i--)
            claudeUser(
              'p$i ${'x' * (random.nextInt(3) == 0 ? random.nextInt(700000) : random.nextInt(300))}',
            ),
        ];
        final file = [
          ...transcriptFile(lines),
          if (random.nextBool()) ...utf8.encode(claudeUser('partial')),
        ];
        final id = 'seed$seed';
        session = claudeSession(id);
        change();
        tails.files[id] = file;
        final ranges = FakeTranscriptRanges()..file = file;
        rangeReader = ranges.read;
        final whole = Transcript(AgentKind.claude);
        lines.forEach(whole.add);
        final messages = whole.items.length;

        tailed.running = true;
        await until(
          () => transcripts.opened.any((c) => c.session == session),
          'seed $seed: the live read',
        );
        transcripts.opened.lastWhere((c) => c.session == session).serve(file);
        await until(() => tailed.live.value, 'seed $seed: live');

        final items = shown()!;
        expect(
          items,
          whole.items.sublist(messages - items.length),
          reason: 'seed $seed',
        );
        expect(
          tailed.view.value.startsCut,
          file.length > transcriptFirstTail + 1,
          reason: 'seed $seed',
        );
        if (tailed.view.value.startsCut) cuts++;
        // Scrolled to the top, the chat is the whole file's.
        while (tailed.view.value.startsCut) {
          await tailed.loadEarlier();
          expect(
            tailed.view.value.earlier,
            isNot(EarlierLoad.failed),
            reason: 'seed $seed',
          );
        }
        expect(shown(), whole.items, reason: 'seed $seed: from the top');
        tailed.running = false;
      }
      expect(cuts, greaterThan(3), reason: 'transcripts past the tail');
    });
  });
}
