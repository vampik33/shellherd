import 'package:flutter/foundation.dart';

/// Whether [logTiming] logs. Off unless the build has
/// `--dart-define=SHELLHERD_TIMING=true`: the app logs only what went wrong
/// otherwise. Tests turn it on.
bool timingLogs = const bool.fromEnvironment('SHELLHERD_TIMING');

/// Logs how long a step of a connection or a read took, to find where a
/// slow link spends its time, as `shellherd: timing <what>: <ms> ms`, and
/// `(failed)` after a step that threw. Only with [timingLogs].
void logTiming(String what, Stopwatch watch, {bool failed = false}) {
  if (!timingLogs) return;
  debugPrint(
    'shellherd: timing $what: ${watch.elapsedMilliseconds} ms'
    '${failed ? ' (failed)' : ''}',
  );
}

/// Runs [step] and logs how long it took (see [logTiming]).
Future<T> timed<T>(String what, Future<T> Function() step) async {
  final watch = Stopwatch()..start();
  try {
    final result = await step();
    logTiming(what, watch);
    return result;
  } catch (_) {
    logTiming(what, watch, failed: true);
    rethrow;
  }
}
