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

  /// Takes back the alerts of [hostId] that the system still shows, such
  /// as those a run of the app before this one left up, except those of
  /// the panes [keep] returns once the system has listed them; when [keep]
  /// returns null then, it takes back none. Does nothing where the system
  /// cannot list them, as on Linux.
  Future<void> cancelStale(
    String hostId, {
    required Set<String>? Function() keep,
  });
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
  title: switch ((alert.status, alert.kind)) {
    (AgentStatus.blocked, BlockedKind.permission) =>
      '${alert.agent} asks for permission',
    (AgentStatus.blocked, BlockedKind.question) =>
      '${alert.agent} has a question',
    (AgentStatus.blocked, BlockedKind.auth) =>
      '${alert.agent} needs you to sign in',
    (AgentStatus.blocked, null) => '${alert.agent} needs you',
    _ => '${alert.agent} is done',
  },
  // Where first: a long message is what gets cut.
  body: [
    host.label,
    if (alert.where.isNotEmpty) alert.where,
    if (alert.message?.trim() case final m? when m.isNotEmpty)
      m.length > maxAlertMessage
          ? '${m.substring(0, maxAlertMessage - 1)}…'
          : m,
  ].join(' · '),
);

/// The most of an agent's message a notification shows.
const maxAlertMessage = 200;

/// [text] for a body that the desktop reads as markup (the Desktop
/// Notifications Specification's subset of XML): its own text.
String escapeMarkup(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

const _channelId = 'agents';

/// [Notifier] on the system notifications: Android, or the desktop
/// notification server on Linux.
class LocalNotifier implements Notifier {
  LocalNotifier._(
    this._plugin,
    this._linux,
    this._linuxDeadline,
    this._linuxMarkup,
  );

  final FlutterLocalNotificationsPlugin _plugin;

  /// Whether the Linux desktop reads markup in a body (`body-markup`).
  final bool _linuxMarkup;

  /// The Linux plugin, when it is the one this host registered. It is called
  /// directly: [_plugin] picks a platform by `defaultTargetPlatform`, so in a
  /// Linux debug build that emulates Android it would send every call to the
  /// Android plugin, which is not there, and drop it.
  final LinuxFlutterLocalNotificationsPlugin? _linux;

  /// How long one Linux call holds up the next calls of its id.
  final Duration _linuxDeadline;

  /// The Linux calls of each notification id still asked, running or past
  /// their deadline.
  final _linuxQueues = <int, _LinuxQueue>{};

  /// Runs [call], a show if [show], once the earlier Linux calls of [id]
  /// have ended or passed their deadline; a failure still reaches the
  /// caller of its own call.
  ///
  /// The Linux plugin learns a notification's id only when the desktop has
  /// answered its show, so a cancel that overtook the show would find
  /// nothing and leave the alert up: the calls of one id run in order. A
  /// desktop that never answers would then hold up the pane for good, so
  /// each call holds up the next only until its deadline; a show answered
  /// after it is closed again if the last thing asked of its id was a
  /// cancel, which may have run first.
  ///
  /// A show never starts while an earlier show waits for its answer: the
  /// plugin keeps one desktop id per notification, so with two in flight
  /// one alert could not be closed. Only the last call asked of an id runs,
  /// so a show held that way gives way to any later call.
  Future<void> _inOrder(
    int id,
    Future<void> Function() call, {
    required bool show,
  }) async {
    final queue = _linuxQueues.putIfAbsent(id, _LinuxQueue.new);
    queue.lastAsked?.complete();
    final overtaken = queue.lastAsked = Completer<void>();
    queue
      ..wantShown = show
      ..asked += 1;
    final before = queue.last;
    final released = Completer<void>();
    queue.last = released.future;
    void release() {
      if (released.isCompleted) return;
      released.complete();
      queue.asked--;
    }

    var late = false;
    try {
      await before;
      if (queue.inFlight case final earlier? when show) {
        await Future.any([earlier.future, overtaken.future]);
        if (overtaken.isCompleted) return;
      }
      final answered = show ? queue.inFlight = Completer<void>() : null;
      final deadline = Timer(_linuxDeadline, () {
        late = true;
        release();
      });
      try {
        await call();
      } finally {
        deadline.cancel();
        if (answered != null) {
          queue.inFlight = null;
          answered.complete();
        }
      }
    } finally {
      release();
      // A call that ended late may find its queue removed and the id given
      // a newer queue, which is not its to remove.
      if (queue.asked == 0 &&
          queue.inFlight == null &&
          identical(_linuxQueues[id], queue)) {
        _linuxQueues.remove(id);
      }
    }
    if (late && show && !queue.wantShown) {
      // The show went through: a failed close does not fail it.
      try {
        await _inOrder(id, show: false, () => _linux!.cancel(id: id));
      } catch (e) {
        debugPrint('shellherd: cannot close a late notification: $e');
      }
    }
  }

  /// Sets the plugin up in this isolate. [onTap] gets the taps on
  /// notifications while the app runs; only the main isolate gets them.
  /// [linuxDeadline] is how long one Linux call holds up the next of its id.
  ///
  /// On Linux it throws when the desktop has no notification server, or
  /// one that does not answer within [linuxDeadline].
  static Future<LocalNotifier> init({
    void Function(PaneTarget target)? onTap,
    Duration linuxDeadline = const Duration(seconds: 5),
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
      final markup = linux.runtimeType == LinuxFlutterLocalNotificationsPlugin
          ? await _askNotificationServer(linuxDeadline)
          : (await linux.getCapabilities().timeout(linuxDeadline)).bodyMarkup;
      await linux.initialize(
        settings: linuxSettings,
        onDidReceiveNotificationResponse: onResponse,
      );
      return LocalNotifier._(plugin, linux, linuxDeadline, markup);
    }
    await plugin.initialize(
      settings: const InitializationSettings(
        // Monochrome: Android shows a status bar icon as a white shape.
        android: AndroidInitializationSettings('ic_stat_shellherd'),
        linux: linuxSettings,
      ),
      onDidReceiveNotificationResponse: onResponse,
    );
    return LocalNotifier._(plugin, null, linuxDeadline, false);
  }

  /// Asks the desktop's notification server for its capabilities, within
  /// [deadline], on a session bus connection of its own that it closes;
  /// true when it reads markup in a body.
  static Future<bool> _askNotificationServer(Duration deadline) async {
    final client = DBusClient.session();
    try {
      final reply =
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
      return reply.values.single.asStringArray().contains('body-markup');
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
        () => linux.show(
          id: id,
          title: text.title,
          // Agent and place names are the server's: as text, not markup.
          body: _linuxMarkup ? escapeMarkup(text.body) : text.body,
          payload: payload,
          notificationDetails: agentNotificationDetails(host.id).linux,
        ),
      );
    }
    return _plugin.show(
      id: id,
      title: text.title,
      body: text.body,
      payload: payload,
      notificationDetails: agentNotificationDetails(
        host.id,
        update: alert.update,
      ),
    );
  }

  @override
  Future<void> cancel(String hostId, String paneId) {
    final id = notificationId(hostId, paneId);
    if (_linux case final linux?) {
      return _inOrder(id, show: false, () => linux.cancel(id: id));
    }
    // One shown before alerts had a tag has none.
    return Future.wait([
      _plugin.cancel(id: id, tag: hostId),
      _plugin.cancel(id: id),
    ]);
  }

  @override
  Future<void> cancelStale(
    String hostId, {
    required Set<String>? Function() keep,
  }) async {
    // The Linux plugin cannot list the notifications.
    if (_linux != null) return;
    final up = await _plugin.getActiveNotifications();
    // Only now: an alert shown while the list was on its way is in keep.
    final panes = keep();
    if (panes == null) return;
    final kept = {for (final paneId in panes) notificationId(hostId, paneId)};
    await Future.wait([
      for (final notification in up)
        if (notification.id case final id?
            when notification.tag == hostId && !kept.contains(id))
          _plugin.cancel(id: id, tag: hostId),
    ]);
  }
}

/// The Linux calls of one notification id.
class _LinuxQueue {
  /// Ends when the last call asked has ended or passed its deadline.
  Future<void> last = Future.value();

  /// Completes when the show sent to the desktop has its answer; null when
  /// none waits for one.
  Completer<void>? inFlight;

  /// Completes when a call is asked after the last one.
  Completer<void>? lastAsked;

  /// Whether the last call asked was a show.
  bool wantShown = false;

  /// The calls asked that have neither ended, given way nor passed their
  /// deadline.
  int asked = 0;
}

/// How an alert of an agent on host [hostId] shows. On Android its tag is
/// the host id: the system lists a notification with its id and tag, not
/// its payload, so a later run can tell which alerts are the host's.
/// An [update] of an alert that is up changes its text only: no sound or
/// pop-up again.
NotificationDetails agentNotificationDetails(
  String hostId, {
  bool update = false,
}) => NotificationDetails(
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
    tag: hostId,
    onlyAlertOnce: update,
  ),
  linux: const LinuxNotificationDetails(
    category: LinuxNotificationCategory.imReceived,
  ),
);
