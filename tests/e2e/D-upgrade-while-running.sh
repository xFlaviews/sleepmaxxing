#!/usr/bin/env bash
# A session started on an OLD build must survive an upgrade: once asleep it
# re-executes whatever binary is installed now, so the new binary has to
# accept every hand-over form an older one sends. (2026-12-01: an upgrade
# that dropped `__asleep <file>` killed every tab that fell asleep after it.)
#
#   OLD_REV=<git rev of the old build>  (default: d6d4878, the last `__asleep` one)
#   OLD_BIN=<old binary>               (instead of building OLD_REV)
#   SMX_BIN=<new build>                 (default: target/release/sleepmaxxing)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OLD_REV=${OLD_REV:-d6d4878}
NEW=${SMX_BIN:-$REPO/target/release/sleepmaxxing}
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/D
SCR=$(mktemp -d); TMUX_L=smx-upgrade
trap 'tmux -L $TMUX_L kill-server 2>/dev/null; [ -d "$SCR/wt" ] && git -C "$REPO" worktree remove --force "$SCR/wt" 2>/dev/null; rm -rf "$SCR"' EXIT
fail=0; pass() { echo "PASS  $*"; }; bad() { echo "FAIL  $*"; fail=1; }

mkdir -p "$SCR/bin" "$SCR/cfg/sleepmaxxing" "$WORK"
if [ -n "${OLD_BIN:-}" ]; then
  cp "$OLD_BIN" "$SCR/bin/sleepmaxxing"
else
  git -C "$REPO" worktree add -q "$SCR/wt" "$OLD_REV"
  (cd "$SCR/wt" && cargo build --release -q)
  cp "$SCR/wt/target/release/sleepmaxxing" "$SCR/bin/sleepmaxxing"
fi
printf 'sleep_with_remote_control = true\n' > "$SCR/cfg/sleepmaxxing/config.toml"
smx() { env XDG_CONFIG_HOME="$SCR/cfg" XDG_RUNTIME_DIR="$SCR/rt" "$SCR/bin/sleepmaxxing" "$@"; }
asleep() { smx status --json | python3 -I -c 'import json,sys;d=json.load(sys.stdin);print("asleep" if d and d[0]["asleep"] else "awake" if d else "none")'; }

tmux -L $TMUX_L new-session -d -s m -x 100 -y 25 -c "$WORK" \
  "env XDG_CONFIG_HOME=$SCR/cfg XDG_RUNTIME_DIR=$SCR/rt $SCR/bin/sleepmaxxing run --dangerously-skip-permissions; echo WRAPPER-EXITED; sleep 60"
sleep 20
tmux -L $TMUX_L send-keys -t m 'reply with just: ok'; sleep 1; tmux -L $TMUX_L send-keys -t m Enter; sleep 15
W=$(smx status --json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)[0]["pid"])')

# The upgrade, as cargo install does it: a new file at the same path.
cp "$NEW" "$SCR/bin/sleepmaxxing.new" && mv "$SCR/bin/sleepmaxxing.new" "$SCR/bin/sleepmaxxing"
smx sleep "$W" >/dev/null; sleep 6
[ "$(asleep)" = asleep ] && kill -0 "$W" 2>/dev/null && pass "old-build session fell asleep on the new binary" || bad "session did not survive the hand-over ($(asleep))"
tmux -L $TMUX_L capture-pane -p -t m | grep -q WRAPPER-EXITED && bad "wrapper exited" || pass "wrapper still running"
tmux -L $TMUX_L send-keys -t m z; sleep 8
[ "$(asleep)" = awake ] && pass "woke" || bad "did not wake"
tmux -L $TMUX_L capture-pane -p -t m | grep -q '⏺ ok' && pass "conversation back" || bad "conversation not on screen"
exit $fail
