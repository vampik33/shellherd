import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../ssh/host.dart';
import 'api/herdr_client.dart';

/// The socket paths that the links of this isolate found, by host and
/// session (for herdr-core an `HcSocket`, with where it came from), so
/// that a new link skips the lookup exec, one round trip and a shell
/// start. Held in memory only: a path found again after a restart
/// costs one exec. A host whose socket is set by hand has nothing to keep.
class SocketPaths {
  final _paths = <String, Object>{};

  /// How many lookups have started for each key: only the latest keeps
  /// the path it found.
  final _lookups = <String, int>{};

  /// What the path of [host] is kept under: anything that can make the
  /// lookup find another socket, so that an edited host looks it up again.
  static String keyOf(Host host) => jsonEncode([
    host.address,
    host.port,
    host.user,
    host.herdrKind.name,
    host.herdrSession,
  ]);

  /// The path kept for [host]; null while there is none.
  Object? operator [](Host host) => _paths[keyOf(host)];

  /// Keeps [path] for [host], as a link that connected there does.
  @visibleForTesting
  void operator []=(Host host, Object path) => _paths[keyOf(host)] = path;

  /// What [connect] gives for the socket of [host]: at the path kept for
  /// it, else at the one [lookup] finds, which is then kept.
  ///
  /// Where no server listens at a kept path ([HerdrNoSocketException]), as
  /// when the server moved its socket, [lookup] runs once and [connect]
  /// tries the path it finds; the same path again throws the first error.
  /// Other errors, such as a timeout, keep the path: the server may only be
  /// slow.
  ///
  /// A found path is kept only if no lookup for [host] started after the
  /// one that found it: a later lookup saw the server more recently. An
  /// attempt that ends after a newer one, such as one its link gave up on,
  /// keeps nothing.
  Future<T> connect<P extends Object, T>(
    Host host,
    Future<P> Function() lookup,
    Future<T> Function(P path) connect,
  ) async {
    final key = keyOf(host);
    final kept = _paths[key];
    HerdrNoSocketException? stale;
    StackTrace? staleTrace;
    if (kept is P) {
      try {
        return await connect(kept);
      } on HerdrNoSocketException catch (e, trace) {
        if (_paths[key] == kept) _paths.remove(key);
        stale = e;
        staleTrace = trace;
      }
    }
    final turn = _lookups[key] = (_lookups[key] ?? 0) + 1;
    final path = await lookup();
    if (stale != null && path == kept) {
      Error.throwWithStackTrace(stale, staleTrace!);
    }
    final result = await connect(path);
    if (_lookups[key] == turn) _paths[key] = path;
    return result;
  }
}
