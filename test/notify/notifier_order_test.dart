/// Random orders of shows, cancels and desktop answers for one notification
/// on Linux, against what must hold whatever the order (the class of
/// 895d60f, 7f673d1, 5d2864a and c9be046): the plugin never keeps two
/// notifications up for one id; once everything is answered, nothing is up
/// after a last cancel, a last show that the desktop answers is up, in
/// whatever order it answered, and every call has ended. Past its deadline
/// a call no longer holds up the next (`LocalNotifier._inOrder`), so a
/// newer show can go up while the close of the old one is still on its way
/// (#39), which must not take the newer one down.
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';

void main() {
  final host = Host(
    id: 'h1',
    label: 'box',
    address: 'box',
    user: 'me',
    keyId: 'k1',
  );
  const alert = AgentAlert(
    paneId: 'p1',
    status: AgentStatus.blocked,
    agent: 'claude',
    where: 'repo',
  );
  final id = notificationId('h1', 'p1');

  for (final late in [false, true]) {
    test(
      late
          ? 'a desktop past every deadline: 500 random orders'
          : 'a desktop within the deadline: 500 random orders',
      () async {
        for (var seed = 0; seed < 500; seed++) {
          final random = Random(seed);
          // Half the runs answer every call; the others also fail shows and,
          // past the deadline, leave some unanswered for good.
          final reliable = random.nextBool();
          // Past the deadline, half the runs answer in any order.
          final inOrder = !late || random.nextBool();
          final desktop = _Desktop(
            random,
            reliable: reliable,
            late: late,
            inOrder: inOrder,
          );
          FlutterLocalNotificationsPlatform.instance = desktop;
          final notifier = await LocalNotifier.init(
            linuxDeadline: late ? Duration.zero : const Duration(seconds: 30),
          );
          final script = <String>[];
          String why() =>
              'seed $seed (${reliable ? 'reliable' : 'unreliable'}, '
              '${inOrder ? 'in order' : 'any order'}): '
              '${script.join(' ')}; desktop calls: ${desktop.log.join(' ')}';
          var asked = 0, ended = 0;
          String? last;
          void call(String name, Future<void> future) {
            script.add(name);
            last = name;
            asked++;
            unawaited(future.then((_) => ended++, onError: (_) => ended++));
          }

          for (var steps = 2 + random.nextInt(15); steps > 0; steps--) {
            switch (random.nextInt(4)) {
              case 0:
                call('show', notifier.show(host, alert));
              case 1:
                call('cancel', notifier.cancel('h1', 'p1'));
              case 2:
                script.add('answer');
                desktop.answerOne();
              default:
                script.add('wait');
                await pumpEventQueue();
            }
            // Past the deadline a newer show can go up before the desktop
            // has answered the close of the old one.
            expect(
              (late ? desktop.tracked : desktop.visible).length,
              lessThanOrEqualTo(1),
              reason: why(),
            );
          }
          // The desktop answers everything it ever will.
          for (var i = 0; i < 100; i++) {
            await pumpEventQueue();
            if (!desktop.answerOne()) break;
          }
          await pumpEventQueue();

          expect(desktop.visible.length, lessThanOrEqualTo(1), reason: why());
          if (last == 'cancel') expect(desktop.visible, isEmpty, reason: why());
          if (reliable) {
            if (last == 'show') {
              expect(desktop.visible, [id], reason: why());
            }
            expect(ended, asked, reason: 'calls left hanging: ${why()}');
          }
        }
      },
    );
  }
}

/// The Linux plugin against a desktop that answers when told to, in the
/// order of the calls or in any order. Like the real plugin, it keeps one desktop id per notification and
/// learns it only from the answer to a show, which replaces the notification
/// of the desktop id it had when it was called; a cancel forgets the
/// desktop id at once and closes it when answered.
class _Desktop extends LinuxFlutterLocalNotificationsPlugin {
  _Desktop(
    this._random, {
    required this.reliable,
    required this.late,
    required this.inOrder,
  });

  final Random _random;
  final bool reliable;

  /// Whether calls can stay unanswered for good (past every deadline).
  final bool late;

  /// Whether the oldest call waiting is answered first.
  final bool inOrder;

  final _pending = <({Completer<void> answer, bool never})>[];
  final _desktop = <int, int>{};
  final _desktopIds = <int, int>{};

  /// Desktop ids a cancel has forgotten and asked the desktop to close.
  final _closing = <int>{};
  var _nextDesktopId = 1;
  final log = <String>[];

  /// The ids of the notifications on the desktop, one per notification.
  List<int> get visible => _desktop.values.toList();

  /// The ids of the notifications on the desktop that no close is on its
  /// way to.
  List<int> get tracked => [
    for (final MapEntry(:key, :value) in _desktop.entries)
      if (!_closing.contains(key)) value,
  ];

  @override
  Future<bool?> initialize({
    required LinuxInitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
  }) async => true;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    LinuxNotificationDetails? notificationDetails,
    String? payload,
  }) async {
    final replaces = _desktopIds[id];
    final kind = reliable ? 0 : _random.nextInt(late ? 3 : 2);
    log.add(['show', 'show-fails', 'show-unanswered'][kind]);
    final answer = Completer<void>();
    _pending.add((answer: answer, never: kind == 2));
    await answer.future;
    if (kind == 1) throw StateError('no notification server');
    final desktopId = replaces ?? _nextDesktopId++;
    _desktop[desktopId] = id;
    _desktopIds[id] = desktopId;
  }

  @override
  Future<void> cancel({required int id}) async {
    final desktopId = _desktopIds.remove(id);
    if (desktopId != null) _closing.add(desktopId);
    log.add('cancel');
    final answer = Completer<void>();
    _pending.add((answer: answer, never: false));
    await answer.future;
    if (desktopId != null) {
      _desktop.remove(desktopId);
      _closing.remove(desktopId);
    }
  }

  /// Answers the oldest call still waiting, or any one of them unless
  /// [inOrder]; false when none waits.
  bool answerOne() {
    if (_pending.isEmpty) return false;
    final call = _pending.removeAt(
      inOrder ? 0 : _random.nextInt(_pending.length),
    );
    if (!call.never) call.answer.complete();
    return true;
  }
}
