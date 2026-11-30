import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';

import '../support/fake_linux_notifications.dart';
import '../support/poll.dart';

void main() {
  test('the lock screen shows that an alert came; the phone decides on its text', () {
    expect(
      agentNotificationDetails.android!.visibility,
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

      test('shows and cancels alerts on the Linux plugin', () async {
        final notifier = await LocalNotifier.init();
        await notifier.show(host, alert);
        expect(linux.shown, [
          (
            id: id,
            title: 'claude needs you',
            body: 'box · repo',
            payload: const PaneTarget('h1', 'p2').encode(),
            details: agentNotificationDetails.linux,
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

        test('a show it never answers holds up shows until it counts as '
            'lost, not cancels', () async {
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

        // A duplicate alert is better than none.
        test('a newer show goes ahead of one it never answers once that '
            'counts as lost', () async {
          final notifier = await LocalNotifier.init(
            linuxDeadline: Duration.zero,
            linuxLostAfter: Duration.zero,
          );
          linux.showAnswer = Completer();
          unawaited(notifier.show(host, alert));
          final again = notifier.show(host, alert);
          await until(() => linux.shown.length == 2, 'the newer show');
          await again;
          expect(linux.visible, hasLength(1));
          await notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test(
          'a lost show answered late leaves the newer one in flight',
          () async {
            final notifier = await LocalNotifier.init(
              linuxDeadline: Duration.zero,
              linuxLostAfter: const Duration(milliseconds: 500),
            );
            final lost = linux.showAnswer = Completer();
            unawaited(notifier.show(host, alert));
            await pumpEventQueue();
            final newer = linux.showAnswer = Completer();
            unawaited(notifier.show(host, alert));
            await until(() => linux.shown.length == 2, 'the newer show');
            lost.complete();
            unawaited(notifier.show(host, alert));
            await pumpEventQueue();
            expect(linux.shown, hasLength(2), reason: 'held by the newer one');
            newer.complete();
            await until(() => linux.shown.length == 3, 'the third show');
          },
        );

        /// A show the desktop does not answer and a newer one that went
        /// ahead of it once it counted as lost, with their answers.
        Future<
          ({
            LocalNotifier notifier,
            Completer<void> lost,
            Future<void> lostShow,
            Completer<void> newer,
            Future<void> newerShow,
          })
        >
        overtaken() async {
          final notifier = await LocalNotifier.init(
            linuxDeadline: Duration.zero,
            linuxLostAfter: Duration.zero,
          );
          final lost = linux.showAnswer = Completer();
          final lostShow = notifier.show(host, alert);
          await pumpEventQueue();
          final newer = linux.showAnswer = Completer();
          final newerShow = notifier.show(host, alert);
          await until(() => linux.shown.length == 2, 'the newer show');
          return (
            notifier: notifier,
            lost: lost,
            lostShow: lostShow,
            newer: newer,
            newerShow: newerShow,
          );
        }

        test(
          'a lost show answered after a cancel does not come back',
          () async {
            final s = await overtaken();
            s.newer.complete();
            await s.newerShow;
            await s.notifier.cancel('h1', 'p2');
            expect(linux.visible, isEmpty);
            s.lost.complete();
            await s.lostShow;
            await pumpEventQueue();
            expect(linux.visible, isEmpty);
          },
        );

        test('a lost show answered after the newer one leaves one alert, '
            'which a cancel takes down', () async {
          final s = await overtaken();
          s.newer.complete();
          await s.newerShow;
          s.lost.complete();
          await s.lostShow;
          await pumpEventQueue();
          expect(linux.visible, hasLength(1));
          await s.notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test('a lost show answered before the newer one leaves one alert, '
            'which a cancel takes down', () async {
          final s = await overtaken();
          s.lost.complete();
          await s.lostShow;
          s.newer.complete();
          await s.newerShow;
          await pumpEventQueue();
          expect(linux.visible, hasLength(1));
          await s.notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test('a lost show answered after a cancel and a newer show leaves '
            'the newest up', () async {
          final s = await overtaken();
          s.newer.complete();
          await s.newerShow;
          await s.notifier.cancel('h1', 'p2');
          await s.notifier.show(host, alert);
          expect(linux.visible, hasLength(1));
          s.lost.complete();
          await s.lostShow;
          await pumpEventQueue();
          expect(linux.visible, hasLength(1));
          expect(linux.tracked, hasLength(1));
          await s.notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test('the alert a lost show was to replace goes when a newer show '
            'goes ahead', () async {
          final notifier = await LocalNotifier.init(
            linuxDeadline: Duration.zero,
            linuxLostAfter: Duration.zero,
          );
          await notifier.show(host, alert);
          linux.showAnswer = Completer();
          unawaited(notifier.show(host, alert));
          await pumpEventQueue();
          await notifier.show(host, alert);
          await pumpEventQueue();
          expect(linux.visible, hasLength(1));
          await notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        // A run can end while a slot other than the first is in use.
        test('closes what an earlier run left in another slot', () async {
          await linux.show(id: linuxSlotId(id, 2), title: 'old');
          final notifier = await init();
          await notifier.cancel('h1', 'p2');
          expect(linux.visible, isEmpty);
        });

        test('a close of what an earlier run left that the desktop never '
            'answers holds up the pane only until the deadline', () async {
          await linux.show(id: linuxSlotId(id, 2), title: 'old');
          final notifier = await init();
          linux.cancelAnswer = Completer();
          await notifier.show(host, alert);
          expect(linux.shown, hasLength(2));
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
