import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/link_liveness.dart';

import '../support/poll.dart';

void main() {
  late LinkLiveness liveness;
  late int closes;
  late int pingCalls;

  /// What the fake ping does; by default it never answers.
  late Future<void> Function() ping;

  LinkLiveness make({
    Duration idle = const Duration(milliseconds: 60),
    Duration deadline = const Duration(milliseconds: 150),
    Duration slack = const Duration(milliseconds: 100),
  }) => liveness = LinkLiveness(
    ping: () {
      pingCalls++;
      return ping();
    },
    close: () => closes++,
    idle: idle,
    deadline: deadline,
    slack: slack,
  );

  setUp(() {
    closes = 0;
    pingCalls = 0;
    ping = () => Completer<void>().future;
  });
  tearDown(() => liveness.stop());

  test('pings after idle silence, and closes when nothing answers', () async {
    make().start();
    await until(() => pingCalls == 1, 'the ping');
    expect(closes, 0);
    await until(() => closes == 1, 'the close');
    expect(pingCalls, 1);
  });

  test(
    'bytes after a ping keep it open, and the next silence pings again',
    () async {
      make().start();
      await until(() => pingCalls == 1, 'the first ping');
      liveness.received();
      await until(() => pingCalls == 2, 'the second ping');
      liveness.received();
      await until(() => pingCalls == 3, 'the third ping');
      expect(closes, 0);
    },
  );

  test('no ping while bytes keep coming', () async {
    make(idle: const Duration(milliseconds: 100)).start();
    // Ten times the idle time, with bytes every 20 ms.
    for (var i = 0; i < 50; i++) {
      liveness.received();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(pingCalls, 0);
    expect(closes, 0);
  });

  test('check pings at once, and only once while one waits', () async {
    make(idle: const Duration(minutes: 1)).start();
    liveness.check();
    liveness.check();
    expect(pingCalls, 1);
    await until(() => closes == 1, 'the close');
  });

  test('a check answered in time keeps it open', () async {
    make(idle: const Duration(minutes: 1)).start();
    ping = () async => liveness.received();
    liveness.check();
    expect(pingCalls, 1);
    // A second check pings again: the first was answered.
    liveness.check();
    expect(pingCalls, 2);
    expect(closes, 0);
  });

  test('a ping that fails does not close it before the deadline', () async {
    make(idle: const Duration(minutes: 1)).start();
    ping = () async => throw StateError('closed');
    liveness.check();
    await Future<void>.delayed(Duration.zero);
    expect(closes, 0);
    await until(() => closes == 1, 'the close at the deadline');
  });

  test('a deadline that fires late, as after a freeze, pings again', () async {
    make(idle: const Duration(minutes: 1)).start();
    liveness.check();
    // The event loop stands still past the deadline and the slack, the
    // way a frozen app does.
    sleep(const Duration(milliseconds: 400));
    await until(() => pingCalls == 2, 'a second ping');
    expect(closes, 0);
    await until(() => closes == 1, 'the close after the second deadline');
    expect(pingCalls, 2);
  });

  test('pause drops the ping on its way, and judges nothing', () async {
    make().start();
    await until(() => pingCalls == 1, 'the ping');
    liveness.pause();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    liveness.check();
    expect(pingCalls, 1);
    expect(closes, 0);
  });

  test('resume pings at once, and judges again', () async {
    make(idle: const Duration(minutes: 1)).start();
    liveness.pause();
    liveness.resume();
    expect(pingCalls, 1);
    await until(() => closes == 1, 'the close');
  });

  test('bytes while paused start no timer', () async {
    make().start();
    liveness.pause();
    liveness.received();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(pingCalls, 0);
    expect(closes, 0);
  });

  test('stop ends the pings and the close', () async {
    make().start();
    liveness.stop();
    liveness.check();
    liveness.received();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(pingCalls, 0);
    expect(closes, 0);
  });

  test('stop while a ping waits keeps it open', () async {
    make(idle: const Duration(minutes: 1)).start();
    liveness.check();
    liveness.stop();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(closes, 0);
  });
}
