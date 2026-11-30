---
name: verify
description: Verify a shellherd change before committing it - flutter analyze and the tests CI runs, the live tests in a bubblewrap sandbox plus the Docker tests, and the real Linux app driven from its own main() under Xvfb in that sandbox (hosts, host form with a libsecret key, SSH terminal, a Herdr-app agent and its desktop notification), plus a debug APK build. Use before every commit that touches lib/, test/, integration_test/, linux/, android/, assets/ or pubspec.*.
---

# Verify shellherd

From the repo root:

```bash
.claude/skills/verify/verify.sh              # auto: picks the tiers from the change
.claude/skills/verify/verify.sh quick        # flutter analyze + the offline tests (what CI runs)
.claude/skills/verify/verify.sh full run     # every test, then the real app
.claude/skills/verify/verify.sh release      # read-only release checks, never picked by auto
.claude/skills/verify/verify.sh --pick lib/main.dart   # what auto would pick, runs nothing
```

"Changed" is `git diff` against the merge base with `origin/main` (or `VERIFY_BASE`) plus untracked files. A bad `VERIFY_BASE` or no merge base is `FAIL setup`.

## Which tiers auto picks

- Docs only (`*.md`, `LICENSE`, `.claude/rules/**`): nothing. No change at all: **full run**.
- Only the `version:` line of `pubspec.yaml`: **bump** (+N is the last tag's N plus 1, X.Y.Z went up, tag absent) and analyze.
- **full** for `lib/`, `test/support/`, a test file whose `@Tags` holds herdr, hc, sshd or docker, `dart_test.yaml`, `pubspec.*` or this skill; otherwise **quick**.
- Plus **run** for `lib/`, `linux/`, `assets/`, `pubspec.*`, `integration_test/` or this skill; plus **apk** for `android/` or `pubspec.*`; plus **self-test** (`tests/pick_test.sh`) for this skill.

Every run starts with `setup` (lock, base), `deps` (per tier), `hygiene` (repo-local identity on every commit since the base; no added home path, IPv4 outside loopback and the documentation ranges, email, or your global git email) and `pub` (`--enforce-lockfile`).

## What runs

| Tier | Steps |
| --- | --- |
| quick | `analyze`, `test` (`-x herdr,hc,sshd,docker`) |
| full | `analyze`, `sandbox`, `test-all` (boxed, `-x docker`), `test-docker` (unboxed; Docker must answer), `leftovers` (no container labelled with this run's id; a failed or interrupted run removes them on exit), `isolation` |
| run | `sandbox`, `run` (`integration_test/run_test.dart` via `flutter test -d linux`, which also builds the app), `run-inspect`, `isolation` |
| apk | `flutter build apk --debug` with the Gradle and Kotlin daemons off; none may stay behind |
| release | clean tree at `origin/main`; `app-release.apk` version equals `pubspec.yaml`; signing certificate equals README Install; then either no tag yet, or the GitHub release's title, single `shellherd.apk` (same digest) and notes shape |

`run` seeds a Herdr-app host through the real stores, boots `main()`, adds a host in the form ("Generate key" writes to a throwaway keyring), opens its SSH terminal (Trust, `printf`), checks that its default herdr session finds no server, waits for the in-app watcher of the Herdr-app host, then an agent of a throwaway herdr-core goes blocked (a desktop `Notify`), shows under "needs you", goes back to work (`Close`), and takes input in its pane. `run-inspect` checks `hosts.json` (both hosts, no key material), `known_hosts.json`, the logs (no `EXCEPTION CAUGHT`, `Unhandled`, `SecretStoreException`; and in `app.log`, which gets the app's `debugPrint`, no line that `app_log_allowed` in verify.sh does not list: the app logs only what went wrong, so that list is empty) and the 5 screenshots (`import -window root`, at least 100 colours each).

## The sandbox

`bwrap --unshare-user --gid <tty> --unshare-net --unshare-pid --die-with-parent --dev-bind / / --dev /dev --tmpfs /tmp --tmpfs /run`, an empty private `/run/user/<uid>`, and tmpfs over `~/.config/herdr`, `~/.config/herdr-core` (its config can name another core's socket), `~/.local/state/herdr`, `~/.local/state/herdr-core`, `~/.local/share/keyrings`, the app's data dir, and Claude Code's and Codex's (`~/.claude`, `CLAUDE_CONFIG_DIR`, `~/.codex`, `CODEX_HOME`, `~/.agents`): the box has its own pid namespace, so a test agent's pid can be one of your own sessions'. No network; `--tmpfs /run` also hides the Unix sockets that cross a network namespace (your herdr-core, session bus, `/run/docker.sock`). The gid inside is the tty group's, because sshd's pty `chown` fails in a user namespace otherwise. `isolation` checks that the process listening on your herdr-core `default.sock`, that socket and the real app data dir are unchanged; restarting the Herdr app, or another session starting the app by hand, during a run trips it too.

**Dependency:** bubblewrap, and on Ubuntu 24.04 (`kernel.apparmor_restrict_unprivileged_userns=1`) an AppArmor profile that lets `/usr/bin/bwrap` use user namespaces; on this machine `/etc/apparmor.d/codex-bwrap` (no package owns it). `deps` probes a real `bwrap --unshare-net` and names it when that fails.

`run_test.dart` refuses to start outside the sandbox (no `/run/shellherd-verify-box`, or your `bus` or herdr-core `default.sock` reachable): never run it by hand. After `run`, `build/linux/x64/debug/bundle/shellherd` is that test binary, not the app.

## Reading the result

- One `PASS`/`FAIL` line per step with its time. The first `FAIL` stops the run with the last 40 lines of its log and the failed test names. Exit 0 only when every step passed: read the whole output and the exit code, never through a pipe.
- Logs: `build/verify/<step>.log` and `<step>.json` (`flutter test --file-reporter`). Evidence of `run`: `build/verify/run/` (`shots/`, `notify.log`, `app.log`, `data/`).
- `FAIL setup`: another `verify.sh` holds `build/verify/.lock`, or the base is bad. `FAIL deps`: a program is missing, bwrap is blocked, or Docker does not answer (`sg docker -c '.claude/skills/verify/verify.sh full'`).
- `NOTE skipped:` lists any test `full` skipped.
- Ctrl-C or SIGTERM kills the running step's process group; the sandbox dies with it.

## Not covered

- Android-only code (`lib/notify/background_service.dart`, Keystore, permissions, battery, install over an older APK). Shortest phone test: install the debug APK over the release, open a Herdr-app host with notifications on, lock the phone, make an agent block, and check that the notification comes and opens the pane.
- herdr (not the Herdr app) in `run` (`test/ui/herdr_flow_live_test.dart` in `full`); mosh, password and Tailscale login in `run` (live tests in `full`).
- A real Claude Code session or its chat view; macOS or fish as the remote in `run`; a restart of the app; release signing.

## Timings and stress results

Measured 2026-11-30 on this machine, warm, with other sessions building beside it: `quick` 108-109 s (`test` 103 s), `full` 129-134 s (`test-all` 104 s, `test-docker` 21-23 s), `run` 31-36 s (about 15 s of it the Linux build, 7 s the test), `apk` 21-28 s (51-73 s cold), `release` 3 s, auto on a skill change (`full run apk self-test`) 188 s. Three clean runs of each tier passed, with `isolation` and `leftovers` passing and no process, container or `/tmp` entry left.

Deliberate breakages, each caught at its step: a bad `VERIFY_BASE` and a second run during one (`setup`); a home path, and a clone with no local identity (`hygiene`); `0.1.15+15` (`bump`); a broken pick rule (`self-test`); an unused import (`analyze`); `KnownHosts.trust` replacing a key (`test`); `SshConnector` offering no key (`test-all`, 31 live tests; `quick` passes it); a bwrap that fails the probe, no bwrap, no `xvfb-run`, Docker not answering (`deps`); masks removed, `--tmpfs /run` removed, `/run/docker.sock` visible (`sandbox`); a syntax error in `my_application.cc` (`run: the Linux build failed`); the "Add host" tooltip renamed (`run`, with what the screen showed); 8361496's guard reverted (`run: getNotificationAppLaunchDetails() has not been implemented`); the watcher never cancelling (`run: no Close`); a password field in `hosts.json` (`run-inspect`); an unclosed manifest tag (`apk`); `DockerSshd.stop` doing nothing (`leftovers`, 4 containers named); on a v0.1.14 scratch clone with the published APK, `release` passed, then failed for a version that does not match the APK, another README certificate and an untracked file. SIGINT during `test-all` and during the run test: exit 130, nothing left. An `Xvfb :99` and a loopback listener outside did not disturb `run`.
