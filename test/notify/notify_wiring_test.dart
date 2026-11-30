import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/app.dart';
import 'package:shellherd/main.dart';
import 'package:shellherd/notify/background_service.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/notify/notify_control.dart';

import '../support/memory_secret_store.dart';
import '../support/poll.dart';
import '../support/recording_notifier.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late AppServices services;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('shellherd-wiring-');
    services = AppServices(dataDir: dir, secrets: MemorySecretStore());
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await dir.delete(recursive: true);
  });

  // Watching can start after a pane came on the screen: the notification
  // server answered late.
  test('a new watching learns the pane on the screen', () {
    services.paneShown(const PaneTarget('h', 'p1'), true);
    services.paneShown(const PaneTarget('h', 'p2'), true);
    services.paneShown(const PaneTarget('h', 'p1'), false);
    final control = _RecordingControl();
    services.notify = control;
    expect(control.panes, [(const PaneTarget('h', 'p2'), true)]);
    services.paneShown(const PaneTarget('h', 'p2'), false);
    final next = _RecordingControl();
    services.notify = next;
    expect(next.panes, isEmpty);
  });

  group('on Android', () {
    test('the background service watches, with notifications', () {
      expect(
        notifyControl(services, RecordingNotifier(), android: true),
        isA<ServiceNotify>(),
      );
    });

    test('the background service watches, even with no notifier here', () {
      expect(notifyControl(services, null, android: true), isA<ServiceNotify>());
    });
  });

  group('on Linux', () {
    test('the app watches and notifies through its notifier', () {
      final notifier = RecordingNotifier();
      final control = notifyControl(services, notifier, android: false);
      expect(control, isA<InProcessNotify>());
      expect((control as InProcessNotify).hub.notifier, same(notifier));
    });

    test('nobody watches with no notification server', () {
      expect(notifyControl(services, null, android: false), isA<NoNotify>());
    });

    // A notification server can start after the app, or stall for a while.
    test('watches once a notification server answers', () async {
      var tries = 0;
      final notifier = RecordingNotifier();
      final got = await setUpNotify(
        services,
        () async {
          if (++tries < 3) throw StateError('no notification server');
          return notifier;
        },
        android: false,
        retry: const Duration(milliseconds: 1),
      );
      expect(got, isNull);
      expect(services.notify, isA<NoNotify>());
      await until(() => services.notify is InProcessNotify, 'the watching');
      expect(tries, 3);
      expect((services.notify as InProcessNotify).hub.notifier, same(notifier));
    });

    test('a debug build emulating Android still watches in the app', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final control = notifyControl(services, RecordingNotifier(), android: false);
      expect(control, isA<InProcessNotify>());
    });
  });
}

/// A [NotifyControl] that keeps the panes it is told about.
class _RecordingControl implements NotifyControl {
  final panes = <(PaneTarget, bool)>[];

  @override
  Future<bool> sync({bool ask = false}) async => true;

  @override
  void paneShown(PaneTarget pane, bool shown) => panes.add((pane, shown));
}
