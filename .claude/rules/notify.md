---
paths:
  - "lib/main.dart"
  - "lib/notify/**"
  - "test/notify/**"
---

# Notifications

- The watchers never read the saved lists (`SnapshotStore`): a saved
  status must never raise an alert.
- Choose platform behaviour by `Platform.isAndroid`, read once in `main()`,
  not by `defaultTargetPlatform`: a debug build can emulate another platform.
- The flutter_local_notifications facade dispatches by
  `defaultTargetPlatform`, so `LocalNotifier` calls the Linux plugin
  directly.
- The Linux plugin learns a notification's desktop id only from the answer
  to `Notify` and keeps one per id, and a cancel with no desktop id asks
  the desktop nothing: Linux show/cancel go through `_inOrder` (per-id
  order, deadline, held shows). Keep its tests' fake modelling that.
- The Linux plugin's D-Bus client never connects again after a failed
  connect (dbus 0.8.0), and the plugin's set-up connects it:
  `LocalNotifier.init` asks the notification server on a connection of its
  own first and sets the plugin up only once it answers; main tries again
  while it fails.
