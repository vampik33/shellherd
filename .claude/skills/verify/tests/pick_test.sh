#!/usr/bin/env bash
# Table tests of verify.sh's pure parts: what auto picks, the bump rule, the hygiene rules
# and run-inspect's app log rule, plus the whole tracked tree as one added diff (it must pass
# hygiene).
#   bash .claude/skills/verify/tests/pick_test.sh
set -uo pipefail
v="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/verify.sh"
repo="$(cd "$(dirname "$v")/../../.." && pwd -P)"
failed=0

check() { # $1 = what, $2 = expected, $3 = got
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected '$2', got '$3'"
    failed=1
  fi
}

picks() { # $1 = expected tiers, rest = changed paths
  local want="$1"
  shift
  check "pick $*" "tiers: $want" "$("$v" --pick "$@")"
}

picks "" README.md
picks "" REVIEW.md .claude/rules/herdr.md LICENSE
picks "full run" # no change at all (main after a merge)
picks "bump" pubspec.yaml#version
picks "bump" pubspec.yaml#version CLAUDE.md
picks "full run bump" pubspec.yaml#version lib/main.dart
picks "full run apk" pubspec.yaml
picks "full run apk" pubspec.lock
picks "full run" lib/ssh/host.dart
picks "quick" test/notify/notifier_test.dart
picks "full" test/ui/app_flow_live_test.dart
picks "full" test/herdr/hc_schema_contract_test.dart
picks "full" test/ssh/pam_login_docker_test.dart
picks "full" test/gone_test.dart
picks "full" test/support/poll.dart
picks "full" dart_test.yaml
picks "quick run" integration_test/run_test.dart
picks "quick run" linux/runner/my_application.cc
picks "quick run" assets/fonts/Geist.ttf
picks "quick apk" android/app/src/main/AndroidManifest.xml
picks "quick" .github/workflows/ci.yml analysis_options.yaml
picks "full run self-test" .claude/skills/verify/verify.sh
picks "full run apk" README.md pubspec.yaml android/build.gradle.kts

bump() { # $1 = expected exit code, rest = bump_check arguments
  local want="$1" rc
  shift
  "$v" --bump-check "$@" >/dev/null
  rc=$?
  check "bump $*" "$want" "$rc"
}

bump 0 0.1.15+16 0.1.14+15
bump 0 0.2.0+16 0.1.14+15
bump 0 1.0.0+16 0.9.9+15
bump 0 0.1.10+11 0.1.9+10
bump 1 0.1.15+15 0.1.14+15
bump 1 0.1.15+17 0.1.14+15
bump 1 0.1.14+16 0.1.14+15
bump 1 0.1.13+16 0.1.14+15
bump 1 0.1.9+16 0.1.10+15
bump 1 0.1.15 0.1.14+15
bump 1 0.1.15+16 0.1.14+15 1

hygiene() { # $1 = expected exit code, $2 = an added line
  local rc
  "$v" --hygiene-lines <<<"$2" >/dev/null
  rc=$?
  check "hygiene: $2" "$1" "$rc"
}

hygiene 0 "final dir = '/home/u/work';"
hygiene 0 "ListenAddress 127.0.0.1"
hygiene 0 "ssh-ed25519 AAAA key-comment@openssh.com"
hygiene 0 "a@b.example and docs at 192.0.2.10"
hygiene 0 "version 1.2.3 and 10.0 and 2026-11-30"
hygiene 0 "uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1"
# Each bad sample is split in two, so this file itself passes hygiene.
hygiene 1 "cd /ho""me/someone/project"
hygiene 1 "open /Us""ers/someone/Library"
hygiene 1 "ssh dev@10.1.2"".3"
hygiene 1 "server 8.8.8"".8"
hygiene 1 "allowed 10.0.0"".2 8.8.4"".4"
hygiene 1 "allowed 127.0.0"".1,8.8.4"".4"
hygiene 1 "at the end of a sentence 8.8.8"".8."
hygiene 1 "mail someone@gmail"".com"
global=$(git config --global user.email 2>/dev/null || true)
if [ -n "$global" ]; then
  # The line is built here and never printed.
  "$v" --hygiene-lines <<<"author $global" >/dev/null
  check "hygiene: the global git email" 1 "$?"
  # Beside a home path and in an address of its own, it is still not printed.
  shown=$("$v" --hygiene-lines <<<"author $global at /ho""me/someone/x, mail x$global")
  check "hygiene: the global git email fails" 1 "$?"
  check "hygiene: the global git email is never printed" "" "$(grep -ciF "$global" <<<"$shown" | grep -v '^0$')"
  # Nor in a changed file's name, staged and changed again, on a docs-only run of a
  # scratch repo (hygiene runs before the docs-only stop).
  scratch=$(mktemp -d)
  (
    cd "$scratch" && git init -q && git config user.email a@b.example && git config user.name t &&
      mkdir -p .claude/skills/verify && cp "$v" .claude/skills/verify/ && git add -A &&
      git -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm base &&
      printf 'cd /ho''me/someone/x
' >"notes-$global.md" && git add -A &&
      printf 'and again
' >>"notes-$global.md"
  ) >/dev/null 2>&1
  shown=$(cd "$scratch" && VERIFY_BASE=HEAD .claude/skills/verify/verify.sh 2>&1; cat build/verify/hygiene.log 2>/dev/null)
  check "hygiene: a docs-only change with a home path fails" 1 "$(grep -c 'FAIL hygiene' <<<"$shown")"
  check "hygiene: the global git email in a file name is never printed" "" "$(grep -ciF "$global" <<<"$shown" | grep -v '^0$')"
  check "hygiene: the masked file name is shown" 1 "$(grep -cm1 'notes-<the global git email>\.md: home path' <<<"$shown")"
  rm -rf "$scratch"
fi

applog() { # $1 = expected exit code, $2 = the app log's text ("-" no log, "-dir" a directory,
  # "-unreadable" a file it may not read)
  local log rc
  log=$(mktemp -d)/app.log
  case "$2" in
    -) ;;
    -dir) mkdir "$log" ;;
    -unreadable) printf 'shellherd: x\n' >"$log" && chmod 000 "$log" ;;
    *) printf '%s' "$2" >"$log" ;;
  esac
  "$v" --app-log "$log" >/dev/null 2>&1
  rc=$?
  rm -rf "$(dirname "$log")"
  check "app log: ${2//$'\n'/\\n}" "$1" "$rc"
}

# run_test.dart makes the log before main(): none means the app's lines went nowhere.
applog 1 -
applog 1 -dir
[ "$(id -u)" -eq 0 ] || applog 1 -unreadable
applog 0 ""
# The app's own failure lines, as lib/ logs them with debugPrint.
applog 1 "shellherd: cannot update the watchers: StateError"
applog 1 "shellherd: marking t1 seen failed: HerdrTimeoutException"
applog 1 "shellherd: Claude Code session lookup failed: exit 2"
applog 1 "shellherd: slash command lookup failed: exit 1"
applog 1 "shellherd: no transcript for session 0d6c1f3e: gone"
applog 1 "shellherd service: stopped"
applog 1 "Another exception was thrown: x"
applog 1 $'shellherd: cannot save the chat setting: x\nsecond line'
applog 1 "no newline at the end"

# Every tracked text file as an added diff: today's tree passes the rules.
tree=$(cd "$repo" && git ls-files -z -- . ':(exclude)pubspec.lock' | xargs -0 grep -Ih '' | "$v" --hygiene-lines)
check "hygiene: the whole tracked tree" "" "$tree"

exit "$failed"
