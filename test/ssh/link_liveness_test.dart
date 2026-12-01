import 'dart:async';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/link_liveness.dart';

const idle = Duration(seconds: 10);
const deadline = Duration(seconds: 10);
const slack = Duration(seconds: 2);

/// A [LinkLiveness] on fake time, whose clocks a test can move apart: a
/// frozen app moves the monotonic clock past its timers, a sleeping device
/// moves the wall clock past the monotonic one.
class Harness {
  Harness(this.async);

  final FakeAsync async;
  var monotonicJump = Duration.zero;
  var wallJump = Duration.zero;
  var closes = 0;
  var pingCalls = 0;

  /// What the fake ping does; by default it never answers.
  Future<void> Function() ping = () => Completer<void>().future;

  late final liveness = LinkLiveness(
    ping: () {
      pingCalls++;
      return ping();
    },
    close: () => closes++,
    idle: idle,
    deadline: deadline,
    slack: slack,
    monotonic: () => async.elapsed + monotonicJump,
    wall: () =>
        DateTime.utc(2026).add(async.elapsed + monotonicJump + wallJump),
  );

  void elapse(Duration d) => async.elapse(d);
}

void fake(void Function(Harness h) body) => fakeAsync((async) {
  final h = Harness(async);
  body(h);
  h.liveness.stop();
});

const s = Duration(seconds: 1);

void main() {
  test('pings after idle silence, and closes when nothing answers', () {
    fake((h) {
      h.liveness.start();
      h.elapse(idle - s);
      expect(h.pingCalls, 0);
      h.elapse(s);
      expect(h.pingCalls, 1);
      h.elapse(deadline - s);
      expect(h.closes, 0);
      h.elapse(s);
      expect(h.closes, 1);
      h.elapse(idle * 5);
      expect(h.pingCalls, 1, reason: 'stopped after the close');
    });
  });

  test('bytes after a ping keep it open, and the next silence pings again', () {
    fake((h) {
      h.liveness.start();
      h.elapse(idle);
      h.elapse(deadline - s);
      h.liveness.received();
      h.elapse(idle);
      expect(h.pingCalls, 2);
      expect(h.closes, 0);
    });
  });

  test('no ping while bytes keep coming', () {
    fake((h) {
      h.liveness.start();
      for (var i = 0; i < 100; i++) {
        h.elapse(const Duration(seconds: 3));
        h.liveness.received();
      }
      expect(h.pingCalls, 0);
      expect(h.closes, 0);
    });
  });

  test('check pings at once, and only once while one waits', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      h.liveness.check();
      expect(h.pingCalls, 1);
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('a check answered in time keeps it open', () {
    fake((h) {
      h.liveness.start();
      h.ping = () async => h.liveness.received();
      h.liveness.check();
      h.async.flushMicrotasks();
      h.liveness.check();
      expect(h.pingCalls, 2);
      h.async.flushMicrotasks();
      h.elapse(deadline);
      expect(h.closes, 0);
    });
  });

  test('a ping that fails closes only at the deadline', () {
    fake((h) {
      h.liveness.start();
      h.ping = () async => throw StateError('closed');
      h.liveness.check();
      h.async.flushMicrotasks();
      expect(h.closes, 0);
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('a deadline that fires late, as after a freeze, pings again', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      // The app was frozen: its timers fire long after they were due.
      h.monotonicJump += const Duration(seconds: 30);
      h.elapse(deadline);
      expect(h.closes, 0);
      expect(h.pingCalls, 2);
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('a deadline across a device sleep pings again', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      // The device slept: the wall clock went on, the monotonic did not.
      h.wallJump += const Duration(minutes: 5);
      h.elapse(deadline);
      expect(h.closes, 0);
      expect(h.pingCalls, 2);
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('a lateness within the slack still closes', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      h.monotonicJump += slack - s;
      h.wallJump += slack - s;
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('paused, it keeps pinging after idle but never closes', () {
    fake((h) {
      h.liveness.start();
      h.liveness.pause();
      h.elapse(idle * 6);
      expect(h.pingCalls, 6);
      expect(h.closes, 0);
      h.liveness.check();
      expect(h.pingCalls, 6, reason: 'no check while paused');
    });
  });

  test('pause drops the ping on its way', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      h.liveness.pause();
      h.elapse(deadline * 3);
      expect(h.closes, 0);
    });
  });

  test('resume pings at once, and judges again', () {
    fake((h) {
      h.liveness.start();
      h.liveness.pause();
      h.elapse(const Duration(minutes: 3));
      final before = h.pingCalls;
      h.liveness.resume();
      expect(h.pingCalls, before + 1);
      h.elapse(deadline);
      expect(h.closes, 1);
    });
  });

  test('stop ends the pings and the close', () {
    fake((h) {
      h.liveness.start();
      h.liveness.check();
      h.liveness.stop();
      h.liveness.check();
      h.liveness.received();
      h.liveness.resume();
      h.elapse(idle * 5);
      expect(h.pingCalls, 1);
      expect(h.closes, 0);
    });
  });

  // Random runs of events, against what must always hold: it closes at
  // most once, never while paused or after stop, never sooner than the
  // deadline after the last byte; paused, a ping goes at least every idle
  // without bytes; and once left alone, unpaused, with no byte and no
  // clock jump, it closes within idle and deadline.
  test('property: random events keep the invariants', () {
    for (var seed = 0; seed < 500; seed++) {
      final random = Random(seed);
      fakeAsync((async) {
        var monotonicJump = Duration.zero;
        var wallJump = Duration.zero;
        var paused = false;
        var stopped = false;
        var answering = true;
        var closes = 0;
        var pings = 0;
        var lastByte = Duration.zero;
        Duration now() => async.elapsed + monotonicJump;
        late final LinkLiveness subject;

        void received() {
          lastByte = now();
          subject.received();
        }

        subject = LinkLiveness(
          ping: () {
            pings++;
            if (answering && random.nextInt(3) == 0) {
              Timer(Duration(milliseconds: random.nextInt(15000)), () {
                if (answering) received();
              });
            }
            return Completer<void>().future;
          },
          close: () {
            closes++;
            expect(paused, isFalse, reason: 'seed $seed: closed while paused');
            expect(stopped, isFalse, reason: 'seed $seed: closed after stop');
            expect(
              now() - lastByte,
              greaterThanOrEqualTo(deadline),
              reason: 'seed $seed: closed too soon after a byte',
            );
          },
          idle: idle,
          deadline: deadline,
          slack: slack,
          monotonic: now,
          wall: () => DateTime.utc(2026).add(now() + wallJump),
        );

        subject.start();
        for (var step = 0; step < 40 && closes == 0; step++) {
          switch (random.nextInt(9)) {
            case 0:
              received();
            case 1:
              subject.check();
            case 2:
              paused = true;
              subject.pause();
            case 3:
              if (paused) lastByte = now();
              paused = false;
              subject.resume();
            case 4:
              monotonicJump += Duration(seconds: random.nextInt(60));
            case 5:
              wallJump += Duration(seconds: random.nextInt(600));
            case 6 || 7 || 8:
              if (paused) {
                final before = pings;
                final quiet = lastByte;
                async.elapse(idle * 3);
                if (lastByte == quiet) {
                  expect(
                    pings - before,
                    greaterThanOrEqualTo(2),
                    reason: 'seed $seed: no keepalive while paused',
                  );
                }
              } else {
                async.elapse(Duration(milliseconds: random.nextInt(25000)));
              }
          }
        }
        if (closes == 0) {
          // Left alone: no more answers, bytes or clock jumps.
          answering = false;
          if (paused) {
            paused = false;
            lastByte = now();
            subject.resume();
          }
          async.elapse(idle + deadline + slack);
          expect(closes, 1, reason: 'seed $seed: never closed when left alone');
        }
        stopped = true;
        subject.stop();
        async.elapse(const Duration(minutes: 1));
        expect(closes, 1, reason: 'seed $seed: closed more than once');
      });
    }
  });
}
