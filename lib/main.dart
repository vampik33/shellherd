import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app.dart';
import 'notify/background_service.dart';
import 'notify/notifier.dart';
import 'notify/notify_control.dart';
import 'notify/watch_hub.dart';
import 'ssh/secret_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final services = AppServices(
    dataDir: await getApplicationSupportDirectory(),
    secrets: SecureSecretStore(),
  );
  unawaited(services.chatDetails.load());
  // Before the first screen: a form could store a key or password soon after.
  final left = await services.leftSecrets();
  runApp(ShellherdApp(services));
  unawaited(services.deleteLeft(left));
  // Notifications set up after the first screen, so they cannot hold it up.
  // The host's own OS: a debug build can emulate another target platform.
  final android = Platform.isAndroid;
  services.watchNetwork(android: android);
  final notifier = await setUpNotify(
    services,
    () => LocalNotifier.init(onTap: services.openPane),
    android: android,
  );
  if (await notifier?.launchTarget(android: android) case final target?) {
    await WidgetsBinding.instance.endOfFrame;
    unawaited(services.openPane(target));
  }
  // Watching starts again with the app; it does not ask for permission.
  await services.syncNotify();
}

/// Sets [AppServices.notify] up with the notifier that [init] gives, and
/// returns it, or null when [init] fails. Off Android, where [init] fails
/// while the desktop has no notification server (one that starts after the
/// app, or stalls), nobody watches then, and [init] is tried again every
/// [retry] until it works, which starts the watching: notifications are
/// never off for the rest of the run.
Future<N?> setUpNotify<N extends Notifier>(
  AppServices services,
  Future<N> Function() init, {
  required bool android,
  Duration retry = const Duration(seconds: 30),
}) async {
  N? notifier;
  try {
    notifier = await init();
  } catch (e) {
    // For example a Linux desktop with no notification server.
    debugPrint('shellherd: no notifications: $e');
  }
  services.notify = notifyControl(services, notifier, android: android);
  if (notifier == null && !android) {
    unawaited(_retryNotify(services, init, retry));
  }
  return notifier;
}

Future<void> _retryNotify(
  AppServices services,
  Future<Notifier> Function() init,
  Duration retry,
) async {
  while (true) {
    await Future<void>.delayed(retry);
    try {
      services.notify = notifyControl(services, await init(), android: false);
    } catch (e) {
      debugPrint('shellherd: still no notifications: $e');
      continue;
    }
    await services.syncNotify();
    return;
  }
}

/// Who watches the agents: the background service on [android], the app
/// itself where it has notifications, else nobody.
NotifyControl notifyControl(
  AppServices services,
  Notifier? notifier, {
  required bool android,
}) => switch (notifier) {
  _ when android => ServiceNotify(services.hosts),
  final notifier? => InProcessNotify(
    WatchHub.ssh(
      services.hosts,
      services.watchConnector,
      notifier,
      wake: services.linkWake,
    ),
  ),
  null => const NoNotify(),
};
