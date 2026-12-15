import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';

import '../support/fake_linux_notifications.dart';

void main() {
  test('the lock screen shows that an alert came; the phone decides on its text', () {
    expect(
      agentNotificationDetails('h1').android!.visibility,
      NotificationVisibility.private,
    );
  });

  // The plugin's own facade picks a platform by defaultTargetPlatform: in a
  // Linux debug build that emulates Android it would drop every call.
  for (final emulated in [TargetPlatform.linux, TargetPlatform.android]) {
    group('on Linux, with ${emulated.name} as the target platform', () {
      late FakeLinuxNotifications linux;
      final taps = <PaneTarget>[];
      final host = Host(
        id: 'h1',
        label: 'box',
        address: 'box',
        user: 'me',
        keyId: 'k1',
      );
      const alert = AgentAlert(
        paneId: 'p2',
        status: AgentStatus.blocked,
        agent: 'claude',
        where: 'repo',
      );
      final id = notificationId('h1', 'p2');

      setUp(() {
        debugDefaultTargetPlatformOverride = emulated;
        FlutterLocalNotificationsPlatform.instance = linux = FakeLinuxNotifications();
        taps.clear();
      });
      tearDown(() => debugDefaultTargetPlatformOverride = null);

      test('sets the Linux plugin up and passes on taps', () async {
        await LocalNotifier.init(onTap: taps.add);
        expect(linux.settings?.defaultActionName, 'Open');
        linux.onResponse!(
          NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            payload: const PaneTarget('h1', 'p2').encode(),
          ),
        );
        expect(taps, [const PaneTarget('h1', 'p2')]);
      });

      // The plugin's D-Bus client never connects again after a failed
      // connect, so a set-up that fails must not have set it up.
      test('a failed set-up leaves the plugin to a later one', () async {
        linux.answerCapabilities = () async =>
            throw StateError('no notification server');
        await expectLater(LocalNotifier.init(), throwsStateError);
        expect(linux.settings, isNull);
        linux.answerCapabilities = () async {};
        await LocalNotifier.init();
        expect(linux.settings?.defaultActionName, 'Open');
      });

      // The plugin connects to the desktop only on its first call.
      test('a desktop with no notification server fails the set-up', () async {
        linux.answerCapabilities = () async =>
            throw StateError('no notification server');
        await expectLater(LocalNotifier.init(), throwsStateError);
      });

      test(
        'a notification server that does not answer fails the set-up',
        () async {
          linux.answerCapabilities = () => Completer<void>().future;
          await expectLater(
            LocalNotifier.init(linuxDeadline: const Duration(milliseconds: 10)),
            throwsA(isA<TimeoutException>()),
          );
        },
      );

      test('a desktop that reads markup gets the body as text; one that '
          'does not, as it is', () async {
        const tagged = AgentAlert(
          paneId: 'p2',
          status: AgentStatus.blocked,
          agent: 'claude',
          where: 'a<b>',
          message: '<a href="https://x">Sign in</a> & go',
        );
        for (final markup in [true, false]) {
          FlutterLocalNotificationsPlatform.instance = linux =
              FakeLinuxNotifications()..bodyMarkup = markup;
          final notifier = await LocalNotifier.init();
          await notifier.show(host, tagged);
          expect(
            linux.shown.single.body,
            markup
                ? 'box · a&lt;b&gt; · &lt;a href="https://x"&gt;Sign in&lt;/a&gt; &amp; go'
                : 'box · a<b> · <a href="https://x">Sign in</a> & go',
          );
        }
      });

      test('shows and cancels alerts on the Linux plugin', () async {
        final notifier = await LocalNotifier.init();
        await notifier.show(host, alert);
        expect(linux.shown, [
          (
            id: id,
            title: 'claude needs you',
            body: 'box · repo',
            payload: const PaneTarget('h1', 'p2').encode(),
            details: agentNotificationDetails('h1').linux,
          ),
        ]);
        await notifier.cancel('h1', 'p2');
        expect(linux.cancelled, [id]);
      });

      // The plugin learns the id only when the desktop answers the show.
      test('a cancel waits for the show of its alert', () async {
        final notifier = await LocalNotifier.init();
        final answer = linux.showAnswer = Completer();
        final showing = notifier.show(host, alert);
        final cancelling = notifier.cancel('h1', 'p2');
        await pumpEventQueue();
        expect(linux.cancelled, isEmpty);
        answer.complete();
        await Future.wait([showing, cancelling]);
        expect(linux.cancelled, [id]);
        expect(linux.visible, isEmpty);
      });

      test('a failed show fails, and the cancel still runs', () async {
        final notifier = await LocalNotifier.init();
        final answer = linux.showAnswer = Completer();
        final showing = notifier.show(host, alert);
        final cancelling = notifier.cancel('h1', 'p2');
        answer.completeError(StateError('no notification server'));
        await expectLater(showing, throwsStateError);
        await cancelling;
        expect(linux.cancelAsked, [id]);
      });

      group('with the desktop late', () {
        Future<LocalNotifier> init() =>
            LocalNotifier.init(linuxDeadline: Duration.zero);

        test('a show it never answers holds up shows, not cancels', () async {
          final notifier = await init();
          linux.showAnswer = Completer();
          unawaited(notifier.show(host, alert));
          await notifier.cancel('h1', 'p2');
          expect(linux.cancelAsked, [id]);
          unawaited(notifier.show(host, alert));
          await pumpEventQueue();
          expect(linux.shown, hasLength(1));
          await notifier.cancel('h1', 'p2');
          expect(linux.cancelAsked, [id, id]);
          expect(linux.shown, hasLength(1));
        });

        // The plugin keeps one desktop id per notification.
        test('a show waits for an unanswered one: one alert', () async {
          final notifier = await init();
          final answer = linux.showAnswer = Completer();
          final first = notifier.show(host, alert);
          final second = notifier.show(host, alert);
          await pumpEventQueue();
          expect(linux.shown, hasLength(1));
          answer.complete();
          await Future.wait([first, second]);
          expect(linux.visible, [id]);
          await notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test('a show it answers after a cancel ran is closed again', () async {
          final notifier = await init();
          final answer = linux.showAnswer = Completer();
          final showing = notifier.show(host, alert);
          await notifier.cancel('h1', 'p2');
          expect(linux.cancelAsked, [id]);
          answer.complete();
          await showing;
          expect(linux.cancelAsked, [id, id]);
          expect(linux.cancelled, [id]);
          expect(linux.visible, isEmpty);
        });

        test('a show it answers late stays when a show came last', () async {
          final notifier = await init();
          final answer = linux.showAnswer = Completer();
          final showing = notifier.show(host, alert);
          await notifier.cancel('h1', 'p2');
          final again = notifier.show(host, alert);
          answer.complete();
          await Future.wait([showing, again]);
          expect(linux.cancelAsked, [id]);
          expect(linux.visible, [id]);
        });

        test('a failed close of a show it answered late does not fail the '
            'show', () async {
          final notifier = await init();
          final answer = linux.showAnswer = Completer();
          final showing = notifier.show(host, alert);
          await notifier.cancel('h1', 'p2');
          final close = linux.cancelAnswer = Completer();
          answer.complete();
          await pumpEventQueue();
          expect(linux.cancelAsked, [id, id]);
          close.completeError(StateError('no notification server'));
          await showing;
        });

        test('a show that fails late is not closed again', () async {
          final notifier = await init();
          final answer = linux.showAnswer = Completer();
          final showing = notifier.show(host, alert);
          await notifier.cancel('h1', 'p2');
          answer.completeError(StateError('no notification server'));
          await expectLater(showing, throwsStateError);
          expect(linux.cancelAsked, [id]);
        });

        // The late cancel's cleanup must not drop the queue of a later show.
        test('a cancel answered late leaves a newer show in order', () async {
          final notifier = await init();
          // Only a cancel with a desktop id to close asks the desktop.
          await notifier.show(host, alert);
          final cancelAnswer = linux.cancelAnswer = Completer();
          final cancelling = notifier.cancel('h1', 'p2');
          await notifier.cancel('h1', 'p2');
          final answer = linux.showAnswer = Completer();
          final showing = notifier.show(host, alert);
          await pumpEventQueue();
          cancelAnswer.complete();
          await cancelling;
          await notifier.cancel('h1', 'p2');
          answer.complete();
          await showing;
          expect(linux.visible, isEmpty);
        });

        // The plugin forgets the desktop id as the cancel starts, so a newer
        // show makes a new alert, which the late close leaves up (#39).
        test('a cancel answered late leaves a newer alert up', () async {
          final notifier = await init();
          await notifier.show(host, alert);
          final old = linux.desktopIds.single;
          final cancelAnswer = linux.cancelAnswer = Completer();
          final cancelling = notifier.cancel('h1', 'p2');
          await notifier.show(host, alert);
          expect(linux.visible, [id, id]);
          final newer = linux.desktopIds.singleWhere((d) => d != old);
          cancelAnswer.complete();
          await cancelling;
          expect(linux.cancelled, [id]);
          expect(linux.desktopIds, [newer]);
          await notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });
      });

      test('the alert of another pane does not wait', () async {
        final notifier = await LocalNotifier.init();
        final answer = linux.showAnswer = Completer();
        final showing = notifier.show(host, alert);
        await notifier.cancel('h1', 'p3');
        expect(linux.cancelAsked, [notificationId('h1', 'p3')]);
        answer.complete();
        await showing;
        expect(linux.visible, [id]);
      });
    });
  }

  group('on Android', () {
    late _AndroidRecorder android;
    final host = Host(
      id: 'h1',
      label: 'box',
      address: 'box',
      user: 'me',
      keyId: 'k1',
    );
    const alert = AgentAlert(
      paneId: 'p2',
      status: AgentStatus.blocked,
      agent: 'claude',
      where: 'repo',
    );

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      FlutterLocalNotificationsPlatform.instance = android = _AndroidRecorder();
    });
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('tags an alert with its host, and its cancel takes back the alert '
        'with or without the tag', () async {
      final notifier = await LocalNotifier.init();
      await notifier.show(host, alert);
      final id = notificationId('h1', 'p2');
      expect(android.shown, [(id, 'h1')]);
      await notifier.cancel('h1', 'p2');
      expect(
        android.cancelled,
        unorderedEquals([(id, 'h1'), (id, null)]),
        reason: 'one an earlier version showed has no tag',
      );
    });

    test('an update of an alert that is up does not alert again', () async {
      final notifier = await LocalNotifier.init();
      await notifier.show(host, alert);
      await notifier.show(host, alert.asUpdate());
      expect(android.onlyAlertOnce, [false, true]);
    });

    test('takes back the alerts of the host that the system still shows, '
        'but those to keep', () async {
      final notifier = await LocalNotifier.init();
      android.active = [
        ActiveNotification(id: notificationId('h1', 'p1'), tag: 'h1'),
        ActiveNotification(id: notificationId('h1', 'p2'), tag: 'h1'),
        ActiveNotification(id: notificationId('h2', 'p1'), tag: 'h2'),
        ActiveNotification(id: notificationId('h1', 'p3')),
        const ActiveNotification(id: reservedNotificationId),
      ];
      await notifier.cancelStale('h1', keep: () => {'p2'});
      expect(android.cancelled, [(notificationId('h1', 'p1'), 'h1')]);
    });

    test('asks which panes to keep only once it has the list', () async {
      final notifier = await LocalNotifier.init();
      android
        ..active = [
          ActiveNotification(id: notificationId('h1', 'p1'), tag: 'h1'),
        ]
        ..listed = Completer<void>();
      var keep = <String>{};
      final cancelling = notifier.cancelStale('h1', keep: () => keep);
      keep = {'p1'};
      android.listed!.complete();
      await cancelling;
      expect(android.cancelled, isEmpty);
    });

    test('takes nothing back when keep says none may go', () async {
      final notifier = await LocalNotifier.init();
      android.active = [
        ActiveNotification(id: notificationId('h1', 'p1'), tag: 'h1'),
      ];
      await notifier.cancelStale('h1', keep: () => null);
      expect(android.cancelled, isEmpty);
    });

    test(
      'a system that cannot list its notifications takes nothing back',
      () async {
        final notifier = await LocalNotifier.init();
        android.listError = PlatformException(code: 'unsupported');
        await expectLater(
          notifier.cancelStale('h1', keep: () => {}),
          throwsA(isA<PlatformException>()),
        );
        expect(android.cancelled, isEmpty);
      },
    );
  });

  test('takes nothing back on Linux, whose plugin cannot list the '
      'notifications', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final linux = FlutterLocalNotificationsPlatform.instance =
        FakeLinuxNotifications();
    final notifier = await LocalNotifier.init();
    await notifier.cancelStale('h1', keep: () => {});
    expect(linux.cancelAsked, isEmpty);
  });

  group('launchTarget', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('is null on Linux, whose plugin has no launch details', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      FlutterLocalNotificationsPlatform.instance = _NoLaunchDetails();
      final notifier = await LocalNotifier.init();
      expect(await notifier.launchTarget(android: false), isNull);
    });

    test('is null off Android, even if a debug build emulates Android', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      FlutterLocalNotificationsPlatform.instance = _AndroidLaunch(
        _launched(const PaneTarget('h1', 'p2').encode()),
      );
      final notifier = await LocalNotifier.init();
      expect(await notifier.launchTarget(android: false), isNull);
    });

    for (final (what, details, want) in [
      ('the pane of the tapped notification', _launched(const PaneTarget('h1', 'p2').encode()), const PaneTarget('h1', 'p2')),
      ('null when no notification started the app', const NotificationAppLaunchDetails(false), null),
      ('null for a payload that is not a pane', _launched('not json'), null),
      ('null with no launch details', null, null),
    ]) {
      test('is $what on Android', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        FlutterLocalNotificationsPlatform.instance = _AndroidLaunch(details);
        final notifier = await LocalNotifier.init();
        expect(await notifier.launchTarget(android: true), want);
      });
    }
  });
}

NotificationAppLaunchDetails _launched(String payload) =>
    NotificationAppLaunchDetails(
      true,
      notificationResponse: NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: payload,
      ),
    );

/// A platform with the interface's defaults, as the Linux plugin has for
/// launch details: they throw [UnimplementedError].
class _NoLaunchDetails extends FlutterLocalNotificationsPlatform {}

/// The Android plugin, with no Android under it: it keeps the shows and
/// cancels, and lists [active] as the notifications up.
class _AndroidRecorder extends AndroidFlutterLocalNotificationsPlugin {
  final shown = <(int, String?)>[];
  final cancelled = <(int, String?)>[];
  var active = <ActiveNotification>[];

  /// When set, the list comes once it completes.
  Completer<void>? listed;
  Object? listError;

  @override
  Future<bool> initialize({
    required AndroidInitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    AndroidNotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown.add((id, notificationDetails?.tag));
    onlyAlertOnce.add(notificationDetails?.onlyAlertOnce);
  }

  /// Of each show: whether it alerts only when not up yet.
  final onlyAlertOnce = <bool?>[];

  @override
  Future<void> cancel({required int id, String? tag}) async =>
      cancelled.add((id, tag));

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async {
    await listed?.future;
    if (listError case final e?) throw e;
    return active;
  }
}

class _AndroidLaunch extends AndroidFlutterLocalNotificationsPlugin {
  _AndroidLaunch(this._details);

  final NotificationAppLaunchDetails? _details;

  @override
  Future<bool> initialize({
    required AndroidInitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

  @override
  Future<NotificationAppLaunchDetails?> getNotificationAppLaunchDetails() async =>
      _details;
}