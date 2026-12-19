# shellherd

An Android app that logs in to your computers over SSH, opens a terminal
(SSH or mosh), and watches coding agents running in [herdr](https://herdr.dev)
panes. It notifies you when an agent needs you or has finished. A Linux
desktop build exists for development.

shellherd is an independent project and is not affiliated with herdr.

## Features

- Saved hosts that log in with an SSH key (made on the phone, or an imported
  OpenSSH key, or an RSA or EC key in the older PEM format, an EC one only
  without a passphrase; `ssh-keygen -p -f <key file>` saves another key in
  the OpenSSH format), a password, or Tailscale SSH.
- A terminal over SSH or mosh, with a bar of extra keys.
- The agents of herdr or of the Herdr desktop app (herdr-core) and their
  panes; a pane's screen updates live as it changes.
- A Claude Code, Codex or OpenCode agent in herdr or the Herdr app shows
  as a chat: its prompts, replies and tool calls, read from its transcript
  (OpenCode's from OpenCode itself, every few seconds while it works). Other panes show their text; scroll to its top to load older lines (herdr gives at
  most 1000, the Herdr app up to 10,000 of a shell's, and 1000 of a
  full-screen program's, which it reads only while that program is idle). Thinking and tool calls are
  hidden until you show them with the switch in the chat's top bar; the
  app remembers your choice. A long conversation opens at its end; scroll
  up to load older messages.
- Slash commands from the chat: type `/` (or tap the `/` button) to pick
  one of Claude Code's own commands, your commands and skills, or those of
  your enabled plugins (also those a plugin's `plugin.json` names), read
  from the computer. In OpenCode's chat the menu has OpenCode's own list of
  its commands (also those of your config, plugins and MCP prompts) and
  `/new`, `/compact` and `/rename`; the first time it opens for a folder,
  the computer starts OpenCode for about 5 s to read the list, with your
  MCP servers but with a database of its own, so none of your automations
  run (an MCP server that needs a sign-in adds no prompts there). In Codex's chat the menu
  has Codex's own commands that run from the chat and your skills and
  those of your enabled plugins, which go in as `$name` (a plugin's as
  `$plugin:name`); type `$` for the skills alone. The menu follows
  Codex's `config.toml` and a trusted project's `.codex/config.toml`:
  skills they turn off are left out, and plugins count where they turn
  them on.
- Spaces and agents from the phone: make or close a space, start an agent
  in a new tab of a space (from the space's menu, or the +
  button of the agents list), and close an agent. The agents are those
  the Herdr app's menus offer (Claude Code, Codex, OpenCode, Cursor,
  Gemini and more). In the Herdr app, the phone also reads your
  `programs.json` in the app's folder on the computer (`$HERDR_APP_HOME`,
  else `$XDG_CONFIG_HOME/herdr-app`, else `~/.config/herdr-app`, as SSH
  commands see them): its `run` and `name` change an agent or add your
  own, as in the app; a file the app would refuse counts for nothing. One
  the phone cannot read, or over 64 KiB, leaves the app's list unknown:
  the menus offer its built-in agents with a note, and a new space starts
  with none chosen. In
  herdr, the agents are those of them that herdr has a kind of, and herdr
  picks the program. Only the agents the
  computer has are offered, as its login shell finds them (programs and
  functions, not aliases; an answer is kept for a minute); when that check
  fails, all of them are, with a note. In the Herdr app, making or
  closing a space needs its window open on the computer, and the host on
  the default herdr-core session. Starting an agent needs no window: a
  Herdr window that shows the space, also one on another computer that
  has this one as a machine, puts it in a new tab. Closing an
  agent works without it; with it, the agent's hidden sub-agents end too,
  as when you close it on the computer. In the Herdr app you can also pin
  an agent first in its group, which needs no window; the desktop app and
  its other clients show the pin too.
- A background service that notifies you when an agent is blocked or done.
  In the Herdr app, the notification says what a blocked agent waits for
  (permission, an answer or a sign-in), when the agent says, and the
  agents list shows how long each agent has been in its state.

## Requirements

- A phone with Android 7.0 or newer.
- On each computer: an SSH server, and herdr or the Herdr desktop app.
  The app needs herdr 0.7.2 or newer. Where herdr's live pane screen fails,
  the app re-reads the pane instead. In herdr the chat needs herdr's integration
  for the agent (`herdr integration install claude`, `codex` or
  `opencode`). In the Herdr app, Claude Code and OpenCode need nothing more.
- The app finds herdr-core's socket where `hc` does, also at `HC_SOCKET`
  when the shell exports it in a file that SSH commands read
  (`~/.bashrc`, `~/.zshenv` or fish's `config.fish`). It does not read
  `socket` in herdr-core's `config.toml`: export `HC_SOCKET` with that
  path instead.
- For Codex's chat, Codex must run without its background server, which
  holds the sessions of all its terminals. The app starts it as
  `codex --no-daemon` (also a `run` of yours for Codex in the Herdr app's
  `programs.json` needs the flag), which needs Codex 0.156.0 or newer; one you start
  yourself needs that flag too, or
  `daemon_auto_start = false` under `[features]` in Codex's
  `config.toml` (it takes effect once no Codex server runs).
- The app starts OpenCode as plain `opencode`, on its background
  service, as herdr and the Herdr app do. OpenCode's chat needs OpenCode
  2.2.0 or newer and reads the session through `opencode` itself, found
  on the PATH of SSH commands or in `~/.opencode/bin`, on a server of
  its own that leaves the background service alone: each read takes the
  computer about a second, every few seconds while the agent works. The
  chat learns of a session once it runs: after `/new`, or after you
  switch to an older session that is idle, it shows the session before
  until your next prompt there.
- Optional: `mosh-server` for mosh terminals, Tailscale for Tailscale SSH.

## Install

shellherd is not on Google Play. Download `shellherd.apk` from the
[latest release](https://github.com/vampik33/shellherd/releases/latest) and
open it on the phone; Android asks you to allow installs from the browser or
file manager you opened it with. A newer APK installs over the old one and
keeps your hosts and keys.

Every release is signed with the same key. To check an APK before you install
it, compare its certificate with this SHA-256
(`apksigner verify --print-certs shellherd.apk`):

```text
f4ba4f8c2b4bc3779b32569971dae1d9c4a88071418e92adccfafe90be2a5654
```

## Security

Private keys and passwords are stored on the phone, encrypted with a key in
the Android Keystore, and the app's data is left out of Android backups.
Private keys never leave the phone; a password goes only to the server you
log in to, once its key matches the one you trusted.
[SECURITY.md](SECURITY.md) has the details and how to report a vulnerability.

## Development

### Build

Use the Flutter version that CI pins (`flutter-version` in
[.github/workflows/ci.yml](.github/workflows/ci.yml)).

Linux desktop, on Ubuntu:

```sh
sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev libsecret-1-dev
flutter run -d linux
```

If the first Linux build failed (for example, without libsecret), it cached
the wrong install prefix: delete `build/linux` and build again.

Android needs the Android SDK (platform 36, build-tools 36, NDK 28.2.13676358)
and JDK 17 or newer; `flutter doctor` lists what is missing.

### Test

CI runs these two on every pull request; both must pass:

```sh
flutter analyze
flutter test --exclude-tags herdr,hc,sshd,docker,opencode   # offline tests only
```

Plain `flutter test` also runs the live tests, which start a throwaway sshd,
herdr server, herdr-core or Docker container, or a real OpenCode in a
throwaway profile against a stand-in model endpoint (tags in
[dart_test.yaml](dart_test.yaml)). A test whose program is missing skips
itself. The Docker tests need Docker and the password and Tailscale login
tests need paramiko:

```sh
sudo apt install docker.io python3-paramiko
sudo usermod -aG docker $USER   # gives root-equivalent access
```

Until you log in again, a shell without the docker group runs the suite as
`sg docker -c "flutter test"`.

`.claude/skills/verify/verify.sh` runs what fits the change: the pair above,
the live tests in a bubblewrap sandbox, and the Linux app itself from
`main()` under Xvfb (see its `SKILL.md`). Besides the packages above it needs:

```sh
sudo apt install bubblewrap xvfb xauth dbus gnome-keyring python3-dbus python3-gi imagemagick jq
```

On Ubuntu 24.04 (`kernel.apparmor_restrict_unprivileged_userns=1`) bwrap also
needs an AppArmor profile that lets `/usr/bin/bwrap` use user namespaces.

### Contributing

- Work on a branch and open a pull request; pull requests are merged with
  merge commits.
- Commit subjects are short imperative sentences ("Find the hc socket where
  hc puts it"). A version bump is its own commit, "Bump the version to
  X.Y.Z+N", in `pubspec.yaml`.
- The repository is public: no secrets, home paths, email addresses or IP
  addresses in tracked files.

### Release

Release builds are signed with the key named in `android/key.properties`
(gitignored, as is the keystore). Without it, `flutter build apk --release`
stops.

```properties
storeFile=<absolute path to the .jks>
storePassword=...
keyAlias=...
keyPassword=...
```

1. Merge the version bump to main, then build from that commit on a clean
   tree (the last command must print nothing):

   ```sh
   git switch main && git pull --ff-only && git status --short
   ```

2. Build the APK and print its signing certificate (`apksigner` is in the
   Android SDK's build-tools):

   ```sh
   flutter build apk --release
   apksigner verify --print-certs build/app/outputs/flutter-apk/app-release.apk
   ```

3. Check that the certificate SHA-256 matches the one under
   [Install](#install). An APK signed with another key does not install over
   the previous release.
4. Tag the commit you built (`git rev-parse HEAD`), not whatever main is
   then, with an annotated tag `vX.Y.Z` (no `+N`) whose message is
   "shellherd X.Y.Z", and push it.
5. Make a GitHub release from the tag, named "shellherd X.Y.Z", with the APK
   as its only asset, `shellherd.apk`. The notes start with
   "Covers X.Y.Z (#PR)" and end with an Install section that says which
   release's key signed it.

## License

MIT, see [LICENSE](LICENSE). The bundled fonts, Geist and JetBrains Mono, are
under the SIL Open Font License 1.1 (`assets/fonts`).
