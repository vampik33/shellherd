import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

/// A TCP proxy on 127.0.0.1 that makes the link to a local server behave
/// like a poor mobile network: [latency] delays each direction, a
/// [bytesPerSecond] cap slows it, [stall] holds all data without closing
/// anything, the way a dead mobile link does, and [reset] drops every
/// connection, the way a network switch does.
///
/// Settings apply at once, also to the connections already open.
class NetProxy {
  NetProxy._(this._server, this._targetPort) {
    _server.listen(_accept);
  }

  /// Listens on a free port of 127.0.0.1 and forwards each connection to
  /// [targetPort] there.
  static Future<NetProxy> start(int targetPort) async => NetProxy._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    targetPort,
  );

  final ServerSocket _server;
  final int _targetPort;
  final _links = <_Link>{};

  int get port => _server.port;

  /// Added to each chunk in each direction: a round trip takes twice this.
  Duration latency = Duration.zero;

  /// The most each direction of each connection carries per second; null
  /// for no cap.
  int? bytesPerSecond;

  /// New connections are closed at once, as with no route to the host.
  bool refuse = false;

  /// Connections open now.
  int get connections => _links.length;

  /// Bytes taken from one side and not yet given to the other.
  int get held => _links.fold(0, (sum, link) => sum + link.held);

  /// Connections accepted so far.
  int get accepted => _accepted;
  var _accepted = 0;

  /// Bytes delivered to the clients, of all connections so far.
  int get downloaded => _downloaded;
  var _downloaded = 0;

  var _stalled = false;
  var _flowing = Completer<void>()..complete();

  /// Holds all data, of open and new connections, until [resume]. Nothing
  /// is closed: each side sees only silence.
  void stall() {
    if (_stalled) return;
    _stalled = true;
    _flowing = Completer<void>();
  }

  /// Delivers what [stall] held, and lets data flow again.
  void resume() {
    if (!_stalled) return;
    _stalled = false;
    _flowing.complete();
  }

  /// Drops every open connection at once, without a FIN on either side's
  /// data still held.
  void reset() {
    for (final link in [..._links]) {
      link.destroy();
    }
  }

  Future<void> close() async {
    await _server.close();
    reset();
    resume();
  }

  Future<void> _accept(Socket client) async {
    _accepted++;
    if (refuse) {
      client.destroy();
      return;
    }
    final Socket server;
    try {
      server = await Socket.connect(InternetAddress.loopbackIPv4, _targetPort);
    } catch (_) {
      client.destroy();
      return;
    }
    final link = _Link(this, client, server);
    _links.add(link);
    link.start();
  }
}

/// One proxied connection: a pipe in each direction.
class _Link {
  _Link(this._proxy, this._client, this._server);

  final NetProxy _proxy;
  final Socket _client;
  final Socket _server;
  var _destroyed = false;
  var _pipesDone = 0;
  late final _pipes = [
    _Pipe(_proxy, _client, _server, this),
    _Pipe(_proxy, _server, _client, this),
  ];

  int get held => _pipes.fold(0, (sum, pipe) => sum + pipe.held);

  void start() {
    // A write to a side that closed fails on its done future, as a broken
    // pipe: unheard, it would fail the test that runs then.
    for (final socket in [_client, _server]) {
      unawaited(socket.done.then((_) {}, onError: (Object _) => destroy()));
    }
    for (final pipe in _pipes) {
      pipe.start();
    }
  }

  void pipeDone() {
    if (++_pipesDone == 2) destroy();
  }

  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _client.destroy();
    _server.destroy();
    _proxy._links.remove(this);
  }
}

/// Carries [_from]'s data to [_to], each chunk once its latency has passed,
/// within the rate cap, and never while the proxy is stalled; in order.
class _Pipe {
  _Pipe(this._proxy, this._from, this._to, this._link);

  final NetProxy _proxy;
  final Socket _from;
  final Socket _to;
  final _Link _link;
  final _queue = Queue<(DateTime, Uint8List)>();
  var _ended = false;
  Completer<void>? _more;

  /// Bytes taken and not yet written; a chunk being written counts whole.
  int get held => _held;
  var _held = 0;

  void start() {
    _from.listen(
      (bytes) {
        _queue.add((DateTime.now().add(_proxy.latency), bytes));
        _held += bytes.length;
        _wake();
      },
      onError: (Object _) => _link.destroy(),
      onDone: () {
        _ended = true;
        _wake();
      },
      cancelOnError: true,
    );
    unawaited(_pump());
  }

  void _wake() {
    final more = _more;
    _more = null;
    more?.complete();
  }

  Future<void> _pump() async {
    try {
      while (!_link._destroyed) {
        if (_queue.isEmpty) {
          if (_ended) break;
          await (_more = Completer<void>()).future;
          continue;
        }
        final (due, bytes) = _queue.first;
        final wait = due.difference(DateTime.now());
        if (wait > Duration.zero) await Future<void>.delayed(wait);
        await _proxy._flowing.future;
        if (_link._destroyed) return;
        _queue.removeFirst();
        await _send(bytes);
        _held -= bytes.length;
      }
      if (_link._destroyed) return;
      // The sender closed its side: so does this one, once all went.
      await _to.flush();
      await _to.close();
    } catch (_) {
      _link.destroy();
      return;
    }
    _link.pipeDone();
  }

  /// Writes [bytes], in slices of a twentieth of a second's worth when the
  /// rate is capped.
  Future<void> _send(Uint8List bytes) async {
    var at = 0;
    while (at < bytes.length) {
      await _proxy._flowing.future;
      if (_link._destroyed) return;
      final rate = _proxy.bytesPerSecond;
      final slice = rate == null
          ? bytes.length - at
          : (rate ~/ 20).clamp(1, bytes.length - at);
      _to.add(Uint8List.sublistView(bytes, at, at + slice));
      if (identical(_to, _link._client)) _proxy._downloaded += slice;
      at += slice;
      if (rate != null) {
        await Future<void>.delayed(
          Duration(microseconds: slice * 1000000 ~/ rate),
        );
      }
    }
  }
}
