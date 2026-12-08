# REVIEW.md

What a review of a shellherd change checks beyond the global review rules. Reviewers read
this file from the base branch (`git show origin/<base>:REVIEW.md`), so a change never
judges itself by rules it edits. Check every Focus line; check a Checklist item only when its
trigger matches the diff.

## Focus

- Never touch the user's own herdr, herdr-core or other processes: tests and scripts use the test sessions and signal only what they started (CLAUDE.md, Rules; 78b8fb3).
- Keys and passwords live only in the SecretStore, never in JSON files, logs, error text or notifications. A changed host key is never trusted without the user, and watchers trust no new key (becb0de, 3213307, 61c6930).
- A late result is dropped or released, never applied: an older check, a read in flight when the pane closed, a session ending after a newer one took the terminal, a call answered after its deadline (bfc2155, e53d8f5, 9d1da2e, 5d2864a).
- What the user is reading stays in place while older content loads above and new output arrives below (c27dc27, bbc5e96, 9de68e9).
- Code that mirrors another program names the version checked, and its fake models the real behaviour: Claude Code's command names, herdr's read limits, hc's socket rules (2183e2e, 3352eed, 2c8fdbf, 9de68e9, c9be046).
- Android may freeze a paused app: deadlines that run out while paused do not count. An Android-only change says what was checked on a phone (19c6c67, 2d9408d, 2cf4d62).
- The repository is public: no secrets, home paths, email addresses or IP addresses (README, Contributing).

## Checklist

Trigger: `paths:` globs match the diff's file names; `diff contains:` is a `grep -E` regex over its added
and removed lines; an item with both needs both. `\|` in this table is the regex `|`. New items
need a diff-readable trigger, a source, and either two occurrences or one miss by review; a second
reviewer tries to refute it, and the user approves it. Retired IDs are not reused: SH-1 (one clear
occurrence), SH-9 (misattributed source), SH-11 (one fix in two commits of one PR).

| ID | Trigger | Check | Source |
|---|---|---|---|
| SH-2 | paths: `lib/herdr/transcript/**`, `lib/herdr/*_link.dart`, `lib/terminal/mosh_shell_session.dart`, `lib/ssh/ssh_exec.dart`; diff contains: `sh -c\|shQuote\(\|head -[cn]\|tail -[cn]\|awk \|find \|printf \|ls -\|\\?\$[a-zA-Z0-9({]\|\.sock\b\|SessionName\|RegExp\(r'\^\[` | `.claude/rules/remote-commands.md`, bullets 1-3: `sh -c` plus `shQuote`, POSIX only (dash, busybox, mawk, macOS), values quoted or digits, names checked before the round trip, output capped on the PC. | 2c8fdbf, 3352eed, f2609cc, 9de68e9 (#27, found by its adversarial review), 806657f, 2264178, 683a320 (#28), 2026-11-11..11-27 |
| SH-3 | paths: `lib/herdr/**`; diff contains: `loadYaml\|Yaml(List\|Map\|Node)\|jsonDecode\|LineSplitter\|utf8\.decode\|int\.(try)?[pP]arse\|\b_?max[A-Z]\w*\|allowMalformed\|[pP]id\b` | `remote-commands.md`, bullet 4: output from the PC or a server is untrusted; the parse is bounded, large output is parsed off the UI isolate, and one bad value drops its entry, not the view. | 8b6013d (#14), 6aa7d0b (#25, a YAML alias bomb hung the UI isolate), 20c9cda, ce98ca9 (#28), 2026-11-26..11-27 |
| SH-4 | paths: `lib/**`; diff contains: `defaultTargetPlatform\|Platform\.is[A-Z]\|(Linux)?FlutterLocalNotificationsPlugin` | `.claude/rules/notify.md`, bullets 1-2: the platform comes from `Platform.isAndroid` read once in `main()`, never from `defaultTargetPlatform` (a debug build can emulate another platform), and Linux calls go to the Linux plugin, not the facade. An Android-only call is a no-op elsewhere, never a throw (8361496). | 8361496 (#3), 582a4d9 (#5) undone by 79fddf1 (#6), 08730bc (#7), 2026-11-25 |
| SH-5 | paths: `lib/notify/notifier.dart`; diff contains: `_inOrder\|_linux\|\.show\(\|\.cancel\(\|Completer` | `notify.md`, bullet 3: Linux show and cancel of one id run in order with a deadline, a show waits for an unanswered one, a late call's cleanup removes only its own queue, and the tests' fake (and `test/notify/notifier_order_test.dart`) model the desktop's answers. | 895d60f (#8); 7f673d1, 5d2864a, c9be046 (#10), 2026-11-25 |
| SH-6 | paths: `lib/ssh/{json_file,host,known_hosts,key_store,secret_store}.dart`, `lib/app.dart`, `lib/ui/host_form_screen.dart`, `lib/herdr/ui/chat_details.dart`; diff contains: `\.update(If)?\(\|\.read\(\)\|hosts\.(save\|get\|list\|remove\|setDisconnected)\|keys\.(delete\|generate\|import\|savePassword\|deletePassword)\|\.tmp\|\.lock\|_storage\.\|resetOnError\|SecretStoreException` | `.claude/rules/stores.md`: one `JsonFile.update` or `updateIf` per change, never read-await-write; a field another writer owns comes from the stored value; a failed save keeps the old secret; an unreadable store is an error, not empty. | 3213307, c877b94 (#17), bfc2155 (#18, from its review), ad84f85 (#24), 2026-11-11..11-26 |
| SH-7 | paths: `lib/herdr/{herdr_link,herdr_cache,server_api}.dart`, `lib/herdr/api/{herdr_client,models}.dart`, `lib/notify/agent_watcher.dart`; and no path in the diff matches `hc_`, `fake_hc` or `watch_hc` | A pane or agent feature also works on the Herdr app (the main use), with an hc test. A change that leaves the Herdr app out is a finding even when README says herdr-only. | d7809fa (#14, reviewed, shipped the chat herdr-only in 0.1.12; fixed by 2329222, #22: a miss by review); 8ab26ff (fixed by 89555f3 a day later), 2026-11-11..11-26 |
| SH-8 | paths: `test/**`; diff contains: `Future(<void>)?\.delayed\(\|find\.text\(\|\.answers\b` | `.claude/rules/tests.md`: wait with `until`/`eventually`, never a fixed delay; `find.text` also matches a field's value; a value that reaches the test beside the thing under test is waited for. A match is a prompt to check what the test waits for. | a88d62e (#9), 6edc551 (#17), a87f45b and 78e5177 (#25, a 1-in-5 flake), 5180201 (#27), 2026-11-25..11-27 |
| SH-10 | paths: `lib/**/ui/**`, `lib/ui/**`, `lib/terminal/terminal_screen.dart`; diff contains: `LinkState\|Link(Offline\|Connecting\|Syncing\|Live\|Reconnecting\|NoServer\|Failed)\b` | `.claude/rules/herdr.md`, link states: a widget that branches on more than live or not switches over every `LinkState` with no default; nothing shows as loading in `LinkNoServer` or `LinkFailed`; a message tied to a state goes with it. | 2eac2cf, 329b6db, ebeff2e, 67f6308 (#13), 2026-11-26 |
