import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/hc_frames.dart';

import 'fake_channel.dart';

/// A terminal as herdr-core lists it.
Map<String, Object?> hcTerminal(
  String address, {
  String state = 'live',
  Map<String, String> labels = const {},
  Map<String, Object?>? status,
  int turn = 0,
  String? name,
  String? parent,
  String title = '',
  String cwd = '/home/u/work',
  int pid = 1,
  List<String>? foreground = const ['sh'],
}) => {
  'address': address,
  'argv': ['/bin/sh'],
  'cols': 80,
  'rows': 24,
  'created_ms': 1,
  'cwd': cwd,
  'labels': labels,
  'state': state,
  'screen': 'exact',
  'title': title,
  'turn': turn,
  'name': ?name,
  'parent': ?parent,
  'status': ?status,
  'foreground': foreground == null
      ? null
      : {'pid': pid, 'name': 'sh', 'argv': foreground, 'cwd': cwd},
};

/// What the app reads of [t], to compare.
Map<String, Object?> hcTerminalView(HcTerminal t) => {
  'address': t.address,
  'live': t.live,
  'cwd': t.cwd,
  'title': t.title,
  'labels': t.labels,
  'turn': t.turn,
  'name': t.name,
  'status': t.status == null
      ? null
      : [t.status!.state, t.status!.app, t.status!.msg, t.status!.kind?.name],
  // The core's own: one seen here differs from a full read by its delay.
  'status_ms': t.statusMs?.millisecondsSinceEpoch,
  'parent': t.parent,
  'pid': t.foregroundPid,
};

/// One screen a client attached to, on stream channel 1 of its
/// connection.
class FakeHcScreen {
  FakeHcScreen._(this._c, this.terminal, this.params);

  final FakeChannel _c;
  final String terminal;

  /// The params of its `terminal.attach`.
  final Map<String, Object?> params;

  /// The bytes sent, and the bytes the client gave credit for.
  var sent = 0;
  var credited = 0;

  /// How many CREDIT frames came.
  var credits = 0;

  /// Whether the client sent CLOSE, or its connection closed.
  bool get detached => _detached || _c.closed;
  var _detached = false;

  void got(HcFrame f) {
    switch (f.kind) {
      case HcFrameKind.credit:
        credits++;
        credited += ByteData.sublistView(f.payload).getUint32(0, Endian.little);
      case HcFrameKind.close:
        _detached = true;
    }
  }

  void data(List<int> bytes) {
    sent += bytes.length;
    _c.replyRaw(encodeHcFrame(1, HcFrameKind.data, bytes));
  }

  /// The grid notice and a fresh [paint] of the screen at that grid.
  /// The test supplies the new rows rather than replaying terminal output.
  void resize(int cols, int rows, {required String paint}) {
    _grid(cols, rows);
    _paint(paint, cancel: true);
  }

  void _grid(int cols, int rows) {
    final grid = ByteData(4)
      ..setUint16(0, cols, Endian.little)
      ..setUint16(2, rows, Endian.little);
    _c.replyRaw(
      encodeHcFrame(1, HcFrameKind.resize, grid.buffer.asUint8List()),
    );
  }

  void _paint(String text, {bool cancel = false}) {
    final prefix = cancel ? '\x18' : '';
    final rows = text.replaceAll('\n', '\r\n');
    data(utf8.encode('$prefix\x1b[H\x1b[2J$rows'));
  }

  /// The core ends the stream, as when the program exits.
  void close({String reason = 'exited'}) => _c.replyRaw(
    encodeHcFrame(
      1,
      HcFrameKind.close,
      utf8.encode(jsonEncode({'reason': reason, 'exit_code': 0})),
    ),
  );
}

/// One tab of the app's layout: a row of terminal panes.
Map<String, Object?> hcTab(
  String id,
  List<String> terminals, {
  String name = '',
}) => {
  'id': id,
  'name': name,
  'root': {
    'id': id,
    'type': 'row',
    'children': [
      for (final (i, t) in terminals.indexed)
        {
          'id': 'p$id$i',
          'type': 'block',
          'content': {'terminal': t},
        },
    ],
  },
};

Map<String, Object?> hcSpace(
  String id,
  List<Map<String, Object?>> tabs, {
  String name = '',
  String folder = '/home/u/work',
}) => {'id': id, 'name': name, 'folder': folder, 'tabs': tabs};

/// A herdr-core in memory. It answers every request on a channel by its
/// method, as the real one answers many requests per connection: one at a
/// time, so a request it holds back holds up the ones behind it.
class FakeHc {
  FakeHc() {
    dialer.dialed.listen(_serve);
  }

  final dialer = FakeDialer();

  var terminals = [
    hcTerminal('t1', labels: {'herdr.space': 's1', 'herdr.tab': 'b1'}),
  ];

  /// The value of the `herdr-app` document; null when never written.
  Object? layout = {
    'spaces': [
      hcSpace('s1', [
        hcTab('b1', ['t1']),
      ]),
    ],
  };

  var text = 'hello';
  var generation = 1;

  /// Methods in the order they arrived.
  final methods = <String>[];

  /// Params of each request, in order.
  final requests = <(String, Map<String, Object?>)>[];

  /// Subscription channels, oldest first.
  final subscriptions = <FakeChannel>[];

  /// Error kinds to answer the next requests of a method with.
  final errors = <String, List<String>>{};

  /// The `hint` of each error kind, where it has one.
  final hints = <String, String>{};

  /// What `terminal.read` says besides its text when history is asked
  /// for, as for a busy full-screen program:
  /// `{'complete': false, 'how': 'screen', 'why': 'working'}`.
  Map<String, Object?> historyRead = const {'complete': true, 'how': 'history'};

  /// What runs in front in a terminal `terminal.run` starts; null: its
  /// argv, as a launch that is still starting.
  List<String>? runForeground;

  /// While set, `doc.get` replies wait for it.
  Completer<void>? holdDocs;

  /// While set, `terminal.get` replies wait for it.
  Completer<void>? holdGets;

  /// While set, replies to `terminal.read`s that ask for more than
  /// [holdReadsOver] lines wait for it.
  Completer<void>? holdReads;
  var holdReadsOver = 0;
  /// Replies to the next `terminal.get` requests, before [terminals]
  /// answers them.
  final gets = <Map<String, Object?>>[];

  /// While set, `terminal.send` replies wait for it, as for a person's
  /// draft on the PC.
  Completer<void>? holdSends;

  /// Methods that get no reply at all.
  final silent = <String>{};

  /// Whether `hello` switches a connection to framed mode when asked.
  var framed = true;

  /// Whether an attach that asks for resize notices gets them.
  var resizeNotices = true;

  /// Whether the attach reply, the grid and the first paint come in one
  /// read, as they can over SSH.
  var oneRead = false;

  /// The live screens attached, oldest first.
  final screens = <FakeHcScreen>[];

  /// Changes terminal [address]: its [turn], and [labels] set over its
  /// own. An empty value removes its label, as herdr-core 0.1.21 does.
  void update(String address, {int? turn, Map<String, String>? labels}) {
    terminals = [
      for (final t in terminals)
        t['address'] != address
            ? t
            : {
                ...t,
                'turn': ?turn,
                if (labels != null)
                  'labels': {
                    ...t['labels']! as Map<String, String>,
                    ...labels,
                  }..removeWhere((_, value) => value.isEmpty),
              },
    ];
  }

  int count(String method) => methods.where((m) => m == method).length;

  Future<HcClient> connect({Duration timeout = const Duration(seconds: 2)}) =>
      HcClient.connect(dialer.call, timeout: timeout);

  /// The `seq` of the last event.
  var seq = 0;

  /// Each terminal as the subscribers last heard of it, by address.
  var _told = <String, String>{};

  void _tell() => _told = {
    for (final t in terminals) t['address']! as String: jsonEncode(t),
  };

  /// Sends a notification on the newest subscription: `heartbeat`, or
  /// `missed` with the terminals now.
  void note(String method) {
    if (method == 'missed') _tell();
    _notify(method, {
      'seq': seq,
      if (method == 'missed') 'terminals': [...terminals],
    });
  }

  void _notify(String method, Map<String, Object?> params) => subscriptions.last
      .reply({'jsonrpc': '2.0', 'method': method, 'params': params});

  /// Sends the event [type] about [terminal] with [data], as the next in
  /// sequence. The terminals stay as they are.
  void event(String type, {String? terminal, Object? data, String? machine}) =>
      _notify('event', {
        'seq': ++seq,
        'type': type,
        'terminal': ?terminal,
        'data': data,
        'machine': ?machine,
      });

  /// Tells the subscribers how [terminals] changed since they last heard:
  /// `created` with the whole record for a new or changed terminal, as
  /// herdr-core sends it for one of a machine that comes back, and
  /// `removed` for one that went.
  void publish() {
    final told = _told;
    _tell();
    for (final t in terminals) {
      final address = t['address']! as String;
      if (told[address] != _told[address]) {
        event('created', terminal: address, data: t);
      }
    }
    for (final address in told.keys) {
      if (!_told.containsKey(address)) {
        event('removed', terminal: address, data: const <String, Object?>{});
      }
    }
  }

  /// Tells the subscribers that the document [name] changed: by default
  /// the layout.
  void docChanged({String name = 'herdr-app', String? machine}) =>
      event('doc', data: {'name': name, 'version': 2}, machine: machine);

  /// Sends [ansi] as output of [terminal] to its screens.
  void output(String terminal, String ansi) {
    for (final s in screens.where((s) => s.terminal == terminal)) {
      s.data(utf8.encode(ansi));
    }
  }

  void _serveFrames(FakeChannel c) {
    final decoder = HcFrameDecoder();
    FakeHcScreen? screen;
    c.rawWrites.listen((bytes) {
      for (final f in decoder.add(bytes)) {
        if (f.channel != 0) {
          screen?.got(f);
          continue;
        }
        final request = jsonDecode(utf8.decode(f.payload)) as Map;
        final method = request['method']! as String;
        final params = (request['params']! as Map).cast<String, Object?>();
        methods.add(method);
        requests.add((method, params));
        void reply(Map<String, Object?> body) => c.replyRaw(
          encodeHcFrame(
            0,
            HcFrameKind.data,
            utf8.encode(
              jsonEncode({'jsonrpc': '2.0', 'id': request['id'], ...body}),
            ),
          ),
        );
        final record = terminals
            .where((t) => t['address'] == params['terminal'])
            .firstOrNull;
        if (record == null || record['state'] != 'live') {
          final kind = record == null ? 'not_found' : 'finished';
          reply({
            'error': {
              'code': -32000,
              'message': kind,
              'data': {'kind': kind},
            },
          });
          continue;
        }
        final s = screen = FakeHcScreen._(
          c,
          record['address']! as String,
          params,
        );
        screens.add(s);
        final notices = resizeNotices && params['resize_notifications'] == true;
        if (oneRead) c.hold();
        reply({
          'result': {
            'channel': 1,
            'terminal': record,
            'resize_notifications': notices,
            'automatic_input': false,
            'size_control': false,
          },
        });
        if (notices) s._grid(record['cols']! as int, record['rows']! as int);
        // The first paint: the screen as it is.
        s._paint(text);
        c.release();
      }
    });
  }

  void _serve(FakeChannel c) {
    var turn = Future<void>.value();
    c.writes.listen((request) {
      turn = turn.then((_) => _answer(c, request));
    });
  }

  Future<void> _answer(FakeChannel c, Map<String, Object?> request) async {
    final id = request['id'];
    final method = request['method']! as String;
    final params = request['params']! as Map<String, Object?>;
    methods.add(method);
    requests.add((method, params));
    if (silent.contains(method)) return;
    void fail(String kind) => c.reply({
      'jsonrpc': '2.0',
      'id': id,
      'error': {
        'code': -32000,
        'message': 'fake',
        'data': {'kind': kind, 'hint': ?hints[kind]},
      },
    });
    final queued = errors[method];
    if (queued != null && queued.isNotEmpty) {
      fail(queued.removeAt(0));
      return;
    }
    // As herdr-core refuses a caller of another generation.
    if (params['generation'] case final int g
        when method == 'hello' && g != generation) {
      hints['unsupported_generation'] ??=
          'this core speaks generation $generation';
      fail('unsupported_generation');
      return;
    }
    final Map<String, Object?> result;
    switch (method) {
      case 'hello':
        final switching = framed && params['framed'] == true;
        result = {
          'generation': generation,
          'version': '0.1.20',
          'core': {'id': 'c', 'name': 'box'},
          'framed': switching,
          'methods': const <String>[],
          'features': ['resize_notifications'],
        };
        if (switching) {
          // As herdr-core: frames after the reply.
          c
            ..reply({'jsonrpc': '2.0', 'id': id, 'result': result})
            ..framed = true;
          _serveFrames(c);
          return;
        }
      case 'terminal.list':
        final now = [...terminals];
        result = {'terminals': now, 'hidden_finished': 0};
      case 'terminal.get':
        await holdGets?.future;
        if (gets.isNotEmpty) {
          result = gets.removeAt(0);
        } else if (terminals
                .where((t) => t['address'] == params['terminal'])
                .toList()
            case [final t]) {
          result = t;
        } else {
          fail('not_found');
          return;
        }
      case 'doc.get':
        await holdDocs?.future;
        result = {'value': layout, 'version': layout == null ? 0 : 1};
      case 'terminal.read':
        final lines = params['lines'] as int? ?? 0;
        if (lines > holdReadsOver) await holdReads?.future;
        final history = lines > 0;
        result = {
          'text': text,
          ...history ? historyRead : const {'complete': true, 'how': 'screen'},
        };
      case 'terminal.run':
        // As herdr-core: a new live terminal at the next free address, from
        // t9, with the labels and folder asked for.
        var n = 9;
        while (terminals.any((t) => t['address'] == 't$n')) {
          n++;
        }
        result = hcTerminal(
          't$n',
          labels: (params['labels'] as Map? ?? const {}).cast<String, String>(),
          cwd: params['cwd'] as String? ?? '/home/u',
          foreground:
              runForeground ?? (params['argv']! as List).cast<String>(),
        );
        terminals = [...terminals, result];
      case 'terminal.keys':
        result = {'turn': 0};
      case 'terminal.label':
        final address = params['terminal']! as String;
        update(
          address,
          labels: (params['labels']! as Map).cast<String, String>(),
        );
        result = terminals.singleWhere((t) => t['address'] == address);
        // As herdr-core tells its subscribers.
        if (subscriptions.isNotEmpty) {
          _told[address] = jsonEncode(result);
          event(
            'labels',
            terminal: address,
            data: {'labels': result['labels']},
          );
        }
      case 'terminal.send':
        await holdSends?.future;
        result = {'turn': 0};
      case 'events.subscribe':
        subscriptions.add(c);
        _tell();
        result = {
          'seq': seq,
          'terminals': [...terminals],
        };
      default:
        result = {};
    }
    c.reply({'jsonrpc': '2.0', 'id': id, 'result': result});
  }
}
