---
paths:
  - "lib/main.dart"
  - "lib/notify/**"
  - "test/notify/**"
---

# Notifications

- Choose platform behaviour by `Platform.isAndroid`, read once in `main()`,
  not by `defaultTargetPlatform`: a debug build can emulate another platform.
- The flutter_local_notifications facade dispatches by
  `defaultTargetPlatform`, so `LocalNotifier` calls the Linux plugin
  directly.
- The Linux plugin learns a notification's desktop id only from the answer
  to `Notify` and keeps one per id, and a cancel with no desktop id asks
  the desktop nothing: Linux show/cancel go through `_inOrder` (per-id
  order, deadline, shows held until the one before counts as lost, then
  sent under another plugin id of the pane, `linuxSlotId`). Keep its
  tests' fake modelling that.
- The Linux plugin's `initialize` makes no D-Bus call: `LocalNotifier.init`
  asks the server for its capabilities, so a desktop with none fails there.
