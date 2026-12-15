import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// A call of the Linux plugin that waits for the desktop's answer.
enum LinuxCall { show, cancel }

/// The Linux plugin of flutter_local_notifications against a desktop that
/// answers each call when [answer] completes, recording what it is asked
/// to do.
///
/// Like the real plugin (8.0.2), it keeps one desktop id per notification
/// and learns it only from the answer to a show, which replaces the
/// notification of the desktop id it had when it was called. A cancel
/// forgets the desktop id at once and closes that notification when
/// answered, so a later show gets a new desktop id and a late close never
/// takes it down. A cancel with no desktop id asks the desktop nothing.
class FakeLinuxNotifications extends LinuxFlutterLocalNotificationsPlugin {
  /// With [showAnswer], the next show waits for it; with [cancelAnswer],
  /// the next cancel.
  Completer<void>? showAnswer;
  Completer<void>? cancelAnswer;

  /// How the desktop answers getCapabilities: at once by default. A
  /// desktop with no notification server fails it.
  Future<void> Function() answerCapabilities = () async {};

  /// Whether the desktop reads markup in a body, as GNOME's does.
  var bodyMarkup = false;

  LinuxInitializationSettings? settings;
  DidReceiveNotificationResponseCallback? onResponse;
  final shown =
      <
        ({
          int id,
          String? title,
          String? body,
          String? payload,
          LinuxNotificationDetails? details,
        })
      >[];

  /// The ids of the cancels the desktop answered.
  final cancelled = <int>[];

  /// The ids of every cancel asked, also of those that had no desktop id
  /// and so asked the desktop nothing.
  final cancelAsked = <int>[];

  /// The notifications on the desktop: their ids by desktop id.
  final _desktop = <int, int>{};
  final _desktopIds = <int, int>{};

  /// Desktop ids a cancel has forgotten and asked the desktop to close.
  final _closing = <int>{};
  var _nextDesktopId = 1;

  /// The ids of the notifications on the desktop, one per notification.
  List<int> get visible => _desktop.values.toList();

  /// The desktop ids of the notifications on the desktop.
  List<int> get desktopIds => _desktop.keys.toList();

  /// The ids of the notifications on the desktop that no close is on its
  /// way to.
  List<int> get tracked => [
    for (final MapEntry(:key, :value) in _desktop.entries)
      if (!_closing.contains(key)) value,
  ];

  /// Completes when the desktop answers [call]; throws when the call
  /// fails. By default it waits for [showAnswer] or [cancelAnswer].
  Future<void> answer(LinuxCall call) async {
    final Completer<void>? next;
    switch (call) {
      case LinuxCall.show:
        next = showAnswer;
        showAnswer = null;
      case LinuxCall.cancel:
        next = cancelAnswer;
        cancelAnswer = null;
    }
    await next?.future;
  }

  @override
  Future<bool?> initialize({
    required LinuxInitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
  }) async {
    this.settings = settings;
    onResponse = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<LinuxServerCapabilities> getCapabilities() async {
    await answerCapabilities();
    return LinuxServerCapabilities(
      otherCapabilities: {},
      body: true,
      bodyHyperlinks: false,
      bodyImages: false,
      bodyMarkup: bodyMarkup,
      iconMulti: false,
      iconStatic: false,
      persistence: false,
      sound: false,
      actions: true,
      actionIcons: false,
    );
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    LinuxNotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown.add((
      id: id,
      title: title,
      body: body,
      payload: payload,
      details: notificationDetails,
    ));
    final replaces = _desktopIds[id];
    await answer(LinuxCall.show);
    final desktopId = replaces ?? _nextDesktopId++;
    _desktop[desktopId] = id;
    _desktopIds[id] = desktopId;
  }

  @override
  Future<void> cancel({required int id}) async {
    cancelAsked.add(id);
    final desktopId = _desktopIds.remove(id);
    if (desktopId == null) return;
    _closing.add(desktopId);
    await answer(LinuxCall.cancel);
    cancelled.add(id);
    _desktop.remove(desktopId);
    _closing.remove(desktopId);
  }
}
