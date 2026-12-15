import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shellherd/herdr/api/herdr_client.dart';

/// In-memory [HerdrChannel]. The test plays the server through [reply],
/// [replyRaw] and [end], and reads what the client sent from [sent].
class FakeChannel implements HerdrChannel {
  final _input = StreamController<List<int>>();
  final sent = <Map<String, Object?>>[];
  final _firstWrite = Completer<Map<String, Object?>>();
  final _writes = StreamController<Map<String, Object?>>();
  var closed = false;

  /// While set, a write throws it.
  Object? writeError;

  @override
  Stream<List<int>> get input => _input.stream;

  /// Set once the connection is in herdr-core's framed mode: writes are
  /// frames then, on [rawWrites].
  var framed = false;
  final _raw = StreamController<List<int>>();

  /// Each write the client made in framed mode.
  final rawSent = <List<int>>[];

  /// What the client wrote in framed mode. Single-subscription.
  Stream<List<int>> get rawWrites => _raw.stream;

  @override
  void write(List<int> bytes) {
    if (writeError case final error?) throw error;
    if (framed) {
      rawSent.add(bytes);
      _raw.add(bytes);
      return;
    }
    final msg = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    // What the client writes after a framed hello is frames, whether or
    // not the reply has come.
    if (msg['method'] == 'hello' &&
        (msg['params'] as Map?)?['framed'] == true) {
      framed = true;
    }
    sent.add(msg);
    _writes.add(msg);
    if (!_firstWrite.isCompleted) _firstWrite.complete(msg);
  }

  /// Every request the client writes, for a server that answers several
  /// on one channel. Single-subscription.
  Stream<Map<String, Object?>> get writes => _writes.stream;

  @override
  Future<void> close() async {
    closed = true;
    end();
  }

  /// The first request the client wrote.
  Future<Map<String, Object?>> get request => _firstWrite.future;

  void reply(Map<String, Object?> msg) => replyRaw(encodeNdjson(msg));

  void replyRaw(List<int> bytes) {
    if (_held case final held?) {
      held.add(bytes);
      return;
    }
    if (!_input.isClosed) _input.add(bytes);
  }

  BytesBuilder? _held;

  /// Replies from now on wait for [release], to come in one read.
  void hold() => _held ??= BytesBuilder();

  void release() {
    final held = _held;
    _held = null;
    if (held != null && held.isNotEmpty) replyRaw(held.takeBytes());
  }

  /// The channel fails with [error], which is not from herdr.
  void fail(Object error) => _input.addError(error);

  /// The server closes the connection. Not awaited: a controller's close()
  /// completes only once a listener sees "done".
  void end() {
    if (!_input.isClosed) unawaited(_input.close());
  }
}

/// Hands out a fresh [FakeChannel] per dial and records each one.
class FakeDialer {
  final channels = <FakeChannel>[];
  final _dialed = StreamController<FakeChannel>.broadcast();
  Object? failWith;

  /// Passed on to [FakeChannel.writeError] of each new channel.
  Object? writeError;

  Future<HerdrChannel> call() async {
    if (failWith != null) throw failWith!;
    final c = FakeChannel()..writeError = writeError;
    channels.add(c);
    _dialed.add(c);
    return c;
  }

  /// Every channel the client dials, from now on.
  Stream<FakeChannel> get dialed => _dialed.stream;

  /// Completes with the next channel the client dials.
  Future<FakeChannel> get next => _dialed.stream.first;
}
