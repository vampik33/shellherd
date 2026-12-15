import 'hc_models.dart';
import 'herdr_errors.dart';
import 'json_fields.dart';
import 'models.dart' show statusTime;

/// One notification of an `events.subscribe` connection: `event`,
/// `heartbeat` or `missed`, and its `params`.
typedef HcNote = ({String method, Map<String, Object?> params});

/// What a notification changed: the terminals, or the documents, which
/// come only by `doc.get`.
typedef HcChanged = ({bool terminals, bool layout});

/// The terminals of herdr-core as its event stream tells them: the
/// snapshot that `events.subscribe` replies with, kept current by each
/// notification after it, as the Herdr app keeps its own (herdr-core's
/// schema/README.md, Events; herdr-app's `EventLines`). No change needs a
/// `terminal.list`.
///
/// A record stays the JSON the core sent, so an event sets just the
/// fields it names. An event at or below [seq] is in the records already.
/// `missed` (this subscriber fell behind) brings a fresh snapshot in
/// their place, and may have hidden a document change. A document change
/// carries no value: the `herdr-app` one, the layout, is read again. One
/// from another machine (`machine`) is that machine's, not this one's.
///
/// The records are keyed by address, not in the core's order, which no
/// caller needs.
class HcTerminalEvents {
  /// From the reply of `events.subscribe`: `{seq, terminals}`.
  HcTerminalEvents(Map<String, Object?> snapshot) {
    _reset(snapshot);
  }

  final _records = <String, Map<String, Object?>>{};
  var _seq = 0;

  /// The `seq` of the last change applied.
  int get seq => _seq;

  /// Every terminal, finished ones too, as the core sent it.
  Iterable<Map<String, Object?>> get records => _records.values;

  /// Every terminal, finished ones too.
  List<HcTerminal> terminals() => [
    for (final record in _records.values) HcTerminal.fromJson(record),
  ];

  static const _none = (terminals: false, layout: false);

  /// Applies [note]. Throws [HerdrProtocolException] for one this cannot
  /// read.
  HcChanged apply(HcNote note) {
    final p = note.params;
    switch (note.method) {
      case 'missed':
        _reset(p);
        return (terminals: true, layout: true);
      case 'event':
        final seq = jsonOptional<int>(p, 'seq');
        if (seq != null) {
          if (seq <= _seq) return _none;
          _seq = seq;
        }
        return _event(p);
      default:
        return _none;
    }
  }

  void _reset(Map<String, Object?> snapshot) {
    _seq = jsonOptional<int>(snapshot, 'seq') ?? 0;
    _records
      ..clear()
      ..addEntries(
        jsonList(
          snapshot,
          'terminals',
          (t) => t,
        ).map((t) => MapEntry(jsonField<String>(t, 'address'), {...t})),
      );
  }

  HcChanged _event(Map<String, Object?> p) {
    final type = jsonField<String>(p, 'type');
    if (type == 'doc') {
      final name = switch (p['data']) {
        final Map<String, Object?> d => d['name'],
        _ => null,
      };
      final layout =
          p['machine'] == null && (name == null || name == HcLayout.document);
      return (terminals: false, layout: layout);
    }
    final address = jsonField<String>(p, 'terminal');
    Map<String, Object?> data() => jsonField<Map<String, Object?>>(p, 'data');
    final whole = switch (type) {
      'created' || 'restarted' => data(),
      'labels' => jsonOptional<Map<String, Object?>>(data(), 'record'),
      _ => null,
    };
    if (whole != null) {
      final record = {...whole};
      // A label change brings the whole record, whose time of the status
      // can be older than the one known: that holds while the word does
      // (herdr-app 0.1.21 `EventLines::apply`).
      final was = _records[address];
      if (type == 'labels' &&
          was != null &&
          _word(was['status']) == _word(record['status'])) {
        if (statusTime(was[observedSinceField]) ?? statusTime(was['status_ms'])
            case final since?) {
          record[observedSinceField] = since.millisecondsSinceEpoch;
        }
      }
      _records[address] = record;
      return (terminals: true, layout: false);
    }
    final t = _records[address];
    if (t == null) return _none;
    void set(List<String> keys) {
      final fields = data();
      for (final key in keys) {
        t[key] = fields[key];
      }
    }

    switch (type) {
      case 'removed':
        _records.remove(address);
      case 'finished' || 'lost':
        set(const ['reason', 'exit_code', 'signal', 'finished_ms']);
        // A kept terminal stays live while it waits for a new shell.
        final lost = type == 'lost';
        t['state'] = lost ? 'live' : 'finished';
        if (lost) t['pid'] = null;
        t.remove('foreground');
      case 'status':
        // Only the fields it has: an older machine's lacks `status_ms`.
        final fields = data();
        final wasWorking = _working(t['status']);
        final changed = _word(t['status']) != _word(fields['status']);
        for (final key in const [
          'status',
          'records',
          'reported',
          'status_ms',
        ]) {
          if (fields.containsKey(key)) t[key] = fields[key];
        }
        // The turn ends when the agent stops working, as the core counts
        // it (herdr-core 0.1.23, status.rs `end_turn`). Its `turn` event
        // follows with the same number, except after a holder's crash
        // replay (runtime.rs `take_over`), which sends none.
        if (wasWorking && !_working(t['status']) && t['turn'] is int) {
          t['turn'] = (t['turn']! as int) + 1;
        }
        // An older core's event has no time: a new word began when it came,
        // as the Herdr app takes it (herdr-app `EventLines::apply`).
        if (statusTime(fields['status_ms']) != null) {
          t.remove(observedSinceField);
        } else if (changed) {
          t[observedSinceField] = DateTime.now().millisecondsSinceEpoch;
        }
      case 'turn':
        set(const ['turn']);
      case 'title':
        set(const ['title']);
      case 'labels':
        set(const ['labels']);
      case 'keep':
        set(const ['keep']);
      case 'size':
        set(const ['cols', 'rows']);
      case 'foreground':
        // Null once nothing runs in front.
        t['foreground'] = jsonOptional<Map<String, Object?>>(p, 'data');
      default:
        return _none;
    }
    return (terminals: true, layout: false);
  }

  /// Where a record keeps the time its status word changed as seen here,
  /// when the core's event did not say ([HcTerminal.since]); the core's
  /// own `status_ms` stays as it sent it.
  static const observedSinceField = 'agent_since';

  /// The state word of [status], or null without one.
  static Object? _word(Object? status) =>
      status is Map<String, Object?> ? status['state'] : null;

  static bool _working(Object? status) =>
      status is Map<String, Object?> && status['state'] == 'working';
}
