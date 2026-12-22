#!/usr/bin/env bash
# shellherd verify: the checks to run before committing a change.
#
#   .claude/skills/verify/verify.sh [auto|quick|full|run|apk|bump|release|self-test]...
#   .claude/skills/verify/verify.sh --pick <path>...     print what auto picks, run nothing
#
#   quick      flutter analyze; flutter test without the live tags (what CI runs)
#   full       flutter analyze; every test but Docker's in the sandbox; the Docker tests;
#              isolation and leftover checks
#   run        integration_test/run_test.dart: the real app from main() on the Linux desktop
#              under Xvfb in the sandbox, with a private session bus, keyring and
#              notification server; then its files, logs and screenshots are inspected
#   apk        flutter build apk --debug (compile check only)
#   bump       a version-only change: +N is the last tag's N plus 1, X.Y.Z went up, no tag
#   release    explicit only: the release APK, its signature and the GitHub release
#   self-test  tests/pick_test.sh: auto's picks, bump and the hygiene rules
#   auto       picks from the change (see SKILL.md); the default
#
# "Changed" = git diff against VERIFY_BASE (default: the merge base with origin/main) plus
# untracked files. Every run starts with setup (lock, base), deps, hygiene and pub; self-test,
# when picked, runs between hygiene and pub.
# One PASS/FAIL line per step; the first FAIL stops the run with the tail of that step's log.
# Exit 0 only when every step passed. Logs and evidence: build/verify/.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
self="$here/verify.sh"
repo="$(cd "$here/../../.." && pwd -P)"
out="$repo/build/verify"
uid="$(id -u)"
app_id=io.github.vampik33.shellherd
live_tags='herdr|hc|sshd|docker|opencode'

# The user's own herdr and herdr-core sessions, keyring and app data, and Claude Code's,
# Codex's and OpenCode's files (sessions, transcripts, commands, skills): hidden in the sandbox. The box has
# its own pid namespace, so a test agent's pid can be that of one of the user's sessions.
masks=()
for d in "$HOME/.config/herdr" "${XDG_CONFIG_HOME:-$HOME/.config}/herdr" \
  "$HOME/.config/herdr-core" "${XDG_CONFIG_HOME:-$HOME/.config}/herdr-core" \
  "$HOME/.local/state/herdr" "${XDG_STATE_HOME:-$HOME/.local/state}/herdr" \
  "$HOME/.local/state/herdr-core" "${XDG_STATE_HOME:-$HOME/.local/state}/herdr-core" \
  "$HOME/.local/share/keyrings" "${XDG_DATA_HOME:-$HOME/.local/share}/keyrings" \
  "${XDG_DATA_HOME:-$HOME/.local/share}/$app_id" \
  "$HOME/.claude" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" \
  "$HOME/.codex" "${CODEX_HOME:-$HOME/.codex}" "$HOME/.agents" \
  "$HOME/.config/opencode" "${XDG_CONFIG_HOME:-$HOME/.config}/opencode" \
  "$HOME/.local/share/opencode" "${XDG_DATA_HOME:-$HOME/.local/share}/opencode" \
  "$HOME/.local/state/opencode" "${XDG_STATE_HOME:-$HOME/.local/state}/opencode" \
  "$HOME/.cache/opencode" "${XDG_CACHE_HOME:-$HOME/.cache}/opencode"; do
  [[ " ${masks[*]} " == *" $d "* ]] || masks+=("$d")
done

# ---------------------------------------------------------------- helpers

child=""
docker_run="" # the label value of this run's Docker containers, while they may exist
cleanup() {
  local i ids
  if [ -n "$child" ]; then
    kill -TERM -- "-$child" 2>/dev/null || kill -TERM "$child" 2>/dev/null
    for ((i = 0; i < 50; i++)); do
      kill -0 "$child" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$child" 2>/dev/null
    child=""
  fi
  if [ -n "$docker_run" ]; then
    if ! ids=$(docker ps -aq --filter "label=shellherd-test-run=$docker_run" 2>/dev/null); then
      echo "NOTE docker ps failed: remove this run's containers by hand (label shellherd-test-run=$docker_run)"
    elif [ -n "$ids" ]; then
      # shellcheck disable=SC2086 # one container id per word
      docker rm -f $ids >/dev/null 2>&1 &&
        echo "NOTE removed Docker containers of this run: $(tr '\n' ' ' <<<"$ids")" ||
        echo "NOTE docker rm failed: remove this run's containers by hand (label shellherd-test-run=$docker_run)"
    fi
    docker_run=""
  fi
  return 0
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# The tests of a flutter --file-reporter json file: $2 = failed | skipped.
tests_in() {
  jq -rs --arg what "$2" '
    (map(select(.type == "testStart") | {key: (.test.id | tostring), value: .test.name})
      | from_entries) as $names
    | map(select(.type == "testDone" and (.hidden | not)
        and (if $what == "skipped" then .skipped else .result != "success" end)))
    | .[] | $names[.testID | tostring]' "$1" 2>/dev/null
}

# Why a flutter test step failed, as one line: the first exception the test framework
# caught (its log, $1), else the first error its --file-reporter json ($2) holds.
first_error() {
  local why
  why=$(awk '/was thrown (running a test|while running async test code)/ { on = 1; next }
    on && /^$/ { exit } on { printf "%s ", $0 }' "$1" 2>/dev/null)
  [ -n "$why" ] || why=$(jq -rs 'map(select(.type == "error")) | .[0].error // empty | split("\n")
    | map(select(length > 0)) | .[0:3] | join(" ")' "$2" 2>/dev/null)
  printf '%s\n' "$why" | cut -c1-600
}

fail() { # $1 = step, $2 = log, $3 = why
  local json="$out/$1.json" names
  echo "FAIL $1: $3"
  if [ -s "$2" ]; then
    echo "---- last 40 lines of $2"
    tail -n 40 "$2"
  fi
  if [ -s "$json" ]; then
    names=$(tests_in "$json" failed | head -n 30)
    [ -n "$names" ] && printf '%s\n' "---- failed tests" "$names"
  fi
  exit 1
}

passed() { echo "PASS $1 ($((SECONDS - $2))s)"; } # $1 = step, $2 = its start time

# Runs a command in its own process group (the trap kills it), output to $out/<name>.log.
run_step() { # $1 = name, rest = command; returns its exit code
  local name="$1" rc
  shift
  setsid "$@" >"$out/$name.log" 2>&1 </dev/null &
  child=$!
  wait "$child"
  rc=$?
  child=""
  return "$rc"
}

# A flutter test step: FAIL names how many failed and the first error.
flutter_step() { # $1 = name, rest = command (writes $out/<name>.json)
  local name="$1" t0=$SECONDS why n
  rm -f "$out/$name.json"
  if ! run_step "$@"; then
    why=$(first_error "$out/$name.log" "$out/$name.json")
    n=$(tests_in "$out/$name.json" failed | grep -c .)
    fail "$name" "$out/$name.log" "$n failed${why:+: $why}"
  fi
  passed "$name" "$t0"
}

need() { # $1 = step, rest = programs
  local step="$1" t
  shift
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || fail "$step" /dev/null "$t not found on PATH"
  done
}

# ---------------------------------------------------------------- the sandbox

# The listening Unix sockets of the host that the box would still show: those with a path,
# resolved, outside /tmp, /run and the masks (which the box replaces) or in the checkout
# (bound back in, also under /tmp), and reachable by this user, such as a herdr-core whose
# config moves its socket. A socket with a path crosses a network namespace. One per line.
# Not found: a socket bound by a relative path, or one whose path has a newline.
host_sockets() {
  local p r m
  awk '$4 == "00010000" && $8 ~ "^/" {
    p = $0; for (i = 0; i < 7; i++) sub(/^ *[^ ]+ +/, "", p); print p }' /proc/net/unix |
    while IFS= read -r p; do
      r=$(realpath -e -- "$p" 2>/dev/null) && [ -S "$r" ] || continue
      case "$r" in "$repo"/*) ;; /tmp/* | /run/*) continue ;; esac
      for m in "${masks[@]}"; do
        case "$r" in "$m"/* | "$(realpath -m -- "$m")"/*) continue 2 ;; esac
      done
      printf '%s\n' "$r"
    done | sort -u
}

# Runs a command in a bubblewrap sandbox: no network (and --tmpfs /run hides the Unix
# sockets that cross a network namespace; /dev/null goes over the host's other ones),
# own pid namespace killed with this script, private /tmp, /run and /run/user/<uid>, the
# user's herdr, herdr-core, keyring and app data hidden. The gid inside is the tty
# group's, so a pty from the private devpts needs no chown (sshd fails without it).
box() {
  local tty_gid d v s sockets
  local -a args unset=(-u DBUS_SESSION_BUS_ADDRESS -u DISPLAY -u WAYLAND_DISPLAY -u SSH_AUTH_SOCK)
  tty_gid=$(getent group tty | cut -d: -f3)
  args=(--unshare-user --gid "${tty_gid:-5}" --unshare-net --unshare-pid --die-with-parent
    --dev-bind / / --proc /proc --dev /dev --tmpfs /dev/shm --tmpfs /tmp --tmpfs /run
    --dir /run/shellherd-verify-box --perms 0700 --dir "/run/user/$uid")
  for d in "${masks[@]}"; do
    [ -d "$d" ] && args+=(--perms 0700 --tmpfs "$d")
  done
  args+=(--bind "$repo" "$repo" --chdir "$repo") # a checkout under /tmp stays visible
  sockets=$(host_sockets)
  while IFS= read -r s; do
    [ -z "$s" ] || args+=(--ro-bind /dev/null "$s")
  done <<<"$sockets"
  for v in $(compgen -e); do
    case "$v" in HC_*) unset+=(-u "$v") ;; esac
  done
  exec env "${unset[@]}" XDG_RUNTIME_DIR="/run/user/$uid" SHELLHERD_VERIFY_SOCKETS="$sockets" \
    bwrap "${args[@]}" -- "$@"
}

# Inside the box: what must hold before anything runs there.
box_check() {
  local p
  [ -d /run/shellherd-verify-box ] || { echo "REASON: no box marker"; exit 1; }
  [ -z "$(ls -A "/run/user/$uid")" ] || { echo "REASON: /run/user/$uid is not empty"; exit 1; }
  for p in "${masks[@]}"; do
    [ -d "$p" ] || continue
    [ -z "$(ls -A "$p")" ] || { echo "REASON: $p is visible"; exit 1; }
  done
  [ ! -e /run/docker.sock ] || { echo "REASON: /run/docker.sock is visible"; exit 1; }
  local n=0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ ! -S "$p" ] || { echo "REASON: the host's socket $p is visible"; exit 1; }
    n=$((n + 1))
  done <<<"${SHELLHERD_VERIFY_SOCKETS:-}"
  if timeout 5 bash -c 'exec 3<>/dev/tcp/192.0.2.1/80' 2>/dev/null; then
    echo "REASON: an outside address answered"
    exit 1
  fi
  echo "box: marker, empty /run/user/$uid, ${#masks[@]} masks checked, $n host sockets covered, no docker socket, no network"
}

# Inside the box, under xvfb-run and dbus-run-session: the run test.
box_session() {
  local notifier
  python3 -B "$here/notifications.py" "$SHELLHERD_VERIFY_OUT/notify.log" &
  notifier=$!
  gdbus wait --session --timeout 10 org.freedesktop.Notifications ||
    { echo "REASON: notifications.py did not take the bus name"; exit 1; }
  kill -0 "$notifier" || { echo "REASON: notifications.py exited"; exit 1; }
  printf pw | gnome-keyring-daemon --unlock --components=secrets >/dev/null ||
    { echo "REASON: gnome-keyring-daemon did not start"; exit 1; }
  flutter test --no-pub -d linux --file-reporter "json:$out/run.json" integration_test/run_test.dart
}

case "${1:-}" in
  __box) shift; box "$@" ;;
  __box_check) box_check; exit 0 ;;
  __box_run)
    export XDG_DATA_HOME="$out/run/data" SHELLHERD_VERIFY_OUT="$out/run" NO_AT_BRIDGE=1
    exec xvfb-run -a -s '-screen 0 1280x900x24' dbus-run-session -- bash "$self" __box_session ;;
  __box_session) box_session; exit $? ;;
esac

# ---------------------------------------------------------------- pure checks (dry modes)

# Which tiers auto picks for the changed paths on stdin. A pubspec.yaml whose diff is only
# its version line comes as "pubspec.yaml#version". Prints one line of tiers ("" = none).
pick() {
  local f n=0 version="" other="" full="" run="" apk="" self_test=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n + 1))
    case "$f" in
      pubspec.yaml#version) version=1 ;;
      *.md | LICENSE | .claude/rules/*) ;;
      .claude/skills/verify/*) other=1 full=1 run=1 self_test=1 ;;
      lib/*) other=1 full=1 run=1 ;;
      pubspec.yaml | pubspec.lock) other=1 full=1 run=1 apk=1 ;;
      test/support/* | dart_test.yaml) other=1 full=1 ;;
      test/*)
        other=1
        # A live test (or one that is gone, so its tags are unknown) needs full.
        if [ ! -f "$repo/$f" ] || grep -qE "^@Tags\(.*['\"]($live_tags)['\"]" "$repo/$f"; then full=1; fi
        ;;
      integration_test/* | linux/* | assets/*) other=1 run=1 ;;
      android/*) other=1 apk=1 ;;
      *) other=1 ;;
    esac
  done
  if [ "$n" -eq 0 ]; then
    echo "full run"
  elif [ -z "$other" ]; then
    echo "${version:+bump}"
  else
    echo "$(if [ -n "$full" ]; then echo full; else echo quick; fi)${run:+ run}${apk:+ apk}${version:+ bump}${self_test:+ self-test}"
  fi
}

# The global git email, read once: nothing verify.sh prints may show it.
global_email=$(git config --global user.email 2>/dev/null || true)

# Stdin with the global git email masked.
mask_global() {
  awk -v g="$(tr '[:upper:]' '[:lower:]' <<<"$global_email")" '{
    s = $0; out = ""
    while (g != "" && (i = index(tolower(s), g)) > 0) {
      out = out substr(s, 1, i - 1) "<the global git email>"
      s = substr(s, i + length(g))
    }
    print out s
  }'
}

# Added lines on stdin; prints each rule an added line breaks, with the line (never the
# global git email itself). Exit 1 when one does. 10.0.0.2 is the one fixture address
# (test/ssh/stores_test.dart); loopback and the documentation ranges are allowed.
hygiene_lines() {
  local tmp masked global="$global_email" bad=0
  tmp=$(mktemp)
  cat >"$tmp"
  # The rules below read the lines with the global git email masked, so that none prints it.
  masked=$(mktemp)
  mask_global <"$tmp" >"$masked"
  grep -nE '/(home|Users)/[A-Za-z0-9._-]{2,}/' "$masked" | cut -c1-200 | sed 's/^/home path: line /' | grep . && bad=1
  # Each run of digit groups joined by dots, so that one address cannot hide the next.
  grep -noE '[0-9]+(\.[0-9]+)*' "$masked" | grep -E '^[0-9]+:([0-9]{1,3}\.){3}[0-9]{1,3}$' | sed 's/:/ /' |
    grep -vE ' (127\.[0-9.]+|0\.0\.0\.0|192\.0\.2\.[0-9]+|198\.51\.100\.[0-9]+|203\.0\.113\.[0-9]+|255\.255\.255\.[0-9]+|10\.0\.0\.2)$' |
    sed 's/^/IPv4 address: line /' | grep . && bad=1
  grep -noE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$masked" |
    grep -vE '@openssh\.com$|\.example$|@example\.(com|org|net)$' |
    sed 's/^/email address: line /' | grep . && bad=1
  if [ -n "$global" ] && grep -qiF "$global" "$tmp"; then
    echo "the global git email: line $(grep -niF "$global" "$tmp" | cut -d: -f1 | head -n 1) (not shown)"
    bad=1
  fi
  rm -f "$tmp" "$masked"
  return "$bad"
}

# $1 = new version (X.Y.Z+N), $2 = last tag's version (X.Y.Z+N), $3 = 1 when tag vX.Y.Z
# exists. Prints the problem and returns 1, or prints nothing.
bump_check() {
  local new="$1" last="$2" tagged="${3:-}"
  [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$ ]] || { echo "version $new is not X.Y.Z+N"; return 1; }
  [[ "$last" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$ ]] || { echo "the last tag's version $last is not X.Y.Z+N"; return 1; }
  [ "${new#*+}" -eq "$((${last#*+} + 1))" ] ||
    { echo "build number ${new#*+} is not the last tag's ${last#*+} plus 1"; return 1; }
  if [ "${new%+*}" = "${last%+*}" ] || [ "$(printf '%s\n' "${new%+*}" "${last%+*}" | sort -V | tail -n 1)" != "${new%+*}" ]; then
    echo "${new%+*} is not greater than the last tag's ${last%+*}"
    return 1
  fi
  [ -z "$tagged" ] || { echo "tag v${new%+*} already exists"; return 1; }
}

# The lines of the app's own log (debugPrint; run_test.dart writes it to app.log) that a run
# may write: extended regexes, each matched against a whole line. Every other line of app.log
# fails run-inspect, since the app logs only what went wrong. Add one only for a line the run
# causes on purpose, with why.
app_log_allowed=()

# Prints each line of the app log $1 that app_log_allowed does not allow; exit 1 when there
# is one, or when the log is missing or cannot be read (run_test.dart makes it before main()).
app_log_failures() {
  local text line rule ok bad=0
  [ -f "$1" ] || { echo "no app log at $1"; return 1; }
  text=$(cat -- "$1") || { echo "cannot read $1"; return 1; }
  [ -n "$text" ] || return 0
  while IFS= read -r line; do
    ok=""
    for rule in ${app_log_allowed[@]+"${app_log_allowed[@]}"}; do
      if [[ "$line" =~ ^($rule)$ ]]; then
        ok=1
        break
      fi
    done
    [ -n "$ok" ] || { printf '%s\n' "$line"; bad=1; }
  done <<<"$text"
  return "$bad"
}

case "${1:-}" in
  --pick)
    shift
    printf '%s\n' "$@" | pick | sed 's/^/tiers: /'
    exit 0 ;;
  --hygiene-lines) hygiene_lines; exit $? ;;
  --bump-check) shift; bump_check "$@"; exit $? ;;
  --app-log) app_log_failures "$2"; exit $? ;;
esac

# ---------------------------------------------------------------- tiers and setup

tiers=()
for a in "$@"; do
  case "$a" in
    auto | quick | full | run | apk | bump | release | self-test) tiers+=("$a") ;;
    -h | --help) sed -n '2,23p' "$self" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: verify.sh [auto|quick|full|run|apk|bump|release|self-test]... | --pick <path>..." >&2; exit 2 ;;
  esac
done
[ ${#tiers[@]} -eq 0 ] && tiers=(auto)
if [ ${#tiers[@]} -gt 1 ] && [[ " ${tiers[*]} " == *" auto "* ]]; then
  echo "auto picks the tiers itself: give auto alone" >&2
  exit 2
fi

cd "$repo" || exit 2
mkdir -p "$out"
for v in $(compgen -e); do
  case "$v" in HC_*) unset "$v" ;; esac # never reach the user's own herdr-core
done

command -v flock >/dev/null 2>&1 || fail setup /dev/null "flock not found on PATH"
exec 9>"$out/.lock"
flock -n 9 || fail setup /dev/null "another verify.sh is running in this checkout ($out/.lock)"

if [ -n "${VERIFY_BASE:-}" ]; then
  base=$(git rev-parse --verify --quiet "$VERIFY_BASE^{commit}") ||
    fail setup /dev/null "VERIFY_BASE=$VERIFY_BASE is not a commit"
else
  base=$(git merge-base HEAD origin/main 2>/dev/null) ||
    fail setup /dev/null "no merge base with origin/main: git fetch origin main, or set VERIFY_BASE"
fi
diffed=$(git diff --name-only "$base" --) || fail setup /dev/null "git diff against $base failed"
untracked=$(git ls-files --others --exclude-standard) || fail setup /dev/null "git ls-files failed"
changed=$(printf '%s\n' "$diffed" "$untracked" | sed '/^$/d' | sort -u)
echo "changed since ${base:0:12}: $(grep -c . <<<"$changed") files"
both=$(comm -12 <(git diff --name-only --cached | sort) <(git diff --name-only | sort))
[ -n "$both" ] && echo "NOTE staged and unstaged changes in: $(tr '\n' ' ' <<<"$both")(the working tree is what gets checked)" | mask_global

version_only=""
if grep -qx pubspec.yaml <<<"$changed"; then
  # The changed lines of pubspec.yaml other than its version (none: a version-only change).
  others=$(git diff -U0 "$base" -- pubspec.yaml | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' | grep -vE '^[+-]version: ')
  [ -n "$others" ] || version_only=1
fi
if [ "${tiers[*]}" = auto ]; then
  # shellcheck disable=SC2001 # one changed path per line, anchored
  picked=$(sed "s/^pubspec\.yaml\$/pubspec.yaml${version_only:+#version}/" <<<"$changed" | pick)
  read -r -a tiers <<<"$picked"
  echo "tier: ${tiers[*]:-none (docs only)}"
elif [ -n "$version_only" ] && [[ " ${tiers[*]} " != *" bump "* ]]; then
  echo "NOTE pubspec.yaml changed only its version: the bump tier checks it"
fi
want() { [[ " ${tiers[*]} " == *" $1 "* ]]; }

# ---------------------------------------------------------------- hygiene

t0=$SECONDS
email=$(git config --local user.email) ||
  fail hygiene /dev/null "no repo-local user.email: set the project identity with git config --local"
git config --local user.name >/dev/null || fail hygiene /dev/null "no repo-local user.name"
while read -r author committer sha; do
  [ "$author" = "$email" ] && [ "$committer" = "$email" ] ||
    fail hygiene /dev/null "commit $sha is not authored and committed with the repo-local identity"
done < <(git log --format='%ae %ce %h' "$base..HEAD")
: >"$out/hygiene.log"
while IFS= read -r f; do
  if [ -z "$f" ] || [ "$f" = pubspec.lock ] || [ ! -f "$f" ] || ! grep -Iq . "$f"; then continue; fi # gone or binary
  if grep -qxF "$f" <<<"$untracked"; then
    cat "$f"
  else
    git diff -U0 --no-color "$base" -- "$f" | grep -E '^\+' | grep -vE '^\+\+\+ ' | cut -c2-
  fi | hygiene_lines | F="$(mask_global <<<"$f")" awk '{ print ENVIRON["F"] ": " $0 }' >>"$out/hygiene.log"
done <<<"$changed"
[ ! -s "$out/hygiene.log" ] ||
  fail hygiene "$out/hygiene.log" "an added line breaks the public-repo rules (README, Contributing)"
passed hygiene "$t0"

# Docs only: the hygiene above is all there is to check.
if [ ${#tiers[@]} -eq 0 ]; then
  echo "verify: nothing more to check (docs only)"
  exit 0
fi

# ---------------------------------------------------------------- deps

t0=$SECONDS
need deps git flutter jq setsid timeout ss
if want full || want run; then
  need deps bwrap getent
  bwrap --unshare-user --unshare-net --dev-bind / / true >"$out/deps.log" 2>&1 ||
    fail deps "$out/deps.log" "bwrap --unshare-net failed: on Ubuntu 24.04 (kernel.apparmor_restrict_unprivileged_userns=1) bwrap needs an AppArmor profile that allows it user namespaces (on this machine /etc/apparmor.d/codex-bwrap)"
  need deps sshd hc python3
fi
if want full; then
  need deps herdr mosh-server fish docker
  python3 -c 'import paramiko' 2>/dev/null || fail deps /dev/null "python3 paramiko not found (apt install python3-paramiko)"
  timeout 20 docker info >"$out/deps.log" 2>&1 ||
    fail deps "$out/deps.log" "docker does not answer, and the Docker tests need it (a shell without the docker group: sg docker -c '.claude/skills/verify/verify.sh full')"
fi
if want run; then
  need deps xvfb-run Xvfb xauth dbus-run-session gdbus gnome-keyring-daemon import identify
  python3 -c 'import dbus, gi; from gi.repository import GLib' 2>/dev/null ||
    fail deps /dev/null "python3 dbus and gi not found (apt install python3-dbus python3-gi)"
fi
if want release; then
  need deps gh sha256sum
fi
passed deps "$t0"

# ---------------------------------------------------------------- steps

if want self-test; then
  t0=$SECONDS
  run_step self-test bash "$here/tests/pick_test.sh" || fail self-test "$out/self-test.log" "tests/pick_test.sh failed"
  passed self-test "$t0"
fi

t0=$SECONDS
run_step pub flutter pub get --enforce-lockfile || fail pub "$out/pub.log" "flutter pub get --enforce-lockfile failed"
passed pub "$t0"

analyze() {
  local t0=$SECONDS
  run_step analyze flutter analyze ||
    fail analyze "$out/analyze.log" "$(grep -cE '^ *(error|warning|info) ' "$out/analyze.log") issue(s)"
  passed analyze "$t0"
}

if want quick || want full || want bump; then
  analyze
fi

if want bump; then
  t0=$SECONDS
  last_tag=$(git tag --list 'v[0-9]*' --sort=-v:refname | head -n 1)
  [ -n "$last_tag" ] || fail bump /dev/null "no vX.Y.Z tag here: git fetch --tags"
  new=$(sed -n 's/^version: *//p' pubspec.yaml)
  last=$(git show "$last_tag:pubspec.yaml" | sed -n 's/^version: *//p')
  tagged=""
  git rev-parse -q --verify "refs/tags/v${new%+*}" >/dev/null && tagged=1
  why=$(bump_check "$new" "$last" "$tagged") || fail bump /dev/null "$why (last tag $last_tag)"
  passed bump "$t0"
fi

if want quick; then
  flutter_step test flutter test --no-pub -x "${live_tags//|/,}" --file-reporter "json:$out/test.json"
fi

# The user's own herdr-core (the process listening on its default.sock, not the test cores
# that parallel sessions start), that socket and the real app data: unchanged by a run.
appdata="${XDG_DATA_HOME:-$HOME/.local/share}/$app_id"
isolation_state() {
  local sock="/run/user/$uid/herdr-core/default.sock"
  echo "default.sock server: $(ss -xlpnH 2>/dev/null | grep -F " $sock " | grep -oE 'pid=[0-9]+' | sort -u | tr '\n' ' ')"
  echo "default.sock inode: $(stat -c %i "$sock" 2>/dev/null || echo none)"
  echo "app data: $(find "$appdata" -printf '%P %s %T@\n' 2>/dev/null | sort | md5sum | cut -c1-12)"
}
isolation_before=$(isolation_state)

sandbox_step() {
  local t0=$SECONDS why
  if ! run_step sandbox bash "$self" __box bash "$self" __box_check; then
    why=$(grep '^REASON: ' "$out/sandbox.log" | tail -n 1 | sed 's/^REASON: //')
    fail sandbox "$out/sandbox.log" "${why:-the sandbox did not start: $(tail -n 1 "$out/sandbox.log")}"
  fi
  passed sandbox "$t0"
}

isolation_step() {
  local t0=$SECONDS now
  now=$(isolation_state)
  [ "$now" = "$isolation_before" ] ||
    fail isolation /dev/null "the user's state changed: before: $(tr '\n' ';' <<<"$isolation_before") after: $(tr '\n' ';' <<<"$now")"
  passed isolation "$t0"
}

if want full; then
  sandbox_step
  flutter_step test-all bash "$self" __box flutter test --no-pub -x docker --file-reporter "json:$out/test-all.json"
  while IFS= read -r s; do
    [ -n "$s" ] && echo "NOTE skipped: $s"
  done < <(tests_in "$out/test-all.json" skipped)
  # DockerSshd labels its containers with this run's id, so another session's Docker tests
  # running at the same time never count here.
  # A failed or interrupted run removes them on exit (cleanup).
  run_id="verify-$$-$(date +%s%N)"
  docker_run="$run_id"
  flutter_step test-docker env SHELLHERD_TEST_RUN="$run_id" flutter test --no-pub -t docker --file-reporter "json:$out/test-docker.json"
  t0=$SECONDS
  new=$(docker ps -aq --filter "label=shellherd-test-run=$run_id" 2>&1) ||
    fail leftovers /dev/null "docker ps failed, so leftovers are unknown: $new"
  [ -z "$new" ] || fail leftovers /dev/null "Docker containers of this run (label shellherd-test-run=$run_id) left behind: $(tr '\n' ' ' <<<"$new")"
  docker_run=""
  passed leftovers "$t0"
  isolation_step
fi

if want run; then
  sandbox_step
  t0=$SECONDS
  rm -rf "$out/run" "$out/run.json"
  mkdir -p "$out/run/shots"
  if ! run_step run bash "$self" __box bash "$self" __box_run; then
    why=$(grep '^REASON: ' "$out/run.log" | tail -n 1 | sed 's/^REASON: //')
    if [ -z "$why" ] && ! grep -q '^✓ Built build/linux' "$out/run.log"; then
      why="the Linux build failed"
    fi
    [ -n "$why" ] || why=$(first_error "$out/run.log" "$out/run.json")
    fail run "$out/run.log" "${why:-exit code without a test error}"
  fi
  passed run "$t0"

  t0=$SECONDS
  data="$out/run/data/$app_id"
  # sshbox was removed in the run; hosts-after-form.json is hosts.json as the form left it.
  [ "$(jq -r '[.hosts[].label] | sort | join(" ")' "$data/hosts.json" 2>/dev/null)" = "hcbox" ] ||
    fail run-inspect /dev/null "hosts.json does not hold exactly hcbox: $(head -c 300 "$data/hosts.json" 2>/dev/null)"
  [ "$(jq -r '[.hosts[].label] | sort | join(" ")' "$out/run/hosts-after-form.json" 2>/dev/null)" = "hcbox sshbox" ] ||
    fail run-inspect /dev/null "hosts-after-form.json does not hold exactly hcbox and sshbox: $(head -c 300 "$out/run/hosts-after-form.json" 2>/dev/null)"
  secret='PRIVATE KEY|BEGIN OPENSSH|"(password|pem|privateKey)"'
  if grep -qiE "$secret" "$data"/*.json "$data"/snapshots/*.json "$out/run/hosts-after-form.json"; then
    fail run-inspect /dev/null "key material in $(grep -liE "$secret" "$data"/*.json "$data"/snapshots/*.json "$out/run/hosts-after-form.json" | tr '\n' ' ')"
  fi
  # The lists of hcbox's last herdr screen: the lists' fields, no agent session.
  jq -e '.v == 1 and (.snapshot.workspaces | length) > 0' "$data/snapshots/hcbox.json" >/dev/null 2>&1 ||
    fail run-inspect /dev/null "snapshots/hcbox.json is missing or holds no spaces: $(head -c 300 "$data/snapshots/hcbox.json" 2>/dev/null)"
  if grep -q 'agent_session' "$data"/snapshots/*.json; then
    fail run-inspect /dev/null "a saved snapshot holds an agent session"
  fi
  port=$(jq -r '.hosts[0].port' "$data/hosts.json")
  jq -e --arg k "127.0.0.1:$port" '.[$k].type == "ssh-ed25519"' "$data/known_hosts.json" >/dev/null 2>&1 ||
    fail run-inspect /dev/null "known_hosts.json has no ssh-ed25519 entry for the test sshd (127.0.0.1:$port)"
  if grep -hE 'EXCEPTION CAUGHT|Unhandled|SecretStoreException' "$out/run.log" "$out/run/app.log" >"$out/run-inspect.log" 2>/dev/null; then
    fail run-inspect "$out/run-inspect.log" "the app logged an exception"
  fi
  app_log_failures "$out/run/app.log" >"$out/run-inspect.log" ||
    fail run-inspect "$out/run-inspect.log" "app.log is missing or unreadable, or the app logged a failure (verify.sh's app_log_allowed lists the lines a run may write)"
  shots=0
  for f in "$out"/run/shots/*.png; do
    [ -f "$f" ] || continue
    shots=$((shots + 1))
    colours=$(identify -format '%k' "$f" 2>/dev/null || echo 0)
    [ "$colours" -ge 100 ] || fail run-inspect /dev/null "$f has $colours colours: the app drew nothing"
  done
  [ "$shots" -eq 7 ] || fail run-inspect /dev/null "$shots screenshots in $out/run/shots, expected 7"
  passed run-inspect "$t0"
  isolation_step
  echo "run: evidence in $out/run/ (shots/, notify.log, app.log, data/, claude/, codex/)"
fi

if want apk; then
  t0=$SECONDS
  gradle_before=$(pgrep -u "$uid" -f 'GradleDaemon|KotlinCompileDaemon' | sort)
  # No Gradle or Kotlin daemon stays behind (a later --stop would hit other sessions' too).
  GRADLE_OPTS="-Dorg.gradle.daemon=false -Dorg.gradle.project.kotlin.compiler.execution.strategy=in-process ${GRADLE_OPTS:-}" \
    run_step apk flutter build apk --debug || fail apk "$out/apk.log" "flutter build apk --debug failed"
  new=$(comm -13 <(echo "$gradle_before") <(pgrep -u "$uid" -f 'GradleDaemon|KotlinCompileDaemon' | sort))
  [ -z "$new" ] || fail apk /dev/null "a Gradle or Kotlin daemon stayed behind: pid $(tr '\n' ' ' <<<"$new")"
  passed apk "$t0"
fi

if want release; then
  t0=$SECONDS
  [ -z "$(git status --porcelain)" ] || fail release /dev/null "the tree is not clean: build from a clean main (README, Release)"
  echo "NOTE release compares with origin/main as last fetched: git fetch first"
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail release /dev/null "HEAD is not origin/main"
  version=$(sed -n 's/^version: *//p' pubspec.yaml)
  name="${version%+*}" code="${version#*+}"
  apk_file=build/app/outputs/flutter-apk/app-release.apk
  [ -f "$apk_file" ] || fail release /dev/null "no $apk_file: flutter build apk --release (README, Release)"
  sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
  tools=$(find "$sdk/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -n 1)
  [ -x "$tools/aapt" ] && [ -x "$tools/apksigner" ] || fail release /dev/null "no aapt and apksigner under $sdk/build-tools"
  badging=$(LC_ALL=C "$tools/aapt" dump badging "$apk_file" | head -n 1)
  [[ "$badging" == *"versionCode='$code'"* && "$badging" == *"versionName='$name'"* ]] ||
    fail release /dev/null "the APK is not $version: $badging"
  jdk=$(jq -r '."jdk-dir" // empty' "${XDG_CONFIG_HOME:-$HOME/.config}/flutter/settings" 2>/dev/null)
  cert=$(JAVA_HOME="${jdk:-${JAVA_HOME:-}}" PATH="${jdk:+$jdk/bin:}$PATH" "$tools/apksigner" verify --print-certs "$apk_file" 2>&1 |
    sed -n 's/^Signer #1 certificate SHA-256 digest: //p')
  want_cert=$(awk '/^## Install/ { i = 1 } i && /^```text/ { getline; print; exit }' README.md)
  [ -n "$cert" ] && [ "$cert" = "$want_cert" ] ||
    fail release /dev/null "the signing certificate SHA-256 is '${cert:-unreadable}', README Install says '$want_cert'"
  slug=$(git remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')
  if gh release view "v$name" --repo "$slug" --json name,assets,body >"$out/release.json" 2>"$out/release.err"; then
    tagged=$(git ls-remote origin "refs/tags/v$name^{}" | cut -f1)
    [ -n "$tagged" ] || fail release /dev/null "release v$name exists, but origin has no annotated tag v$name"
    [ "$tagged" = "$(git rev-parse HEAD)" ] ||
      fail release /dev/null "tag v$name is on ${tagged:0:12}, not on HEAD, the commit built (README, Release step 4)"
    jq -e --arg t "shellherd $name" '.name == $t' "$out/release.json" >/dev/null ||
      fail release "$out/release.json" "the release title is not 'shellherd $name'"
    jq -e '.assets | length == 1 and .[0].name == "shellherd.apk"' "$out/release.json" >/dev/null ||
      fail release "$out/release.json" "the release does not have exactly one asset, shellherd.apk"
    digest="sha256:$(sha256sum "$apk_file" | cut -d' ' -f1)"
    remote=$(jq -r '.assets[0].digest // empty' "$out/release.json")
    if [ -z "$remote" ]; then # older gh has no digest: hash the asset itself
      remote=$(gh release download "v$name" --repo "$slug" -p shellherd.apk -O - 2>"$out/release.err" | sha256sum | cut -d' ' -f1) ||
        fail release "$out/release.err" "could not download shellherd.apk of release v$name"
      remote="sha256:$remote"
    fi
    [ "$remote" = "$digest" ] || fail release /dev/null "shellherd.apk on the release ($remote) is not the local APK ($digest)"
    jq -e --arg c "Covers $name" '(.body | startswith($c)) and (.body | test("(?m)^#+ *Install"))' "$out/release.json" >/dev/null ||
      fail release "$out/release.json" "the notes do not start with 'Covers $name' or have no Install section"
    echo "NOTE release v$name exists: checked against it"
  elif grep -qx 'release not found' "$out/release.err"; then
    # --exit-code: 2 when origin has no such tag; any other failure leaves it unknown.
    git ls-remote --exit-code --tags origin "refs/tags/v$name" >/dev/null 2>"$out/release.err"
    case $? in
      0) fail release /dev/null "tag v$name is already on origin" ;;
      2) ;;
      *) fail release "$out/release.err" "git ls-remote origin failed, so whether tag v$name is there is unknown" ;;
    esac
    if git rev-parse -q --verify "refs/tags/v$name" >/dev/null; then fail release /dev/null "tag v$name already exists here"; fi
    echo "NOTE no release v$name yet: ready to tag and publish (README, Release, steps 4-5)"
  else
    fail release "$out/release.err" "gh release view v$name failed, so whether the release exists is unknown"
  fi
  passed release "$t0"
fi

echo "verify: ${tiers[*]} passed"
