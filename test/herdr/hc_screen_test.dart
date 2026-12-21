import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/hc_frames.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/hc_screen.dart';
import 'package:shellherd/herdr/pane_stream.dart';

import '../support/fake_hc.dart';
import '../support/poll.dart';

void main() {
  late FakeHc hc;

  setUp(() {
    hc = FakeHc()
      ..text = 'hello'
      ..terminals = [hcTerminal('t1')];
  });

  Future<ScreenChannel> open({PaneSize size = const PaneSize(80, 24)}) =>
      HcScreenChannel.open(
        hc.dialer.call,
        't1',
        size,
        const Duration(seconds: 2),
      );

  /// What [channel] gives, as it comes, and whether it ended.
  (List<ScreenRecord>, Completer<void>) collect(ScreenChannel channel) {
    final got = <ScreenRecord>[];
    final done = Completer<void>();
    channel.records.listen(got.add, onDone: done.complete, onError: (_) {});
    return (got, done);
  }

  String text(List<ScreenRecord> records) => utf8.decode([
    for (final r in records)
      if (r is ScreenFrame) ...r.bytes,
  ]);

  test('attaches as an observer at the size, in framed mode, and gets the '
      'grid, then the screen as it is', () async {
    final channel = await open(size: const PaneSize(100, 30));
    final (got, _) = collect(channel);
    await until(() => text(got).contains('hello'), 'the first paint');
    expect(hc.requests.map((r) => r.$1), ['hello', 'terminal.attach']);
    expect(hc.requests.first.$2, {'generation': 1, 'framed': true});
    expect(hc.screens.single.params, {
      'terminal': 't1',
      'cols': 100,
      'rows': 30,
      'observe': true,
      'resize_notifications': true,
    });
    final grid = got.first as ScreenResize;
    expect((grid.cols, grid.rows), (80, 24));
    channel.close();
  });

  test('the attach goes right behind the hello, before its reply', () async {
    hc.silent.add('hello');
    final opening = HcScreenChannel.open(
      hc.dialer.call,
      't1',
      const PaneSize(80, 24),
      const Duration(milliseconds: 300),
    );
    await until(() => hc.dialer.channels.isNotEmpty, 'the dial');
    final c = hc.dialer.channels.single;
    await until(() => c.rawSent.isNotEmpty, 'the attach');
    // The one plain line, which the core never answers.
    expect(c.sent.single['method'], 'hello');
    final [frame] = HcFrameDecoder().add(c.rawSent.single);
    expect(
      (jsonDecode(utf8.decode(frame.payload)) as Map)['method'],
      'terminal.attach',
    );
    await expectLater(opening, throwsA(isA<HerdrTimeoutException>()));
    expect(c.closed, isTrue);
  });

  test('a hello reply over the line limit, split across reads, fails the '
      'open and closes the connection', () async {
    hc.silent.add('hello');
    final opening = HcScreenChannel.open(
      hc.dialer.call,
      't1',
      const PaneSize(80, 24),
      const Duration(seconds: 5),
    );
    await until(() => hc.dialer.channels.isNotEmpty, 'the dial');
    final c = hc.dialer.channels.single;
    final half = Uint8List(hcHelloMaxLine ~/ 2 + 1)..fillRange(0, hcHelloMaxLine ~/ 2 + 1, 0x61);
    c
      ..replyRaw(half)
      ..replyRaw(half);
    await expectLater(
      opening,
      throwsA(isA<HerdrProtocolException>().having((e) => e.message, 'message', contains('over'))),
    );
    expect(c.closed, isTrue);
  });

  test('a hello line of exactly the limit is read, not refused for its '
      'size', () async {
    hc.silent.add('hello');
    final opening = HcScreenChannel.open(
      hc.dialer.call,
      't1',
      const PaneSize(80, 24),
      const Duration(seconds: 5),
    );
    await until(() => hc.dialer.channels.isNotEmpty, 'the dial');
    final line = Uint8List(hcHelloMaxLine + 1)
      ..fillRange(0, hcHelloMaxLine, 0x61)
      ..[hcHelloMaxLine] = 0x0A;
    hc.dialer.channels.single.replyRaw(line);
    // Read as JSON, which it is not.
    await expectLater(
      opening,
      throwsA(isA<HerdrProtocolException>().having((e) => e.message, 'message', isNot(contains('over')))),
    );
  });

  test('without resize notices, the grid is the terminal\'s as the attach '
      'gives it', () async {
    hc.resizeNotices = false;
    final channel = await open(size: const PaneSize(100, 30));
    final (got, _) = collect(channel);
    await until(() => text(got).contains('hello'), 'the first paint');
    final grid = got.first as ScreenResize;
    expect((grid.cols, grid.rows), (80, 24));
    channel.close();
    // At its own size, nothing to resize.
    final same = await open();
    final (again, _) = collect(same);
    await until(() => text(again).contains('hello'), 'the first paint');
    expect(again.whereType<ScreenResize>(), isEmpty);
    same.close();
  });

  test('the grid and the first paint in the same read as the attach reply '
      'are not lost', () async {
    hc.oneRead = true;
    for (final notices in [true, false]) {
      hc.resizeNotices = notices;
      final channel = await open(size: const PaneSize(100, 30));
      final (got, _) = collect(channel);
      await until(() => text(got).contains('hello'), 'the first paint');
      final grid = got.first as ScreenResize;
      expect((grid.cols, grid.rows), (80, 24), reason: 'notices: $notices');
      channel.close();
    }
  });

  test('the output and the resizes follow, in order', () async {
    final channel = await open();
    final (got, _) = collect(channel);
    await until(() => hc.screens.isNotEmpty, 'the attach');
    hc.output('t1', ' world');
    hc.screens.single.resize(120, 40, paint: 'hello world');
    hc.output('t1', '!');
    await until(() => text(got).endsWith('!'), 'the output');
    expect(got.map((r) => r is ScreenResize ? r.cols : text([r])), [
      80,
      '\x1b[H\x1b[2Jhello',
      ' world',
      120,
      '\x18\x1b[H\x1b[2Jhello world',
      '!',
    ]);
    channel.close();
  });

  test('each resize sends a fresh paint, not the previous repaint', () async {
    final channel = await open();
    addTearDown(channel.close);
    final (got, _) = collect(channel);
    await until(() => text(got).endsWith('hello'), 'the first paint');
    got.clear();
    hc.screens.single
      ..resize(40, 24, paint: 'narrow')
      ..resize(60, 24, paint: 'wide');
    await until(() => got.length >= 4, 'both resize paints');
    expect(got.map((r) => r is ScreenResize ? r.cols : text([r])), [
      40,
      '\x18\x1b[H\x1b[2Jnarrow',
      60,
      '\x18\x1b[H\x1b[2Jwide',
    ]);
  });

  test(
    'gives back credit in steps as it reads, never more than it got',
    () async {
      final channel = await open();
      final (got, _) = collect(channel);
      await until(() => hc.screens.isNotEmpty, 'the attach');
      final screen = hc.screens.single;
      final chunk = 'x' * 4096;
      for (var i = 0; i < 75; i++) {
        hc.output('t1', chunk);
      }
      await until(() => text(got).length == screen.sent, 'all the output');
      await until(
        () => screen.sent - screen.credited < HcScreenChannel.creditStep,
        'the credit',
      );
      expect(screen.credited, lessThanOrEqualTo(screen.sent));
      expect(
        screen.credits,
        lessThanOrEqualTo(screen.sent ~/ HcScreenChannel.creditStep),
        reason: 'in steps, not per frame',
      );
      channel.close();
    },
  );

  test('ends when the core ends the stream, which does not say the pane '
      'is gone', () async {
    final channel = await open();
    final (got, done) = collect(channel);
    await until(() => hc.screens.isNotEmpty, 'the attach');
    hc.screens.single.close(reason: 'server_stop');
    await done.future.timeout(const Duration(seconds: 2));
    final closed = got.last as ScreenClosed;
    expect(closed.reason, 'server_stop');
    expect(closed.paneGone, isFalse);
  });

  test('a terminal that finished or is gone gives a closed record that says '
      'so', () async {
    hc.terminals = [hcTerminal('t1', state: 'finished')];
    for (final terminals in [hc.terminals, <Map<String, Object?>>[]]) {
      hc.terminals = terminals;
      final channel = await open();
      final (got, done) = collect(channel);
      await done.future.timeout(const Duration(seconds: 2));
      expect((got.single as ScreenClosed).paneGone, isTrue);
    }
  });

  test(
    'a core that stays in plain mode refuses, and the connection closes',
    () async {
      hc.framed = false;
      await expectLater(open(), throwsA(isA<HerdrProtocolException>()));
      expect(hc.dialer.channels.single.closed, isTrue);
    },
  );

  test('close ends the connection, and the core its stream', () async {
    final channel = await open();
    collect(channel);
    await until(() => hc.screens.isNotEmpty, 'the attach');
    channel.close();
    expect(hc.screens.single.detached, isTrue);
  });

  group('in a PaneStream', () {
    late ValueNotifier<int> changes;
    late PaneStream stream;
    var size = const PaneSize(80, 24);

    setUp(() {
      changes = ValueNotifier(0);
      size = const PaneSize(80, 24);
      stream = PaneStream(
        () => hcScreenOpener(hc.dialer.call),
        't1',
        () => size,
        changes: changes,
        retryDelay: const Duration(milliseconds: 10),
      )..running = true;
    });
    tearDown(() {
      stream.dispose();
      changes.dispose();
    });

    String shown() => (stream.view.value.text ?? '').replaceAll(
      RegExp('\x1b\\[[0-9;]*m'),
      '',
    );

    test('shows the screen, a character split between frames, and a wider '
        'grid', () async {
      await until(() => shown().startsWith('hello'), 'the screen');
      final euro = utf8.encode('€');
      hc.screens.single
        ..data(euro.sublist(0, 1))
        ..data(euro.sublist(1));
      await until(() => shown().startsWith('hello€'), 'the euro');
      hc.screens.single.resize(100, 24, paint: 'hello€');
      hc.output('t1', '\r\n${'y' * 90}');
      await until(() => shown().contains('y' * 90), 'the wide line');
      expect(stream.unavailable.value, isFalse);
    });

    test('a narrower grid with no output after it shows at once, from the '
        "core's paint", () async {
      await until(() => shown().startsWith('hello'), 'the screen');
      hc.screens.single.resize(4, 24, paint: 'hell\no');
      await until(() => shown().startsWith('hell\no   \n'), 'the narrow rows');
      expect(hc.screens, hasLength(1));
    });

    test('attaches again after the core ends the stream; a terminal that '
        'finished is gone', () async {
      await until(() => shown().startsWith('hello'), 'the screen');
      hc.screens.single.close(reason: 'server_stop');
      await until(() => hc.screens.length == 2, 'the second attach');
      hc.terminals = [hcTerminal('t1', state: 'finished')];
      hc.screens.last.close();
      await until(() => stream.view.value.gone, 'gone');
      expect(stream.unavailable.value, isFalse);
    });

    test(
      'a grid too large to draw ends the stream, and is never drawn',
      () async {
        await until(() => shown().startsWith('hello'), 'the screen');
        hc.screens.single.resize(PaneStream.maxCols + 1, 24, paint: 'hello');
        hc.output('t1', ' more');
        await until(() => hc.screens.length == 2, 'the next attach');
        expect(shown(), isNot(contains('more')));
        expect(shown().split('\n').first.length, 80);
      },
    );

    test('a pane size too large to draw is not observed', () async {
      stream.running = false;
      size = const PaneSize(80, PaneStream.maxRows + 1);
      changes.value++;
      stream.running = true;
      expect(stream.canObserve, isFalse);
      size = const PaneSize(PaneStream.maxCols, PaneStream.maxRows);
      expect(stream.canObserve, isTrue);
    });

    test('a core without framed mode reads the pane instead', () async {
      stream.running = false;
      hc.framed = false;
      changes.value++;
      stream.running = true;
      await until(() => stream.unavailable.value, 'unavailable');
    });
  });
}
