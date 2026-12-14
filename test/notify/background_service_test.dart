import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_foreground_task/flutter_foreground_task_platform_interface.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/notify/background_service.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';

import '../support/fake_linux_notifications.dart';
import '../support/poll.dart';

/// The foreground service plugin, with no Android under it: the service
/// runs when started, and the task handler is the test's to call.
class _FakeService extends FlutterForegroundTaskPlatform {
  var running = false;
  var permission = NotificationPermission.granted;

  /// What the user answers when asked for the permission.
  var answer = NotificationPermission.granted;
  var permissionAsks = 0;
  var batteryAsks = 0;
  var stops = 0;
  final starts =
      <({int? id, List<NotificationButton>? buttons, Function? callback})>[];
  final sent = <Object>[];
  TaskHandler? handler;

  @override
  Future<void> startService({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
    int? serviceId,
    List<ForegroundServiceTypes>? serviceTypes,
    required String notificationTitle,
    required String notificationText,
    NotificationIcon? notificationIcon,
    List<NotificationButton>? notificationButtons,
    String? notificationInitialRoute,
    Function? callback,
  }) async {
    starts.add((
      id: serviceId,
      buttons: notificationButtons,
      callback: callback,
    ));
    running = true;
  }

  @override
  Future<void> updateService({
    ForegroundTaskOptions? foregroundTaskOptions,
    String? notificationTitle,
    String? notificationText,
    NotificationIcon? notificationIcon,
    List<NotificationButton>? notificationButtons,
    String? notificationInitialRoute,
    Function? callback,
  }) async {}

  @override
  Future<void> stopService() async {
    stops++;
    running = false;
  }

  @override
  Future<bool> get isRunningService async => running;

  @override
  void setTaskHandler(TaskHandler handler) => this.handler = handler;

  @override
  void sendDataToTask(Object data) => sent.add(data);

  @override
  Future<NotificationPermission> checkNotificationPermission() async =>
      permission;

  @override
  Future<NotificationPermission> requestNotificationPermission() async {
    permissionAsks++;
    return permission = answer;
  }

  @override
  Future<bool> get isIgnoringBatteryOptimizations async => false;

  @override
  Future<bool> requestIgnoreBatteryOptimization() async {
    batteryAsks++;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const prefsChannel = MethodChannel('plugins.flutter.io/shared_preferences');
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory dir;
  late HostStore hosts;
  late _FakeService service;
  late Map<String, Object> prefs;
  late List<String?> logs;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('shellherd-service-');
    hosts = HostStore(JsonFile(File('${dir.path}/hosts.json')));
    FlutterForegroundTaskPlatform.instance = service = _FakeService();
    FlutterLocalNotificationsPlatform.instance = FakeLinuxNotifications();
    prefs = {};
    messenger.setMockMethodCallHandler(prefsChannel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, Object?>();
      switch (call.method) {
        case 'getAll':
          return prefs;
        case 'setString' || 'setBool':
          prefs[args!['key']! as String] = args['value']!;
          return true;
        case 'remove':
          prefs.remove(args!['key']! as String);
          return true;
      }
      throw MissingPluginException(call.method);
    });
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') return dir.path;
      throw MissingPluginException(call.method);
    });
    logs = [];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message);
    addTearDown(() => debugPrint = print);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(prefsChannel, null);
    messenger.setMockMethodCallHandler(pathChannel, null);
    FlutterForegroundTask.resetStatic();
    await dir.delete(recursive: true);
  });

  Future<void> watch(String id) => hosts.save(
    Host(
      id: id,
      label: 'box-$id',
      address: 'box',
      user: 'me',
      keyId: 'k',
      notify: true,
    ),
  );

  group('ServiceNotify.sync', () {
    test('starts the service for a watched host, with a Stop button', () async {
      await watch('a');
      expect(await ServiceNotify(hosts).sync(), isTrue);
      final start = service.starts.single;
      expect(start.id, reservedNotificationId);
      expect(start.callback, startWatchService);
      final stop = start.buttons!.single;
      expect(stop.text, 'Stop');
      expect(prefs.values, [stop.id], reason: 'the Stop button id is saved');
      expect(service.permissionAsks, 0);
      expect(service.batteryAsks, 0);
    });

    test('starts nothing with no watched host', () async {
      expect(await ServiceNotify(hosts).sync(), isTrue);
      expect(service.starts, isEmpty);
      expect(service.stops, 0);
    });

    test('a running service reads the hosts again', () async {
      await watch('a');
      service.running = true;
      await ServiceNotify(hosts).sync();
      expect(service.starts, isEmpty);
      expect(service.sent, ['reload']);
    });

    test('stops a running service when no host is watched', () async {
      service.running = true;
      expect(await ServiceNotify(hosts).sync(), isTrue);
      expect(service.stops, 1);
      expect(service.running, isFalse);
    });

    test(
      'without the permission it says so, and asks only when told to',
      () async {
        await watch('a');
        service
          ..permission = NotificationPermission.denied
          ..answer = NotificationPermission.denied;
        final notify = ServiceNotify(hosts);
        expect(await notify.sync(), isFalse);
        expect(service.permissionAsks, 0);
        expect(service.starts, hasLength(1), reason: 'it still watches');

        expect(await notify.sync(ask: true), isFalse);
        expect(service.permissionAsks, 1);
        expect(service.batteryAsks, 1);

        service.answer = NotificationPermission.granted;
        expect(await notify.sync(ask: true), isTrue);
        expect(service.permissionAsks, 2);
      },
    );

    test('the Stop button keeps its id over restarts of the app', () async {
      await watch('a');
      await ServiceNotify(hosts).sync();
      service.running = false;
      await ServiceNotify(hosts).sync();
      final [first, second] = [
        for (final s in service.starts) s.buttons!.single.id,
      ];
      expect(second, first);
    });
  });

  group('the service', () {
    Future<TaskHandler> started() async {
      await watch('a');
      await ServiceNotify(hosts).sync();
      (service.starts.single.callback! as void Function())();
      return service.handler!;
    }

    test('only its own Stop button stops it', () async {
      final handler = await started();
      handler.onNotificationButtonPressed('another');
      await until(
        () => logs.contains('shellherd service: button pressed: another id'),
        'the press of another id',
      );
      expect(service.stops, 0);
      handler.onNotificationButtonPressed(
        service.starts.single.buttons!.single.id,
      );
      await until(() => service.stops == 1, 'the stop');
    });

    test('after Stop, only a new start of the app or a sync that asks '
        'starts it again', () async {
      await watch('b');
      final handler = await started();
      final notify = ServiceNotify(hosts);
      await notify.sync(); // the app's start: running, so a reload
      handler.onNotificationButtonPressed(
        service.starts.single.buttons!.single.id,
      );
      await until(() => service.stops == 1, 'the stop');
      // A host disconnected, a key trusted, a host removed.
      await hosts.setDisconnected('a', true);
      await notify.sync();
      expect(service.starts, hasLength(1), reason: 'Stop holds');
      expect(service.running, isFalse);

      await ServiceNotify(hosts).sync(); // the app starts again
      expect(service.starts, hasLength(2));
      await service.stopService(); // not by its button
      await notify.sync();
      expect(service.starts, hasLength(3), reason: 'the app started again');
    });

    test('after Stop, a host saved to be watched starts it again', () async {
      final handler = await started();
      final notify = ServiceNotify(hosts);
      await notify.sync();
      handler.onNotificationButtonPressed(
        service.starts.single.buttons!.single.id,
      );
      await until(() => service.stops == 1, 'the stop');
      await notify.sync(ask: true);
      expect(service.starts, hasLength(2));
      await service.stopService(); // not by its button
      await notify.sync();
      expect(service.starts, hasLength(3), reason: 'that Stop is over');
    });

    test(
      'a new start of the app ends a Stop, with no host watched then',
      () async {
        final handler = await started();
        handler.onNotificationButtonPressed(
          service.starts.single.buttons!.single.id,
        );
        await until(() => service.stops == 1, 'the stop');
        await hosts.setDisconnected('a', true);
        final notify = ServiceNotify(hosts);
        await notify.sync(); // the app starts again, watching nothing
        await hosts.setDisconnected('a', false);
        await notify.sync();
        expect(service.starts, hasLength(2));
      },
    );

    test('a Stop pressed as the app starts holds', () async {
      final handler = await started();
      handler.onNotificationButtonPressed(
        service.starts.single.buttons!.single.id,
      );
      await until(() => service.stops == 1, 'the stop');
      // The app's first sync saw the service still ending.
      service.running = true;
      final notify = ServiceNotify(hosts);
      await notify.sync();
      service.running = false;
      await notify.sync();
      expect(service.starts, hasLength(1));
    });

    test('a stop not by its button does not hold', () async {
      final handler = await started();
      final notify = ServiceNotify(hosts);
      await notify.sync();
      await hosts.remove('a');
      await handler.onStart(DateTime.now(), TaskStarter.system);
      await until(() => service.stops == 1, 'the stop with no host');
      await handler.onDestroy(DateTime.now(), false);
      await watch('a');
      await notify.sync();
      expect(service.starts, hasLength(2));
    });

    test('stops itself when it starts with no host to watch, and asks the '
        'app for the pane on the screen', () async {
      final handler = await started();
      await hosts.remove('a');
      await handler.onStart(DateTime.now(), TaskStarter.system);
      await until(() => service.stops == 1, 'the stop');
      await until(() => service.sent.isNotEmpty, 'the pane on the screen');
      expect(service.sent, [
        ['shown', null],
      ]);
      await handler.onDestroy(DateTime.now(), false);
    });

    test(
      'stops when it cannot start, rather than run watching nothing',
      () async {
        final handler = await started();
        (FlutterLocalNotificationsPlatform.instance as FakeLinuxNotifications)
            .answerCapabilities = () async =>
            throw StateError('no notification server');
        await handler.onStart(DateTime.now(), TaskStarter.system);
        await until(() => service.stops == 1, 'the stop');
        await handler.onDestroy(DateTime.now(), false);
      },
    );
  });
}
