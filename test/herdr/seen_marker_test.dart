import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/pane_poller.dart';
import 'package:shellherd/herdr/seen_marker.dart';
import 'package:shellherd/herdr/server_api.dart';

import '../support/poll.dart';

const _settle = Duration(milliseconds: 30);

/// A session whose one pane, p1, is done with [turn].
HerdrSnapshot _done(int turn) => HerdrSnapshot(
  version: '1',
  protocol: 1,
  workspaces: const [],
  tabs: const [],
  panes: [
    Pane(
      id: 'p1',
      workspaceId: 's1',
      tabId: 'b1',
      status: AgentStatus.done,
      turn: turn,
    ),
  ],
  agents: const [],
);

void main() {
  late List<_Link> links;
  late HerdrConnection connection;
  late PanePoller poller;
  late ValueNotifier<bool> current;
  late SeenMarker marker;

  /// What the cache of the next link publishes first.
  late HerdrSnapshot first;

  setUp(() async {
    links = [];
    first = _done(0);
    connection = HerdrConnection(
      () async {
        final link = _Link(first);
        links.add(link);
        return link.open;
      },
      backoff: (_) => const Duration(milliseconds: 1),
      debounce: const Duration(milliseconds: 1),
    );
    // The chat is current, so no read needs to come first.
    poller = PanePoller(() => null, 'p1');
    current = ValueNotifier(true);
    connection.connect();
    await until(() => connection.state.value is LinkLive, 'the link');
  });
  tearDown(() {
    marker.dispose();
    current.dispose();
    poller.dispose();
    connection.dispose();
  });

  SeenMarker mark() =>
      marker = SeenMarker(connection, 'p1', poller, current: current);

  test('a mark asked while one is on its way runs once afterwards', () async {
    final api = links.single.api..hold = Completer();
    links.single.publish(_done(1));
    mark();
    await until(() => api.marks.length == 1, 'the first mark');
    links.single.publish(_done(2));
    links.single.publish(_done(3));
    await Future<void>.delayed(_settle);
    expect(api.marks, hasLength(1), reason: 'one mark at a time');

    api.hold!.complete();
    await until(() => api.marks.length == 2, 'the mark asked meanwhile');
    await Future<void>.delayed(_settle);
    expect(api.marks, [(null, 1), (1, 3)]);
  });

  test('a mark that failed is tried again at the next change', () async {
    final api = links.single.api
      ..failNext = const HerdrTimeoutException('terminal.label', Duration.zero);
    links.single.publish(_done(1));
    mark();
    await until(() => api.marks.length == 1, 'the failed mark');
    await Future<void>.delayed(_settle);
    expect(api.marks, hasLength(1));

    links.single.publish(_done(1));
    await until(() => api.marks.length == 2, 'the mark again');
    expect(api.marks.last, (null, 1));

    // Marked now: the same turn is not marked again.
    links.single.publish(_done(1));
    await Future<void>.delayed(_settle);
    expect(api.marks, hasLength(2));
  });

  test('a new link marks the same turn again', () async {
    links.single.publish(_done(1));
    mark();
    await until(() => links.single.api.marks.length == 1, 'the mark');

    first = _done(1);
    links.single.done.complete();
    await until(
      () => links.length == 2 && connection.state.value is LinkLive,
      'the new link',
    );
    await until(() => links.last.api.marks.isNotEmpty, 'the mark on it');
    expect(links.last.api.marks, [(1, 1)]);
    expect(links.first.api.marks, hasLength(1));
  });
}

/// One link: its api records the marks, its cache publishes what the test
/// gives it.
class _Link {
  _Link(this._first);

  final HerdrSnapshot _first;
  final api = _Api();
  final done = Completer<void>();
  void Function(HerdrSnapshot)? _publish;

  void publish(HerdrSnapshot snapshot) => _publish!(snapshot);

  late final open = OpenLink(
    api: api,
    control: _NoControl(),
    cache: (onSnapshot, {required debounce, required refreshEvery}) {
      _publish = onSnapshot;
      return _Cache(onSnapshot, _first);
    },
    done: done.future,
    close: ({broken = false}) {},
  );
}

class _Cache implements SnapshotCache {
  _Cache(this._onSnapshot, this._first);

  final void Function(HerdrSnapshot) _onSnapshot;
  final HerdrSnapshot _first;

  @override
  Future<void> start() async => _onSnapshot(_first);

  @override
  Future<Object> get lost => Completer<Object>().future;

  @override
  Future<void> close() async {}
}

class _NoControl extends Fake implements SessionControl {}

class _Api extends Fake implements PaneApi {
  /// `(acked, upTo)` of each mark, in order.
  final marks = <(int?, int?)>[];

  /// While set, marks wait for it.
  Completer<void>? hold;

  /// The next mark fails with this.
  Object? failNext;

  @override
  Future<int?> markSeen(
    String paneId, {
    int? acked,
    int? upTo,
    required bool Function() looking,
  }) async {
    marks.add((acked, upTo));
    await hold?.future;
    if (failNext case final error?) {
      failNext = null;
      throw error;
    }
    return upTo;
  }
}
