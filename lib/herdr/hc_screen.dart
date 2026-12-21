/// The live screen of a Herdr-app pane: herdr-core's `terminal.attach`
/// as an observer (schema/README.md, Attach streams), on a connection of
/// its own in framed mode (api/hc_frames.dart).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'api/hc_client.dart';
import 'api/hc_frames.dart';
import 'api/herdr_client.dart';
import 'pane_stream.dart';

/// A [ScreenOpener] for the terminals of herdr-core behind [dial].
ScreenOpener hcScreenOpener(
  HerdrDialer dial, {
  Duration timeout = const Duration(seconds: 15),
}) =>
    (terminal, size) => HcScreenChannel.open(dial, terminal, size, timeout);

/// The longest hello reply the live screen takes: 1 MiB. herdr-core's
/// `HelloResult` (schema/hc.openrpc.json) is a few KiB: its version, the
/// names of its methods and features, and its login session. The
/// connection is not framed until the reply ends.
const hcHelloMaxLine = 1024 * 1024;

/// One attach: the core sends the terminal's screen as it is, then the
/// program's output. The terminal is drawn at its own grid, which the core
/// tells first and on each resize ([ScreenResize]); an observer never
/// resizes it. A terminal that is gone or finished gives one
/// [ScreenClosed] that says so.
class HcScreenChannel implements ScreenChannel {
  HcScreenChannel._(this._channel, this._terminal, this._size) {
    // A connection can fail before the attach waits for its reply.
    _hello.future.ignore();
    _attached.future.ignore();
    _input = _channel.input.listen(
      _onBytes,
      onError: _fail,
      onDone: () => _fail(null),
    );
  }

  /// Dials [dial], switches the connection to framed mode and attaches to
  /// [terminal]. Throws a [HerdrException] when the core refuses it, other
  /// than for a terminal that is gone, or does not answer within [timeout].
  static Future<ScreenChannel> open(
    HerdrDialer dial,
    String terminal,
    PaneSize size,
    Duration timeout,
  ) async {
    const method = 'terminal.attach';
    final screen = HcScreenChannel._(
      await openChannel(dial, timeout, method),
      terminal,
      size,
    );
    try {
      await screen._attach(timeout);
      return screen;
    } on HerdrApiException catch (e) {
      // herdrCodeOf: not_found and finished.
      if (e.code != 'pane_not_found') {
        screen.close();
        rethrow;
      }
      screen._finish(ScreenClosed(e.explained, gone: true));
      return screen;
    } catch (_) {
      screen.close();
      rethrow;
    }
  }

  /// The credit a stream starts with is 256 KiB; the app gives back what
  /// it drew in steps of a quarter of that, not per frame.
  static const creditStep = 64 * 1024;

  final HerdrChannel _channel;
  final String _terminal;
  final PaneSize _size;
  late final StreamSubscription<List<int>> _input;
  final _records = StreamController<ScreenRecord>();

  /// The reply of the hello line, before the connection is framed.
  final _line = BytesBuilder(copy: false);
  final _hello = Completer<Map<String, Object?>>();
  final _frames = HcFrameDecoder();
  final _attached = Completer<Map<String, Object?>>();

  /// The stream's channel, once the attach is answered.
  int? _stream;
  var _uncredited = 0;

  @override
  Stream<ScreenRecord> get records => _records.stream;

  Future<void> _attach(Duration timeout) async {
    _write(
      utf8.encode(
        '${jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'hello',
          'params': {'generation': HcClient.generation, 'framed': true},
        })}\n',
      ),
    );
    // The attach goes right behind the hello, not after its reply: one
    // round trip fewer. herdr-core reads the hello line through a buffered
    // reader that it then reads frames from, so the bytes after the line
    // wait there (server.rs `connection`, herdr-core 0.1.23 and master).
    // A core that stays in plain mode only gets a line it never ends: the
    // connection closes at the check below.
    final request = {
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'terminal.attach',
      'params': {
        'terminal': _terminal,
        'cols': _size.cols,
        'rows': _size.rows,
        'observe': true,
        'resize_notifications': true,
      },
    };
    _write(
      encodeHcFrame(0, HcFrameKind.data, utf8.encode(jsonEncode(request))),
    );
    final hello = await _reply(_hello.future, 'hello', timeout);
    if (hello['framed'] != true) {
      throw const HerdrProtocolException(
        'herdr-core did not switch to framed mode',
      );
    }
    await _reply(_attached.future, 'terminal.attach', timeout);
  }

  /// Takes the attach reply [result] as it comes: the frames after it in
  /// the same read are the stream's already.
  void _attachedBy(Map<String, Object?> result) {
    final channel = switch (result['channel']) {
      final int c => c,
      _ => throw const HerdrProtocolException(
        'terminal.attach: no channel in the reply',
      ),
    };
    // Without resize notices, the grid is the terminal's at the attach.
    if (result['resize_notifications'] != true) {
      if (result['terminal']
          case {'cols': final int cols, 'rows': final int rows}
          when cols != _size.cols || rows != _size.rows) {
        _add(ScreenResize(cols, rows));
      }
    }
    _stream = channel;
  }

  Future<Map<String, Object?>> _reply(
    Future<Map<String, Object?>> reply,
    String method,
    Duration timeout,
  ) => reply.timeout(
    timeout,
    onTimeout: () => throw HerdrTimeoutException(method, timeout),
  );

  void _onBytes(List<int> chunk) {
    try {
      if (!_hello.isCompleted) {
        final end = chunk.indexOf(0x0A);
        if (_line.length + (end < 0 ? chunk.length : end) > hcHelloMaxLine) {
          throw const HerdrProtocolException(
            'hello: a reply over $hcHelloMaxLine bytes',
          );
        }
        if (end < 0) {
          _line.add(chunk);
          return;
        }
        _line.add(chunk.sublist(0, end));
        _answer(_hello, 'hello', _json(_line.takeBytes()));
        chunk = chunk.sublist(end + 1);
      }
      for (final frame in _frames.add(chunk)) {
        _onFrame(frame);
      }
    } on HerdrException catch (e) {
      _fail(e);
    }
  }

  void _onFrame(HcFrame frame) {
    if (frame.channel == 0) {
      if (frame.kind != HcFrameKind.data || _attached.isCompleted) return;
      final message = _json(frame.payload);
      // Only the attach is asked on channel 0.
      if (message['id'] == 2) {
        try {
          final result = _result('terminal.attach', message);
          _attachedBy(result);
          _attached.complete(result);
        } on HerdrException catch (e) {
          _attached.completeError(e);
        }
      }
      return;
    }
    if (frame.channel != _stream) return;
    switch (frame.kind) {
      case HcFrameKind.data:
        _add(ScreenFrame(bytes: frame.payload));
        _uncredited += frame.payload.length;
        if (_uncredited >= creditStep) {
          _write(encodeHcCredit(frame.channel, _uncredited));
          _uncredited = 0;
        }
      case HcFrameKind.resize when frame.payload.length >= 4:
        final grid = ByteData.sublistView(frame.payload);
        _add(
          ScreenResize(
            grid.getUint16(0, Endian.little),
            grid.getUint16(2, Endian.little),
          ),
        );
      case HcFrameKind.close:
        // `{"reason": "exited", "exit_code": 0, "signal": null}`.
        final reason = frame.payload.isEmpty
            ? null
            : _json(frame.payload)['reason'];
        _finish(ScreenClosed(reason is String ? reason : null));
    }
  }

  static Map<String, Object?> _json(List<int> bytes) {
    try {
      if (jsonDecode(utf8.decode(bytes)) case final Map<String, Object?> m) {
        return m;
      }
    } on FormatException {
      // Below.
    }
    throw const HerdrProtocolException('herdr-core sent a bad message');
  }

  /// Completes [reply] with the result of [message], or its error: a
  /// refusal fails the request, not the connection.
  static void _answer(
    Completer<Map<String, Object?>> reply,
    String method,
    Map<String, Object?> message,
  ) {
    try {
      reply.complete(_result(method, message));
    } on HerdrException catch (e) {
      reply.completeError(e);
    }
  }

  static Map<String, Object?> _result(
    String method,
    Map<String, Object?> message,
  ) => switch ((message['error'], message['result'])) {
    (final Map<String, Object?> error, _) => throw hcApiException(
      method,
      error,
    ),
    (_, final Map<String, Object?> result) => result,
    _ => throw HerdrProtocolException('$method: reply has no result object'),
  };

  void _add(ScreenRecord record) {
    if (!_records.isClosed) _records.add(record);
  }

  void _write(List<int> bytes) {
    try {
      _channel.write(bytes);
    } on StateError {
      // The channel has just closed; its end comes as done.
    }
  }

  /// The connection ended: with [error], or closed.
  void _fail(Object? error) {
    final e = error ?? const HerdrConnectionClosedException('terminal.attach');
    for (final waiting in [_hello, _attached]) {
      if (!waiting.isCompleted) waiting.completeError(e);
    }
    if (error != null && !_records.isClosed) _records.addError(error);
    close();
  }

  /// Ends the stream with [closed] as its last record.
  void _finish(ScreenClosed closed) {
    _add(closed);
    close();
  }

  var _closed = false;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_input.cancel());
    unawaited(_channel.close());
    if (!_records.isClosed) unawaited(_records.close());
  }
}
