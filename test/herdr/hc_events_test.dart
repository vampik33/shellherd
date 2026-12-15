import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';

import '../support/fake_hc.dart';

HcNote _event(
  int seq,
  String type, {
  String? terminal,
  Object? data = const <String, Object?>{},
  String? machine,
}) => (
  method: 'event',
  params: {
    'seq': seq,
    'type': type,
    'terminal': ?terminal,
    'data': data,
    'machine': ?machine,
  },
);

Map<String, Object?> _copy(Map<String, Object?> j) =>
    jsonDecode(jsonEncode(j)) as Map<String, Object?>;

void main() {
  const none = (terminals: false, layout: false);
  const terminals = (terminals: true, layout: false);
  const layout = (terminals: false, layout: true);

  HcTerminalEvents events(List<Map<String, Object?>> records, {int seq = 5}) =>
      HcTerminalEvents({'seq': seq, 'terminals': records});

  Map<String, Map<String, Object?>> byAddress(HcTerminalEvents e) => {
    for (final r in e.records) r['address']! as String: r,
  };

  test('starts from the snapshot of the subscription', () {
    final e = events([hcTerminal('t1'), hcTerminal('t2', state: 'finished')]);
    expect(e.seq, 5);
    expect(e.terminals().map((t) => (t.address, t.live)), [
      ('t1', true),
      ('t2', false),
    ]);
  });

  test('an event at or below the last seq is in the records already', () {
    final e = events([hcTerminal('t1')]);
    for (final seq in [4, 5]) {
      expect(
        e.apply(_event(seq, 'title', terminal: 't1', data: {'title': 'x'})),
        none,
      );
    }
    expect(e.terminals().single.title, '');
    expect(
      e.apply(_event(6, 'title', terminal: 't1', data: {'title': 'x'})),
      terminals,
    );
    expect(e.terminals().single.title, 'x');
    expect(e.seq, 6);
  });

  test('created and restarted bring the whole record; labels with one adds '
      'it', () {
    final e = events([hcTerminal('t1')]);
    expect(
      e.apply(_event(6, 'created', terminal: 't2', data: hcTerminal('t2'))),
      terminals,
    );
    expect(
      e.apply(
        _event(7, 'restarted', terminal: 't1', data: hcTerminal('t1', pid: 9)),
      ),
      terminals,
    );
    final record = hcTerminal('t3', labels: {'a': 'b'});
    expect(
      e.apply(
        _event(
          8,
          'labels',
          terminal: 't3',
          data: {
            'labels': {'a': 'b'},
            'record': record,
          },
        ),
      ),
      terminals,
    );
    expect(byAddress(e), {
      't1': hcTerminal('t1', pid: 9),
      't2': hcTerminal('t2'),
      't3': record,
    });
  });

  test('finished drops what runs in front; lost keeps the terminal live '
      'without a pid', () {
    final e = events([
      hcTerminal('t1'),
      {...hcTerminal('t2'), 'pid': 4},
    ]);
    const end = {
      'reason': 'exited',
      'exit_code': 0,
      'signal': null,
      'finished_ms': 3,
    };
    e.apply(_event(6, 'finished', terminal: 't1', data: end));
    e.apply(
      _event(
        7,
        'lost',
        terminal: 't2',
        data: {...end, 'reason': 'signaled', 'finished_ms': null},
      ),
    );
    final [t1, t2] = e.terminals();
    expect((t1.live, t1.foregroundPid), (false, null));
    expect((t2.live, t2.foregroundPid), (true, null));
    expect(
      byAddress(e)['t1'],
      {...hcTerminal('t1', state: 'finished'), ...end}..remove('foreground'),
    );
    expect(byAddress(e)['t2']!['pid'], isNull);
  });

  test('a new word with no time in its event began when the event came; '
      'the time of a later event, or of a full read, is the core\'s', () {
    DateTime since(HcTerminalEvents e) => e.terminals().single.since!;
    final e = events([
      {...hcTerminal('t1', status: {'state': 'idle'}), 'status_ms': 2},
    ]);
    expect(since(e), DateTime.fromMillisecondsSinceEpoch(2));

    final before = DateTime.now().millisecondsSinceEpoch;
    e.apply(
      _event(16, 'status', terminal: 't1', data: {
        'status': {'state': 'working'},
      }),
    );
    final seen = since(e);
    expect(
      seen.millisecondsSinceEpoch,
      inInclusiveRange(before, DateTime.now().millisecondsSinceEpoch),
    );
    expect(e.terminals().single.statusMs, DateTime.fromMillisecondsSinceEpoch(2));

    // The same word: the time holds, through a label change too.
    e.apply(
      _event(17, 'status', terminal: 't1', data: {
        'status': {'state': 'working', 'msg': 'more'},
      }),
    );
    e.apply(
      _event(18, 'labels', terminal: 't1', data: {
        'labels': {'a': 'b'},
        'record': {...hcTerminal('t1', status: {'state': 'working'}), 'status_ms': 2},
      }),
    );
    expect(since(e), seen);

    // Another word in a label change's record: the core's time.
    e.apply(
      _event(19, 'labels', terminal: 't1', data: {
        'labels': {'a': 'c'},
        'record': {...hcTerminal('t1', status: {'state': 'idle'}), 'status_ms': 9},
      }),
    );
    expect(since(e), DateTime.fromMillisecondsSinceEpoch(9));

    // A time past what a DateTime holds is none: the word stays the same,
    // so the time known holds.
    e.apply(
      _event(20, 'labels', terminal: 't1', data: {
        'labels': {'a': 'd'},
        'record': {...hcTerminal('t1', status: {'state': 'idle'}), 'status_ms': 1 << 62},
      }),
    );
    expect(since(e), DateTime.fromMillisecondsSinceEpoch(9));

    // An event that says: its time.
    e.apply(
      _event(21, 'status', terminal: 't1', data: {
        'status': {'state': 'blocked'},
        'status_ms': 12,
      }),
    );
    expect(since(e), DateTime.fromMillisecondsSinceEpoch(12));

    // herdr-app 0.1.21's stale record: a label change's older time for the
    // same word does not move it back.
    e.apply(
      _event(22, 'labels', terminal: 't1', data: {
        'labels': {'a': 'e'},
        'record': {...hcTerminal('t1', status: {'state': 'blocked'}), 'status_ms': 11},
      }),
    );
    expect(since(e), DateTime.fromMillisecondsSinceEpoch(12));

    // A status event whose time is past what a DateTime holds has none.
    final at = DateTime.now().millisecondsSinceEpoch;
    e.apply(
      _event(23, 'status', terminal: 't1', data: {
        'status': {'state': 'idle'},
        'status_ms': 1 << 62,
      }),
    );
    expect(since(e).millisecondsSinceEpoch, greaterThanOrEqualTo(at));
  });

  test(
    'status sets the fields it has; one without status_ms keeps the last',
    () {
      final e = events([
        {...hcTerminal('t1'), 'status_ms': 2},
      ]);
      e.apply(
        _event(
          6,
          'status',
          terminal: 't1',
          data: {
            'status': {'state': 'working'},
            'records': {'a': 1},
            'reported': true,
          },
        ),
      );
      expect(byAddress(e)['t1'], {
        ...hcTerminal('t1', status: {'state': 'working'}),
        'status_ms': 2,
        'records': {'a': 1},
        'reported': true,
        // A new word, and no time: when it came (the test below).
        HcTerminalEvents.observedSinceField: isA<int>(),
      });
      e.apply(
        _event(
          7,
          'status',
          terminal: 't1',
          data: {'status': null, 'status_ms': 8},
        ),
      );
      expect(e.terminals().single.status, isNull);
      expect(byAddress(e)['t1']!['status_ms'], 8);
    },
  );

  test('a status that ends the work counts the turn, as the core does, '
      'whether its turn event follows or not', () {
    final e = events([hcTerminal('t1', turn: 3)], seq: 1);
    Map<String, Object?> status(String? state) => {
      'status': state == null ? null : {'state': state},
    };
    e.apply(_event(2, 'status', terminal: 't1', data: status('working')));
    expect(e.terminals().single.turn, 3, reason: 'starting work ends none');
    e.apply(_event(3, 'status', terminal: 't1', data: status('idle')));
    expect(e.terminals().single.turn, 4);
    e.apply(
      _event(4, 'turn', terminal: 't1', data: {'turn': 4, 'state': 'idle'}),
    );
    expect(e.terminals().single.turn, 4, reason: 'its turn event agrees');
    e.apply(_event(5, 'status', terminal: 't1', data: status('done')));
    expect(e.terminals().single.turn, 4, reason: 'idle to done ends none');
    e.apply(_event(6, 'status', terminal: 't1', data: status('working')));
    // A holder's crash replay: no turn event.
    e.apply(_event(7, 'status', terminal: 't1', data: status(null)));
    expect(e.terminals().single.turn, 5);
    e.apply(_event(8, 'status', terminal: 't1', data: {'records': {}}));
    expect(e.terminals().single.turn, 5, reason: 'no status, no change');
  });

  test('foreground null leaves the launch folder', () {
    final e = events([hcTerminal('t1', cwd: '/w')]);
    e.apply(
      _event(
        6,
        'foreground',
        terminal: 't1',
        data: {
          'pid': 3,
          'name': 'vim',
          'argv': ['vim'],
          'cwd': '/w/src',
        },
      ),
    );
    expect(
      (e.terminals().single.cwd, e.terminals().single.foregroundPid),
      ('/w/src', 3),
    );
    e.apply(_event(7, 'foreground', terminal: 't1', data: null));
    expect(
      (e.terminals().single.cwd, e.terminals().single.foregroundPid),
      ('/w', null),
    );
  });

  test('removed drops it; an event about a terminal not here, or of a type '
      'this does not know, changes nothing', () {
    final e = events([hcTerminal('t1'), hcTerminal('t2')]);
    expect(e.apply(_event(6, 'removed', terminal: 't2')), terminals);
    expect(
      e.apply(_event(7, 'title', terminal: 't9', data: {'title': 'x'})),
      none,
    );
    expect(e.apply(_event(8, 'unheard', terminal: 't1')), none);
    expect(e.seq, 8);
    expect(byAddress(e), {'t1': hcTerminal('t1')});
  });

  test('the layout, and no other document, is read again', () {
    final e = events([]);
    expect(
      e.apply(_event(6, 'doc', data: {'name': 'herdr-app', 'version': 2})),
      layout,
    );
    expect(
      e.apply(_event(7, 'doc', data: {'name': 'notes', 'version': 2})),
      none,
    );
    expect(
      e.apply(
        _event(
          8,
          'doc',
          data: {'name': 'herdr-app', 'version': 2},
          machine: 'rohan',
        ),
      ),
      none,
    );
    expect(e.apply(_event(9, 'doc', data: null)), layout, reason: 'no name');
  });

  test('missed brings a fresh snapshot and the layout again; a heartbeat '
      'nothing', () {
    final e = events([hcTerminal('t1')]);
    expect(e.apply((method: 'heartbeat', params: {'seq': 9})), none);
    expect(
      e.apply((
        method: 'missed',
        params: {
          'seq': 9,
          'terminals': [hcTerminal('t2')],
        },
      )),
      (terminals: true, layout: true),
    );
    expect(e.seq, 9);
    expect(byAddress(e).keys, ['t2']);
    expect(
      e.apply(_event(9, 'removed', terminal: 't2')),
      none,
      reason: 'in the snapshot',
    );
  });

  test('an event without its data is a protocol error', () {
    final e = events([hcTerminal('t1')]);
    for (final (i, type) in ['title', 'created', 'status'].indexed) {
      expect(
        () => e.apply(_event(6 + i, type, terminal: 't1', data: 'x')),
        throwsA(isA<HerdrProtocolException>()),
      );
    }
    expect(
      () => e.apply(
        _event(9, 'labels', terminal: 't1', data: {'labels': {}, 'record': 1}),
      ),
      throwsA(isA<HerdrProtocolException>()),
    );
  });

  test('property: the events applied to the snapshot give what a full read '
      'at the same seq gives, however the subscriber falls behind', () {
    for (var seed = 0; seed < 300; seed++) {
      final core = _Core(Random(seed));
      final rnd = Random(seed + 1000);
      for (var i = rnd.nextInt(6); i > 0; i--) {
        core.step();
      }
      final e = HcTerminalEvents(core.snapshot());
      var applied = core.seq;
      final queue = <Map<String, Object?>>[];
      void check(String when) {
        expect(e.seq, core.seq, reason: 'seed $seed, $when');
        // Less the time an event came, which only this side knows.
        expect(
          {
            for (final MapEntry(:key, :value) in byAddress(e).entries)
              key: {...value}..remove(HcTerminalEvents.observedSinceField),
          },
          core.records,
          reason: 'seed $seed, $when',
        );
        // What the cache reads from them.
        expect(
          jsonEncode(e.terminals().map(hcTerminalView).toList()),
          jsonEncode(
            core.records.values
                .map(HcTerminal.fromJson)
                .map(hcTerminalView)
                .toList(),
          ),
          reason: 'seed $seed, $when',
        );
      }

      void deliver(Map<String, Object?> params) {
        final seq = params['seq']! as int;
        final stale = seq <= applied;
        final type = params['type'];
        final got = e.apply((method: 'event', params: params));
        final data = params['data'];
        final want = stale
            ? none
            : type == 'doc'
            ? (
                terminals: false,
                layout:
                    params['machine'] == null &&
                    (data! as Map)['name'] == 'herdr-app',
              )
            : terminals;
        expect(got, want, reason: 'seed $seed, event $params');
        if (!stale) applied = seq;
      }

      for (var step = 0; step < 60; step++) {
        queue.addAll(core.step());
        switch (rnd.nextInt(10)) {
          case 0:
            // Behind: the queue is dropped for a fresh snapshot, and some
            // of it may still come after that.
            final dropped = [...queue];
            queue.clear();
            expect(e.apply((method: 'missed', params: core.snapshot())), (
              terminals: true,
              layout: true,
            ));
            applied = core.seq;
            check('after missed');
            for (final params in dropped) {
              if (rnd.nextBool()) deliver(params);
            }
            check('after stale events');
          case 1 || 2 || 3:
            // Not yet.
            break;
          default:
            final last = queue.lastOrNull;
            for (final params in queue) {
              deliver(params);
            }
            queue.clear();
            if (last != null && rnd.nextInt(4) == 0) deliver(last);
            check('step $step');
        }
      }
      queue.forEach(deliver);
      check('the end');
    }
  });
}

/// herdr-core as its schema tells it: each change to its terminals, and the
/// event it sends about it (schema/README.md, Events).
class _Core {
  _Core(this.rnd);

  final Random rnd;
  final records = <String, Map<String, Object?>>{};
  var seq = 0;
  var _next = 1;

  Map<String, Object?> snapshot() => {
    'seq': seq,
    'terminals': [for (final r in records.values) _copy(r)],
  };

  T _pick<T>(List<T> from) => from[rnd.nextInt(from.length)];

  Map<String, Object?> _emit(
    String type,
    String? terminal,
    Object? data, {
    String? machine,
  }) => {
    'seq': ++seq,
    'type': type,
    'terminal': ?terminal,
    'data': data is Map<String, Object?> ? _copy(data) : data,
    'machine': ?machine,
  };

  Map<String, Object?>? _status() => rnd.nextInt(3) == 0
      ? null
      : {
          'state': _pick(['idle', 'working', 'done', 'blocked', 'error']),
          if (rnd.nextBool()) 'app': _pick(['claude-code', 'codex']),
          if (rnd.nextBool()) 'msg': 'm${rnd.nextInt(9)}',
          if (rnd.nextBool())
            'kind': _pick(['permission', 'question', 'auth', 'other', null]),
        };

  Map<String, Object?> _foreground() => {
    'pid': 100 + rnd.nextInt(50),
    'name': 'sh',
    'argv': ['sh'],
    'cwd': '/w/${rnd.nextInt(4)}',
  };

  Map<String, String> _labels() => {
    for (final key in ['herdr.space', 'herdr.tab', 'herdr.seen', 'where'])
      if (rnd.nextBool()) key: 'v${rnd.nextInt(5)}',
  };

  Map<String, Object?> _record(String address) => {
    ...hcTerminal(
      address,
      labels: _labels(),
      turn: rnd.nextInt(5),
      name: rnd.nextBool() ? 'n${rnd.nextInt(3)}' : null,
      parent: rnd.nextInt(4) == 0 ? 't1' : null,
      title: 'title${rnd.nextInt(3)}',
      status: _status(),
    ),
    'pid': 10 + rnd.nextInt(90),
    'keep': rnd.nextBool(),
    'status_ms': rnd.nextBool() ? null : rnd.nextInt(1000),
    if (rnd.nextBool()) 'foreground': _foreground() else 'foreground': null,
  };

  /// Whether [status] ends the turn of [t], and if so counts it, as the
  /// core does: the agent stops working.
  bool _endsTurn(Map<String, Object?> t, Object? status) {
    bool working(Object? s) => s is Map && s['state'] == 'working';
    final ended = working(t['status']) && !working(status);
    if (ended) t['turn'] = (t['turn']! as int) + 1;
    return ended;
  }

  /// One change, and the events about it in order.
  List<Map<String, Object?>> step() {
    final live = [
      for (final MapEntry(:key, :value) in records.entries)
        if (value['state'] == 'live') key,
    ];
    final any = records.keys.toList();
    final kind = rnd.nextInt(14);
    if (kind == 0 || any.isEmpty) {
      final address = 't${_next++}';
      records[address] = _record(address);
      return [_emit('created', address, records[address])];
    }
    if (kind == 1) {
      return [
        _emit('doc', null, {
          'name': _pick(['herdr-app', 'notes']),
          'version': rnd.nextInt(9),
        }, machine: rnd.nextInt(3) == 0 ? 'rohan' : null),
      ];
    }
    final address = _pick(any);
    final t = records[address]!;
    switch (kind) {
      case 2:
        records.remove(address);
        return [_emit('removed', address, const <String, Object?>{})];
      case 3:
        t['title'] = 'title${rnd.nextInt(9)}';
        return [
          _emit('title', address, {'title': t['title']}),
        ];
      case 4:
        t['labels'] = _labels();
        return [
          _emit('labels', address, {'labels': t['labels']}),
        ];
      case 5:
        t['turn'] = (t['turn']! as int) + 1;
        return [
          _emit('turn', address, {'turn': t['turn'], 'state': 'idle'}),
        ];
      case 6:
        final data = <String, Object?>{
          'status': _status(),
          'records': {'k': rnd.nextInt(3)},
          'reported': true,
          // An older machine sends none.
          if (rnd.nextBool()) 'status_ms': rnd.nextInt(1000),
        };
        final ended = _endsTurn(t, data['status']);
        t.addAll(data);
        return [
          _emit('status', address, data),
          // A holder's crash replay sends no turn event.
          if (ended && rnd.nextInt(4) > 0)
            _emit('turn', address, {'turn': t['turn'], 'state': 'idle'}),
        ];
      case 7:
        t['keep'] = rnd.nextBool();
        return [
          _emit('keep', address, {'keep': t['keep']}),
        ];
      case 8:
        t['cols'] = 40 + rnd.nextInt(80);
        t['rows'] = 10 + rnd.nextInt(40);
        return [
          _emit('size', address, {'cols': t['cols'], 'rows': t['rows']}),
        ];
      case 9:
        t['foreground'] = rnd.nextBool() ? _foreground() : null;
        return [_emit('foreground', address, t['foreground'])];
      case 10 when live.contains(address):
        // Its status is cleared just before.
        final cleared = <String, Object?>{
          'status': null,
          'records': const <String, Object?>{},
          'reported': true,
          'status_ms': rnd.nextInt(1000),
        };
        final ended = _endsTurn(t, null);
        t.addAll(cleared);
        final end = <String, Object?>{
          'reason': _pick(['exited', 'killed']),
          'exit_code': rnd.nextInt(2),
          'signal': null,
          'finished_ms': rnd.nextInt(1000),
        };
        t
          ..addAll(end)
          ..['state'] = 'finished'
          ..remove('foreground');
        return [
          _emit('status', address, cleared),
          if (ended) _emit('turn', address, {'turn': t['turn'], 'state': null}),
          _emit('finished', address, end),
        ];
      case 11 when live.contains(address):
        final end = <String, Object?>{
          'reason': 'signaled',
          'exit_code': null,
          'signal': 9,
          'finished_ms': null,
        };
        t
          ..addAll(end)
          ..['pid'] = null
          ..remove('foreground');
        return [_emit('lost', address, end)];
      case 12:
        records[address] = _record(address);
        return [_emit('restarted', address, records[address])];
      default:
        return const [];
    }
  }
}
