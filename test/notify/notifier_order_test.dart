/// Random orders of shows, cancels and desktop answers for one notification
/// on Linux, against what must hold whatever the order (the class of
/// 895d60f, 7f673d1, 5d2864a and c9be046): the plugin never keeps two
/// notifications up for one id; once everything is answered, nothing is up
/// after a last cancel, a last show that the desktop answers is up, in
/// whatever order it answered, and every call has ended. Past its deadline
/// a call no longer holds up the next (`LocalNotifier._inOrder`), so a
/// newer show can go up while the close of the old one is still on its way
/// (#39), which must not take the newer one down.
///
/// A show that waits for an earlier one past the time it counts as lost
/// goes ahead, so two alerts can stay up: then only a last answered show
/// being up, and every call ending, still hold.
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/notify/agent_watcher.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';

import '../support/fake_linux_notifications.dart';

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

  for (final (late, lost) in [(false, false), (true, false), (true, true)]) {
    test(
      lost
          ? 'a desktop that loses shows: 500 random orders'
          : late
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
            linuxLostAfter: lost ? Duration.zero : const Duration(minutes: 1),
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
            if (!lost) {
              expect(
                (late ? desktop.tracked : desktop.visible).length,
                lessThanOrEqualTo(1),
                reason: why(),
              );
            }
          }
          // The desktop answers everything it ever will.
          for (var i = 0; i < 100; i++) {
            await pumpEventQueue();
            if (!desktop.answerOne()) break;
          }
          await pumpEventQueue();

          if (!lost) {
            expect(desktop.visible.length, lessThanOrEqualTo(1), reason: why());
            if (last == 'cancel') {
              expect(desktop.visible, isEmpty, reason: why());
            }
          }
          if (reliable) {
            if (last == 'show') {
              expect(
                desktop.visible,
                lost ? contains(id) : [id],
                reason: why(),
              );
            }
            expect(ended, asked, reason: 'calls left hanging: ${why()}');
          }
        }
      },
    );
  }
}

/// The Linux plugin against a desktop that answers when told to, in the
/// order of the calls or in any order, and in unreliable runs fails shows
/// or, past the deadline, leaves some unanswered for good.
class _Desktop extends FakeLinuxNotifications {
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
  final log = <String>[];

  @override
  Future<void> answer(LinuxCall call) async {
    final kind = call == LinuxCall.cancel || reliable
        ? 0
        : _random.nextInt(late ? 3 : 2);
    log.add(switch (call) {
      LinuxCall.show => ['show', 'show-fails', 'show-unanswered'][kind],
      LinuxCall.cancel => 'cancel',
    });
    final answer = Completer<void>();
    _pending.add((answer: answer, never: kind == 2));
    await answer.future;
    if (kind == 1) throw StateError('no notification server');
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
