import 'dart:async';

import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';

/// A [Notifier] that keeps what it was asked to do.
class RecordingNotifier implements Notifier {
  final shown = <(Host, AgentAlert)>[];
  final cancelled = <(String, String)>[];

  /// The panes of each host whose alert the system shows, for
  /// [cancelStale]; nothing else keeps it current.
  final up = <String, Set<String>>{};

  /// When set, [cancelStale] has its list once it completes.
  Completer<void>? listed;

  @override
  Future<void> show(Host host, AgentAlert alert) async =>
      shown.add((host, alert));

  @override
  Future<void> cancel(String hostId, String paneId) async =>
      cancelled.add((hostId, paneId));

  @override
  Future<void> cancelStale(
    String hostId, {
    required Set<String>? Function() keep,
  }) async {
    await listed?.future;
    final listedUp = {...?up[hostId]};
    final kept = keep();
    if (kept == null) return;
    for (final paneId in listedUp.difference(kept)) {
      cancelled.add((hostId, paneId));
    }
  }
}
