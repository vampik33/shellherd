# shellherd

@README.md

The README is the source for build, test, contributing and release steps;
this file adds only what agents need. Area rules are in `.claude/rules/`.

## Commands

```sh
.claude/skills/verify/verify.sh    # before a commit: picks its tiers from the diff
flutter test test/<file>_test.dart # one file while iterating; offline tests need no tags
xvfb-run -a flutter run -d linux   # by hand only (your hosts and keyring); q on stdin quits
```

The full `flutter test` takes about two minutes.

## Layout

- lib/main.dart (start-up, notifier set-up and retry), lib/app.dart
  (`AppServices`: the stores and connector the screens share),
  lib/timing.dart (timing logs, with `--dart-define=SHELLHERD_TIMING=true`)
- lib/ssh: hosts, keys, known_hosts, secret store, SshConnector (password,
  key, Tailscale `none` auth), ssh_exec (bounded `sshExec`/`openExec`,
  streaming `SshExecChannel`), json_file (`JsonFile`, the store writer),
  link_liveness (ends a silent connection), link_wake (resume and network
  change), ssh_pool (`SshPool`: one connection per host that the herdr
  screens and mosh's start and kill share, kept 60 s after its last use)
- lib/herdr/api: herdr client (NDJSON, one request per connection) and hc
  client (herdr-core JSON-RPC, persistent)
- lib/herdr: caches and links per backend (herdr_*/hc_*), PaneApi (server_api.dart) shared by both
  backends; seen_marker.dart (marks a pane's agent seen on the server
  while it is on screen); socket_paths.dart (in-memory cache of the
  herdr/hc socket path per host and session, skips the lookup exec);
  agent_programs.dart (the agents the app can start: the Herdr app's
  table with the user's `programs.json`, and herdr's kinds);
  installed_agents.dart (which agents the PC can start, asked of its
  login shell as the Herdr app does);
  pane_history.dart (loading older pane lines: read sizes and lining a
  deeper read up with the shown one) and earlier_load.dart (state of
  loading older lines or messages); snapshot_store.dart (the lists of each host's last herdr
  screen, shown until the link is live; the UI isolate only); herdr_app.dart (Herdr app spaces via `herdr-app do`);
  pane_stream.dart (live screen; hc_screen.dart, the Herdr app's) and pane_poller.dart
  (fallback); transcript/ = Claude Code transcripts, Codex rollouts,
  OpenCode sessions and slash commands for the chat; ui/ = screens
- lib/terminal: SSH and mosh shell sessions, key bar
- lib/notify: AgentWatcher per host, WatchHub; on Android it runs in a
  foreground-service isolate (background_service.dart)
- lib/ui: host list, host form, host-key and Tailscale check dialogs
- test/support: fakes, throwaway servers, wait helpers and `NetProxy` (a
  poor network: latency, rate cap, stall, reset) for the tests
- integration_test: the run check of the real Linux app (verify skill)

## Rules

- Bound every SSH channel open and exec with `boundedOpen`
  (lib/bounded_open.dart): dartssh2 has no deadline of its own, and
  `LinkLiveness` ends a stalled connection only after about 20 s.
- Only the herdr screen's link and mosh's start and kill take their SSH
  connection from `SshPool`; the terminal's SSH shell and the watchers
  open their own (see its doc comment). A user of a shared connection
  calls `SshLease.release`, never `close`, and releases it as broken
  after a failure on it.
- Never touch the user's own herdr or herdr-core, in tests or by hand: run
  `hc` with every inherited `HC_*` variable unset, then `HC_SESSION=<name>`
  and `HC_SOCKET=<its own socket>` set (`HcTestSession` does): `HC_SOCKET`
  overrides the session.
- Before every commit that touches `lib/`, `test/`, `integration_test/`,
  `linux/`, `android/`, `assets/` or `pubspec.*`, run the `verify` skill.
  Plain `flutter test` never starts the built app; `verify.sh run` does.
- Don't start the Linux app outside the verify sandbox to check a change: a
  host added in its form uses the default herdr and herdr-core session, the
  user's own.
- No Android device or emulator here: a change to `android/` or
  `lib/notify/background_service.dart` says in its report what was checked
  on a phone, or that nothing was.
