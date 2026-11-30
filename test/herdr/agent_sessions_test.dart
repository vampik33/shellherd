/// [AgentSessions] on the real clock.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/transcript/agent_sessions.dart';

import '../support/poll.dart';

const _id1 = '0d6c1f3e-1b2a-4c5d-8e9f-0a1b2c3d4e5f';
const _id2 = '8215e075-8c72-44b7-85df-f7793bc23d03';
const _id3 = '142989e8-15e1-4adb-9046-7d45cb8b3666';

/// Long enough for a lookup that should not happen to show.
const _settle = Duration(milliseconds: 60);

void main() {
  group('AgentSessions', () {
    late List<List<int>> asked;
    late Map<int, String> files;
    late int changes;
    Object? failWith;
    Completer<void>? hold;
    late AgentSessions sessions;

    Future<Map<int, String>> lookup(List<int> pids) async {
      asked.add(pids);
      await hold?.future;
      if (failWith case final e?) throw e;
      return {for (final p in pids) p: ?files[p]};
    }

    AgentSessions start({Duration refresh = const Duration(minutes: 1)}) =>
        sessions = AgentSessions(
          lookup,
          name: 'Test',
          onChange: () => changes++,
          refreshEvery: refresh,
        );

    setUp(() {
      asked = [];
      files = {1: _id1, 2: _id2};
      changes = 0;
      failWith = null;
      hold = null;
    });
    tearDown(() => sessions.close());

    test('looks up new pids once; drops pids no longer wanted', () async {
      start();
      sessions.want({2, 1});
      await until(() => changes == 1, 'the first lookup');
      expect(asked, [
        [1, 2],
      ]);
      expect(sessions.known, {1: _id1, 2: _id2});

      sessions.want({1, 2});
      await Future<void>.delayed(_settle);
      expect(asked, hasLength(1), reason: 'nothing new');

      sessions.want({1, 2, 3});
      await until(() => asked.length == 2, 'the new pid');
      expect(asked.last, [3]);
      await Future<void>.delayed(_settle);
      expect(changes, 1, reason: 'pid 3 has no session');

      sessions.want({1});
      expect(sessions.known, {1: _id1});
      await Future<void>.delayed(_settle);
      expect(asked, hasLength(2));
    });

    test('a refresh finds a new session in the same process', () async {
      start(refresh: const Duration(milliseconds: 40));
      sessions.want({1});
      await until(() => changes == 1, 'the first lookup');
      // /clear
      files[1] = _id3;
      await until(() => changes == 2, 'the new session');
      expect(sessions.known, {1: _id3});
      final lookups = asked.length;
      await until(() => asked.length > lookups + 1, 'more refreshes');
      expect(changes, 2, reason: 'the same session is no change');
      expect(
        asked.every((pids) => pids.length == 1 && pids.first == 1),
        isTrue,
      );
    });

    test('a session file that goes away drops the session', () async {
      start(refresh: const Duration(milliseconds: 40));
      sessions.want({1});
      await until(() => changes == 1, 'the first lookup');
      files.remove(1);
      await until(() => changes == 2, 'the refresh');
      expect(sessions.known, isEmpty);
    });

    test('one lookup that misses a known session keeps it, as a file read '
        'while it is rewritten; two in a row drop it', () async {
      start(refresh: const Duration(milliseconds: 40));
      sessions.want({1});
      await until(() => changes == 1, 'the first lookup');
      var gate = hold = Completer();
      final lookups = asked.length;
      await until(() => asked.length == lookups + 1, 'a refresh');
      // Gone for this lookup only.
      files.remove(1);
      final miss = gate;
      gate = hold = Completer();
      miss.complete();
      await until(() => asked.length == lookups + 2, 'the next refresh');
      expect(sessions.known, {1: _id1}, reason: 'one miss');
      expect(changes, 1);
      files[1] = _id1;
      var found = gate;
      gate = hold = Completer();
      found.complete();
      await until(() => asked.length == lookups + 3, 'one more');
      files.remove(1);
      found = gate;
      gate = hold = Completer();
      found.complete();
      await until(() => asked.length == lookups + 4, 'one more');
      expect(sessions.known, {1: _id1}, reason: 'a miss after a hit');
      expect(changes, 1);
      hold = null;
      gate.complete();
      await until(() => changes == 2, 'the second miss in a row');
      expect(sessions.known, isEmpty);
    });

    test('a failed lookup keeps what was known and tries again', () async {
      start(refresh: const Duration(milliseconds: 40));
      sessions.want({1});
      await until(() => changes == 1, 'the first lookup');
      failWith = StateError('link stalled');
      files[1] = _id3;
      final lookups = asked.length;
      await until(() => asked.length >= lookups + 2, 'failed refreshes');
      expect(sessions.known, {1: _id1});
      failWith = null;
      await until(() => changes == 2, 'a refresh that works');
      expect(sessions.known, {1: _id3});
    });

    test('a pid wanted during a lookup is looked up after it', () async {
      start();
      final gate = hold = Completer();
      sessions.want({1});
      await until(() => asked.length == 1, 'the first lookup');
      sessions.want({1, 2});
      await Future<void>.delayed(_settle);
      expect(asked, hasLength(1), reason: 'one lookup at a time');
      hold = null;
      gate.complete();
      await until(() => sessions.known.length == 2, 'both sessions');
      expect(asked, [
        [1],
        [2],
      ]);
    });

    test('a pid dropped during its lookup does not come back', () async {
      start();
      final gate = hold = Completer();
      sessions.want({1, 2});
      await until(() => asked.length == 1, 'the lookup');
      sessions.want({1});
      hold = null;
      gate.complete();
      await until(() => changes == 1, 'the lookup ended');
      expect(sessions.known, {1: _id1});
    });

    test('after close nothing is looked up or reported', () async {
      start(refresh: const Duration(milliseconds: 20));
      final gate = hold = Completer();
      sessions.want({1});
      await until(() => asked.length == 1, 'the lookup');
      sessions.close();
      hold = null;
      gate.complete();
      await Future<void>.delayed(_settle);
      expect(changes, 0);
      expect(asked, hasLength(1));
      sessions.want({5});
      await Future<void>.delayed(_settle);
      expect(asked, hasLength(1));
    });
  });
}
