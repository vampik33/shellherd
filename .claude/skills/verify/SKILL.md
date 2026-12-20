---
name: verify
description: Verify a shellherd change before committing it - flutter analyze and the tests CI runs, the live tests in a bubblewrap sandbox plus the Docker tests, and the real Linux app driven from its own main() under Xvfb in that sandbox (hosts, host form with a libsecret key, SSH terminal, Herdr-app agents with their desktop notifications, seen marks, Claude Code and Codex chats, disconnect and host removal), plus a debug APK build. Use before every commit that touches lib/, test/, integration_test/, linux/, android/, assets/ or pubspec.*.
---

# Verify shellherd

From the repo root:

```bash
.claude/skills/verify/verify.sh              # auto: picks the tiers from the change
.claude/skills/verify/verify.sh quick        # flutter analyze + the offline tests (what CI runs)
.claude/skills/verify/verify.sh full run     # every test, then the real app
.claude/skills/verify/verify.sh release      # read-only release checks, never picked by auto
.claude/skills/verify/verify.sh --pick lib/main.dart   # what auto would pick, runs nothing
.claude/skills/verify/verify.sh --help       # every tier (also apk, bump, self-test)
```

"Changed" is `git diff` against the merge base with `origin/main` (or `VERIFY_BASE`) plus untracked files. A bad `VERIFY_BASE` or no merge base is `FAIL setup`.

## Which tiers auto picks

- Docs only (`*.md`, `LICENSE`, `.claude/rules/**`): nothing. This skill's own `SKILL.md` is a `*.md` too: alone, it picks nothing. No change at all: **full run**.
- Only the `version:` line of `pubspec.yaml`: **bump** (+N is the last tag's N plus 1, X.Y.Z went up, tag absent) and analyze.
- **full** for `lib/`, `test/support/`, a test file whose `@Tags` holds herdr, hc, sshd, docker or opencode, `dart_test.yaml`, `pubspec.*` or this skill's other files; otherwise **quick**.
- Plus **run** for `lib/`, `linux/`, `assets/`, `pubspec.*`, `integration_test/` or this skill's other files; plus **apk** for `android/` or `pubspec.*`; plus **self-test** (`tests/pick_test.sh`) for this skill's other files.

Every run starts with `setup` (lock, base) and `hygiene` (repo-local identity on every commit since the base; no added home path, IPv4 outside loopback and the documentation ranges, email, or your global git email, which verify.sh never prints, not even in a file name), also for a docs-only change, which stops there; then `deps` (per tier) and `pub` (`--enforce-lockfile`); when **self-test** is picked, it runs between `deps` and `pub`.

## What runs

| Tier | Steps |
| --- | --- |
| quick | `analyze`, `test` (`-x herdr,hc,sshd,docker,opencode`) |
| full | `analyze`, `sandbox`, `test-all` (boxed, `-x docker`), `test-docker` (unboxed; Docker must answer), `leftovers` (no container labelled with this run's id; a failed or interrupted run removes them on exit), `isolation` |
| run | `sandbox`, `run` (`integration_test/run_test.dart` via `flutter test -d linux`, which also builds the app), `run-inspect`, `isolation` |
| apk | `flutter build apk --debug` with the Gradle and Kotlin daemons off; none may stay behind |
| release | clean tree at `origin/main`; `app-release.apk` version equals `pubspec.yaml`; signing certificate equals README Install; then either no tag yet, or an annotated tag on HEAD and the GitHub release's title, single `shellherd.apk` (same digest) and notes shape |

`run` seeds a Herdr-app host (hcbox) through the real stores, boots `main()`, adds a host in the form (sshbox; "Generate key" writes to a throwaway keyring), opens its SSH terminal (Trust, `printf`), checks that its default herdr session finds no server, waits for the in-app watcher of hcbox, then an agent of a throwaway herdr-core goes blocked (a desktop `Notify`), shows under "needs you", goes back to work (`Close`), and takes input in its pane. A turn that ends with its pane open gets the core's `herdr.seen` label and no `Notify` (checked once the watcher has notified about, and taken back, a marker agent that blocked after it); one that ends with the pane closed notifies "is done", taken back (`Close`) when the pane opens. A click on a "needs you" notification (notifications.py's `Invoke`: `ActionInvoked(id, "default")`, then `NotificationClosed`; refused for a notification that did not offer the `default` action) opens the pane from the host list; Close agent there ends its terminal ("No agents are running."). A Claude Code agent then shows its chat from a transcript under the run's own `CLAUDE_CONFIG_DIR` (its session file by the pid in front of its terminal): the reply, thinking (its text on a tap) and tool calls behind the switch (`chat_details` in `settings.json`), and a command of that dir in the `/` menu; a Codex agent shows its rollout, held open with its thread lock as `codex --no-daemon` does. The lists of hcbox's screen are saved when it closes while live (`snapshots/hcbox.json`); Disconnect stops the watcher (`disconnected` in `hosts.json`) and deletes them, opening hcbox starts it again and its screen saves them again, and removing sshbox deletes its key from the keyring but keeps the server key hcbox shares. `run-inspect` checks `hosts.json` (hcbox alone, no key material) and `hosts-after-form.json`, its copy from when the form had saved sshbox (both hosts, no key material), `known_hosts.json`, `snapshots/hcbox.json` (spaces, no key material, no agent session), the logs (no `EXCEPTION CAUGHT`, `Unhandled`, `SecretStoreException`; and `app.log`, which `run_test.dart` makes before `main()` and which gets the app's `debugPrint`, exists, reads, and has no line that `app_log_allowed` in verify.sh does not list: the app logs only what went wrong, so that list is empty) and the 7 screenshots (`import -window root`, at least 100 colours each).

## The sandbox

`bwrap --unshare-user --gid <tty> --unshare-net --unshare-pid --die-with-parent --dev-bind / / --proc /proc --dev /dev --tmpfs /dev/shm --tmpfs /tmp --tmpfs /run --dir /run/shellherd-verify-box --perms 0700 --dir /run/user/<uid>`, then `--perms 0700 --tmpfs <dir>` for each mask, `--bind <repo> <repo> --chdir <repo>` (a checkout under `/tmp` stays visible) and `--ro-bind /dev/null <socket>` for each host socket: an empty private `/run/user/<uid>`, and tmpfs over `~/.config/herdr`, `~/.config/herdr-core` (its config can name another core's socket), `~/.local/state/herdr`, `~/.local/state/herdr-core`, `~/.local/share/keyrings`, the app's data dir, Claude Code's and Codex's (`~/.claude`, `CLAUDE_CONFIG_DIR`, `~/.codex`, `CODEX_HOME`, `~/.agents`), and OpenCode's (`opencode` under `~/.config`, `~/.local/share`, `~/.local/state` and `~/.cache`, and the `XDG_*` directories): the box has its own pid namespace, so a test agent's pid can be one of your own sessions'. `run` also points the remote shell's `CLAUDE_CONFIG_DIR` and `CODEX_HOME` into `build/verify/run/`. No network; `--tmpfs /run` also hides the Unix sockets that cross a network namespace (your herdr-core, session bus, `/run/docker.sock`), and `/dev/null` goes over each other socket listening at a path outside `/tmp`, `/run` and the masks, or in the checkout (from `/proc/net/unix`, as when a herdr-core config moves its socket); `sandbox` fails while one is still a socket in the box. Not covered: a socket bound by a relative path or with a newline in its path, and one that starts listening after the box starts (the box sees the host's files live). A socket removed between the scan and bwrap's start leaves an empty file at its path, since bwrap makes a missing bind target. The gid inside is the tty group's, because sshd's pty `chown` fails in a user namespace otherwise. `isolation` checks that the process listening on your herdr-core `default.sock`, that socket and the real app data dir are unchanged; restarting the Herdr app, or another session starting the app by hand, during a run trips it too.

**Dependency:** bubblewrap, and on Ubuntu 24.04 (`kernel.apparmor_restrict_unprivileged_userns=1`) an AppArmor profile that lets `/usr/bin/bwrap` use user namespaces; on this machine `/etc/apparmor.d/codex-bwrap` (no package owns it). `deps` probes a real `bwrap --unshare-net` and names it when that fails.

`run_test.dart` refuses to start outside the sandbox (no `/run/shellherd-verify-box`, or your `bus` or herdr-core `default.sock` reachable): never run it by hand. After `run`, `build/linux/x64/debug/bundle/shellherd` is that test binary, not the app.

## Reading the result

- One `PASS`/`FAIL` line per step with its time. The first `FAIL` stops the run with the last 40 lines of its log and the failed test names. Exit 0 only when every step passed: read the whole output and the exit code, never through a pipe.
- Logs: `build/verify/<step>.log` and `<step>.json` (`flutter test --file-reporter`). Evidence of `run`: `build/verify/run/` (`shots/`, `notify.log`, `app.log`, `data/`, `claude/`, `codex/`).
- `FAIL setup`: another `verify.sh` holds `build/verify/.lock`, or the base is bad. `FAIL deps`: a program is missing, bwrap is blocked, or Docker does not answer (`sg docker -c '.claude/skills/verify/verify.sh full'`).
- `NOTE skipped:` lists any test `full` skipped.
- Ctrl-C or SIGTERM kills the running step's process group; the sandbox dies with it.

## Not covered

- Android-only code (`lib/notify/background_service.dart`, Keystore, permissions, battery, install over an older APK). Shortest phone test: install the debug APK over the release, open a Herdr-app host with notifications on, lock the phone, make an agent block, and check that the notification comes and opens the pane.
- herdr (not the Herdr app) in `run` (`test/ui/herdr_flow_live_test.dart` in `full`); mosh, password and Tailscale login in `run` (live tests in `full`).
- A real Claude Code or Codex process (`run` writes their session files and transcripts); sending to an agent's chat; `herdr-app do` (making or closing a space, starting an agent), which needs a host on the default herdr-core session, the one `run_test.dart` refuses; Forget server key; macOS or fish as the remote in `run`; a restart of the app; release signing.

## Timings and stress results

Measured 2026-11-30 on this machine, warm, with other sessions building beside it: `quick` 108-109 s (`test` 103 s), `full` 129-134 s (`test-all` 104 s, `test-docker` 21-23 s), `run` 41-52 s (about 15 s of it the Linux build, 17 s the test), `apk` 21-28 s (51-73 s cold), `release` 3 s, auto on a skill change (`full run apk self-test`) 188 s. Three clean runs of each tier passed, with `isolation` and `leftovers` passing and no process, container or `/tmp` entry left.

Deliberate breakages, each caught at its step: a bad `VERIFY_BASE` and a second run during one (`setup`); a home path, and a clone with no local identity (`hygiene`); `0.1.15+15` (`bump`); a broken pick rule (`self-test`); an unused import (`analyze`); `KnownHosts.trust` replacing a key (`test`); `SshConnector` offering no key (`test-all`, 31 live tests; `quick` passes it); a bwrap that fails the probe, no bwrap, no `xvfb-run`, Docker not answering (`deps`); masks removed (`~/.claude` among them), `--tmpfs /run` removed, `/run/docker.sock` visible, a socket listening under the checkout with the `/dev/null` binds removed (`sandbox`); a syntax error in `my_application.cc` (`run: the Linux build failed`); the "Add host" tooltip renamed (`run`, with what the screen showed); 8361496's guard reverted (`run: getNotificationAppLaunchDetails() has not been implemented`); the watcher never cancelling (`run: no Close`); in `run`, each caught with what the screen showed: Claude Code's dir read only from `~/.claude` (no chat), the chat switch not saved, the user's commands read from the wrong dir, Codex's home read only from `~/.codex`, no seen mark (`herdr.seen at turn 1`), alerts for the pane on the screen, no "is done" alerts, notification clicks dropped, Close agent doing nothing, Disconnect not saved, removing a host keeping its key, thinking dropped from the transcript, the watcher notifying 2 s late for the pane on the screen (the check right after the seen mark passed it), or right after the marker's Close (the check up to that Close passed it); a `ChatDetails.load` that throws, no `app.log`, and a private key saved in sshbox's JSON (`run` passes, `run-inspect` fails); a password field in `hosts.json` (`run-inspect`); an unclosed manifest tag (`apk`); `DockerSshd.stop` doing nothing (`leftovers`, 4 containers named); on a v0.1.14 scratch clone with the published APK, `release` passed, then failed for a version that does not match the APK, another README certificate and an untracked file. SIGINT during `test-all` and during the run test: exit 130, nothing left. An `Xvfb :99` and a loopback listener outside did not disturb `run`.
