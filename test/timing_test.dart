import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/timing.dart';

void main() {
  late List<String> logs;

  setUp(() {
    timingLogs = true;
    addTearDown(() => timingLogs = false);
    logs = [];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message!);
    addTearDown(() => debugPrint = print);
  });

  test('timed returns the result and logs the step', () async {
    expect(await timed('step', () async => 42), 42);
    expect(logs.single, matches(RegExp(r'^shellherd: timing step: \d+ ms$')));
  });

  test('timed logs a failed step and rethrows its error', () async {
    final error = StateError('broken');
    await expectLater(
      timed<void>('step', () async => throw error),
      throwsA(same(error)),
    );
    expect(
      logs.single,
      matches(RegExp(r'^shellherd: timing step: \d+ ms \(failed\)$')),
    );
  });

  test('nothing is logged with timing logs off', () async {
    timingLogs = false;
    expect(await timed('step', () async => 1), 1);
    await expectLater(
      timed<void>('step', () async => throw StateError('x')),
      throwsStateError,
    );
    logTiming('step', Stopwatch());
    expect(logs, isEmpty);
  });

  test('logTiming gives the elapsed milliseconds', () async {
    final watch = Stopwatch()..start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    logTiming('wait', watch);
    final ms = int.parse(RegExp(r': (\d+) ms$').firstMatch(logs.single)![1]!);
    expect(ms, greaterThanOrEqualTo(30));
  });
}
