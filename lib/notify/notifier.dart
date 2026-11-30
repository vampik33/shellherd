import 'dart:async';
import 'dart:convert';

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../herdr/api/herdr_client.dart';
import '../ssh/host.dart';
import 'agent_watcher.dart';

/// Shows and takes back the notification of one agent.
abstract interface class Notifier {
  Future<void> show(Host host, AgentAlert alert);
  Future<void> cancel(String hostId, String paneId);
}

/// The pane that a notification opens.
class PaneTarget {
  const PaneTarget(this.hostId, this.paneId);

  final String hostId;
  final String paneId;

  String encode() => jsonEncode([hostId, paneId]);

  /// Null for a payload that is not a [PaneTarget].
  static PaneTarget? decode(String? payload) {
    if (payload == null) return null;
    try {
      if (jsonDecode(payload) case [final String hostId, final String paneId]) {
        return PaneTarget(hostId, paneId);
      }
    } on FormatException {
      // Not ours.
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is PaneTarget && other.hostId == hostId && other.paneId == paneId;

  @override
  int get hashCode => Object.hash(hostId, paneId);
}

/// The id of the notification of one pane. It must be the same in every
/// isolate and run, which [String.hashCode] does not promise: FNV-1a, 31
/// bits, never [reservedNotificationId].
int notificationId(String hostId, String paneId) {
  var h = 0x811c9dc5;
  for (final unit in utf8.encode('$hostId/$paneId')) {
    h = ((h ^ unit) * 0x01000193) & 0xffffffff;
  }
  final id = h & 0x7fffffff;
  return id == reservedNotificationId ? id ^ 1 : id;
}

/// The id of the permanent notification of the background service.
const reservedNotificationId = 1;

/// The text of the notification of [alert].
({String title, String body}) alertText(Host host, AgentAlert alert) => (
  title: switch (alert.status) {
    AgentStatus.blocked => '${alert.agent} needs you',
    _ => '${alert.agent} is done',
  },
  body: [host.label, if (alert.where.isNotEmpty) alert.where].join(' · '),
);

const _channelId = 'agents';

/// [Notifier] on the system notifications: Android, or the desktop
/// notification server on Linux.
class LocalNotifier implements Notifier {
  LocalNotifier._(
    this._plugin,
    this._linux,
    this._linuxDeadline,
    this._linuxLostAfter,
    this._linuxLeftover,
  );

  final FlutterLocalNotificationsPlugin _plugin;

  /// The Linux plugin, when it is the one this host registered. It is called
  /// directly: [_plugin] picks a platform by `defaultTargetPlatform`, so in a
  /// Linux debug build that emulates Android it would send every call to the
  /// Android plugin, which is not there, and drop it.
  final LinuxFlutterLocalNotificationsPlugin? _linux;

  /// How long one Linux call holds up the next calls of its id.
  final Duration _linuxDeadline;

  /// How long a Linux show waits for the answer to an earlier show of its
  /// id before that one counts as lost.
  final Duration _linuxLostAfter;

  /// The Linux plugin ids that the plugin tracked when this notifier was
  /// set up, left by an earlier run, that no call has looked at yet.
  final Set<int> _linuxLeftover;

  /// The Linux calls of each notification id, kept for good: a show that
  /// counted as lost can end at any time.
  final _linuxQueues = <int, _LinuxQueue>{};

  /// Runs [call] with the plugin id to use, a show if [show], once the
  /// earlier Linux calls of [id] have ended or passed their deadline; a
  /// failure still reaches the caller of its own call.
  ///
  /// The Linux plugin learns a notification's id only when the desktop has
  /// answered its show, so a cancel that overtook the show would find
  /// nothing and leave the alert up: the calls of one id run in order. A
  /// desktop that never answers would then hold up the pane for good, so
  /// each call holds up the next only until its deadline; a show answered
  /// after it is closed again if the last thing asked of its id was a
  /// cancel, which may have run first.
  ///
  /// A show never starts while an earlier show of its plugin id waits for
  /// its answer: the plugin keeps one desktop id per plugin id, so with two
  /// in flight one alert could not be closed. Only the last call asked of
  /// an id runs, so a show held that way gives way to any later call. An
  /// earlier show still unanswered after [_linuxLostAfter] counts as lost:
  /// the pane moves to another of its [linuxSlotId]s, whose own desktop id
  /// the held show then gets, and the old one is closed now and again once
  /// the lost show ends, so its answer never stays up or touches the newer
  /// alert. With every other slot still waiting for a lost show, the held
  /// show waits as before.
  Future<void> _inOrder(
    int id,
    Future<void> Function(int pluginId) call, {
    required bool show,
  }) async {
    final queue = _linuxQueues.putIfAbsent(id, () => _newQueue(id));
    queue.lastAsked?.complete();
    final overtaken = queue.lastAsked = Completer<void>();
    queue.wantShown = show;
    final before = queue.last;
    final released = Completer<void>();
    queue.last = released.future;
    void release() {
      if (!released.isCompleted) released.complete();
    }

    var late = false;
    try {
      await before;
      if (queue.inFlight case final earlier? when show) {
        final lost = Completer<void>();
        final ceiling = Timer(_linuxLostAfter, lost.complete);
        await Future.any([earlier.future, overtaken.future, lost.future]);
        ceiling.cancel();
        if (!overtaken.isCompleted && !earlier.isCompleted) {
          if (queue.freeSlot case final free?) {
            final old = queue.slot;
            queue
              ..retired[old] = earlier
              ..slot = free;
            unawaited(_close(linuxSlotId(id, old)));
          } else {
            await Future.any([earlier.future, overtaken.future]);
          }
        }
        if (overtaken.isCompleted) return;
      }
      final slot = queue.slot;
      final answered = show ? queue.inFlight = Completer<void>() : null;
      final deadline = Timer(_linuxDeadline, () {
        late = true;
        release();
      });
      try {
        await call(linuxSlotId(id, slot));
      } finally {
        deadline.cancel();
        if (answered != null) {
          if (identical(queue.inFlight, answered)) queue.inFlight = null;
          answered.complete();
          // A lost show: whatever it put up goes, then its slot is free.
          if (identical(queue.retired[slot], answered)) {
            await _close(linuxSlotId(id, slot));
            queue.retired.remove(slot);
          }
        }
      }
    } finally {
      release();
    }
    if (late && show && !queue.wantShown) {
      // The show went through: a failed close does not fail it.
      try {
        await _inOrder(
          id,
          show: false,
          (pluginId) => _linux!.cancel(id: pluginId),
        );
      } catch (e) {
        debugPrint('shellherd: cannot close a late notification: $e');
      }
    }
  }

  /// The queue of [id]. Its first call waits until the plugin ids of its
  /// other slots that an earlier run left are closed, or the deadline.
  _LinuxQueue _newQueue(int id) {
    final left = [
      for (var slot = 1; slot < _linuxSlots; slot++)
        if (_linuxLeftover.remove(linuxSlotId(id, slot))) linuxSlotId(id, slot),
    ];
    return _LinuxQueue(
      Future.wait(left.map(_close))
          .timeout(_linuxDeadline, onTimeout: () => []),
    );
  }

  /// Closes the notification of the Linux plugin id [pluginId]; a failure is
  /// only logged.
  Future<void> _close(int pluginId) async {
    try {
      await _linux!.cancel(id: pluginId);
    } catch (e) {
      debugPrint('shellherd: cannot close a notification: $e');
    }
  }

  /// Sets the plugin up in this isolate. [onTap] gets the taps on
  /// notifications while the app runs; only the main isolate gets them.
  /// [linuxDeadline] is how long one Linux call holds up the next of its id.
  /// [linuxLostAfter] is how long a Linux show waits for the desktop to
  /// answer an earlier show of its id: by default the 25 s that libdbus
  /// gives a method call, as the dbus package gives none.
  ///
  /// On Linux it throws when the desktop has no notification server, or
  /// one that does not answer within [linuxDeadline].
  static Future<LocalNotifier> init({
    void Function(PaneTarget target)? onTap,
    Duration linuxDeadline = const Duration(seconds: 5),
    Duration linuxLostAfter = const Duration(seconds: 25),
  }) async {
    final plugin = FlutterLocalNotificationsPlugin();
    final DidReceiveNotificationResponseCallback? onResponse = onTap == null
        ? null
        : (response) {
            if (PaneTarget.decode(response.payload) case final target?) {
              onTap(target);
            }
          };
    const linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open',
    );
    if (FlutterLocalNotificationsPlatform.instance
        case final LinuxFlutterLocalNotificationsPlugin linux) {
      // The plugin connects to the desktop only on its first call, and its
      // D-Bus client never connects again after a failed connect (dbus
      // 0.8.0 leaves the connect pending), which its set-up starts. So ask
      // the notification server first, and set the plugin up only once it
      // answers: a later try then starts clean. A subclass of the plugin,
      // as the tests' fake, answers for the server itself.
      if (linux.runtimeType == LinuxFlutterLocalNotificationsPlugin) {
        await _askNotificationServer(linuxDeadline);
      } else {
        await linux.getCapabilities().timeout(linuxDeadline);
      }
      await linux.initialize(
        settings: linuxSettings,
        onDidReceiveNotificationResponse: onResponse,
      );
      return LocalNotifier._(
        plugin,
        linux,
        linuxDeadline,
        linuxLostAfter,
        (await linux.getSystemIdMap()).keys.toSet(),
      );
    }
    await plugin.initialize(
      settings: const InitializationSettings(
        // Monochrome: Android shows a status bar icon as a white shape.
        android: AndroidInitializationSettings('ic_stat_shellherd'),
        linux: linuxSettings,
      ),
      onDidReceiveNotificationResponse: onResponse,
    );
    return LocalNotifier._(plugin, null, linuxDeadline, linuxLostAfter, {});
  }

  /// Asks the desktop's notification server for its capabilities, within
  /// [deadline], on a session bus connection of its own that it closes.
  static Future<void> _askNotificationServer(Duration deadline) async {
    final client = DBusClient.session();
    try {
      await DBusRemoteObject(
            client,
            name: 'org.freedesktop.Notifications',
            path: DBusObjectPath('/org/freedesktop/Notifications'),
          )
          .callMethod(
            'org.freedesktop.Notifications',
            'GetCapabilities',
            [],
            replySignature: DBusSignature('as'),
          )
          .timeout(deadline);
    } finally {
      await client.close();
    }
  }

  /// The pane of the notification that started the app, if one did. Only
  /// Android ([android]) starts the app from a notification; the Linux
  /// plugin has no launch details and throws [UnimplementedError] for them.
  Future<PaneTarget?> launchTarget({required bool android}) async {
    if (!android) return null;
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details == null || !details.didNotificationLaunchApp) return null;
    return PaneTarget.decode(details.notificationResponse?.payload);
  }

  @override
  Future<void> show(Host host, AgentAlert alert) {
    final text = alertText(host, alert);
    final id = notificationId(host.id, alert.paneId);
    final payload = PaneTarget(host.id, alert.paneId).encode();
    if (_linux case final linux?) {
      return _inOrder(
        id,
        show: true,
        (pluginId) => linux.show(
          id: pluginId,
          title: text.title,
          body: text.body,
          payload: payload,
          notificationDetails: agentNotificationDetails.linux,
        ),
      );
    }
    return _plugin.show(
      id: id,
      title: text.title,
      body: text.body,
      payload: payload,
      notificationDetails: agentNotificationDetails,
    );
  }

  @override
  Future<void> cancel(String hostId, String paneId) {
    final id = notificationId(hostId, paneId);
    if (_linux case final linux?) {
      return _inOrder(
        id,
        show: false,
        (pluginId) => linux.cancel(id: pluginId),
      );
    }
    return _plugin.cancel(id: id);
  }
}

/// How many Linux plugin ids (slots) one notification has: one in use,
/// the others for when a show counts as lost (see [LocalNotifier]).
const _linuxSlots = 4;

/// The Linux plugin id of [slot] of the notification [id], which is [id]
/// itself for slot 0. The same in every run, so that a run can close what
/// an earlier one left.
int linuxSlotId(int id, int slot) {
  if (slot == 0) return id;
  final pluginId = id ^ (slot << 28);
  return pluginId == reservedNotificationId ? pluginId ^ 2 : pluginId;
}

/// The Linux calls of one notification id.
class _LinuxQueue {
  _LinuxQueue(this.last);

  /// Ends when the last call asked has ended or passed its deadline.
  Future<void> last;

  /// The slot in use, see [linuxSlotId].
  int slot = 0;

  /// The slots left with a show that counted as lost, each with the
  /// completer of its show, which completes when it ends.
  final retired = <int, Completer<void>>{};

  /// A slot neither in use nor retired, or null.
  int? get freeSlot {
    for (var s = 0; s < _linuxSlots; s++) {
      if (s != slot && !retired.containsKey(s)) return s;
    }
    return null;
  }

  /// Completes when the show sent to the desktop has its answer; null when
  /// none waits for one.
  Completer<void>? inFlight;

  /// Completes when a call is asked after the last one.
  Completer<void>? lastAsked;

  /// Whether the last call asked was a show.
  bool wantShown = false;
}

/// How an agent alert shows.
const agentNotificationDetails = NotificationDetails(
  android: AndroidNotificationDetails(
    _channelId,
    'Agents',
    channelDescription: 'An agent needs you or is done.',
    importance: Importance.high,
    priority: Priority.high,
    category: AndroidNotificationCategory.status,
    // A secure lock screen shows that shellherd has a notification, and
    // hides its text (a title can hold code or file names) unless the
    // phone is set to show sensitive content there.
    visibility: NotificationVisibility.private,
  ),
  linux: LinuxNotificationDetails(
    category: LinuxNotificationCategory.imReceived,
  ),
);
