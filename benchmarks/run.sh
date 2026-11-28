#!/usr/bin/env bash
# Reproducible memory benchmark for sleepmaxxing: awake vs asleep vs woken.
#
# Runs one real Claude Code session under the wrapper inside a detached tmux
# server of its own (never the user's tmux, keyboard or screen), lets it fall
# asleep, wakes it with one key and records the RSS of the whole process tree
# under the wrapper at each stage. See README.md next to this file.
#
# Env:
#   SMX_BIN       wrapper binary          (default: ../target/release/sleepmaxxing)
#   SMX_WORKDIR   TRUSTED folder to run in (default: the repo root)
#   SMX_TMUX      tmux socket/session name (default: smx-bench)
#   SMX_IDLE_SECS idle threshold           (default: 45)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMX_BIN="${SMX_BIN:-$HERE/../target/release/sleepmaxxing}"
SMX_WORKDIR="${SMX_WORKDIR:-$(cd "$HERE/../.." && pwd)}"
NAME="${SMX_TMUX:-smx-bench}"
IDLE_SECS="${SMX_IDLE_SECS:-45}"
PS=/bin/ps
GREP=/usr/bin/grep
[ -x "$GREP" ] || GREP=/bin/grep
KEY=z                                   # the one key that wakes the session
ANSWER_RE='(⏺|●) *[Oo][Kk]'             # Claude's reply line to "reply with just: ok"

die() { echo "benchmark: $*" >&2; exit 1; }
command -v tmux >/dev/null || die "tmux not found"
command -v claude >/dev/null || die "claude not found on PATH"
command -v jq >/dev/null || die "jq not found"
[ -x "$SMX_BIN" ] || die "no wrapper binary at $SMX_BIN (build it or set SMX_BIN)"
[ -d "$SMX_WORKDIR" ] || die "SMX_WORKDIR $SMX_WORKDIR is not a directory"

# Private config: never read or edit the user's sleepmaxxing config. Remote
# Control would otherwise hold the session awake on machines that enable it.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smx-bench.XXXXXX")"
mkdir -p "$TMP/config/sleepmaxxing"
printf 'sleep_with_remote_control = true\n' > "$TMP/config/sleepmaxxing/config.toml"

T() { tmux -L "$NAME" "$@"; }
TREE_PIDS=""
cleanup() {
  T kill-server 2>/dev/null || true
  # Anything the HUP did not take down (claude, MCP servers).
  for p in $TREE_PIDS; do kill "$p" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

now() { perl -MTime::HiRes=time -e 'printf "%.2f\n", time'; }
pane() { T capture-pane -p -t "$NAME" 2>/dev/null || true; }
# pane_has <ERE>: no pipe, so grep -q exiting early cannot trip pipefail.
pane_has() { local s; s="$(pane)"; LC_ALL=C "$GREP" -Eq "$1" <<<"$s"; }

# Descendants of $1 including itself, one pid per line.
tree_pids() {
  "$PS" -eo pid=,ppid= | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END { q[1] = root; n = 1; i = 1
          while (i <= n) { p = q[i++]; print p; m = split(kids[p], c, " ")
                           for (j = 1; j <= m; j++) q[++n] = c[j] } }'
}
# "<rss_kb> <process count>" for the tree under $1.
tree_rss() {
  local pids; pids="$(tree_pids "$1" | tr '\n' ' ')"
  "$PS" -eo pid=,rss= | awk -v pids="$pids" '
    BEGIN { split(pids, a, " "); for (i in a) want[a[i]] = 1 }
    ($1 in want) { kb += $2; n++ } END { printf "%d %d\n", kb, n }'
}
mb() { awk -v kb="$1" 'BEGIN { printf "%.0f", kb / 1024 }'; }

# wait_for <timeout s> <command...>: poll every 0.5 s until the command succeeds.
wait_for() {
  local limit=$1; shift
  local end=$(( $(date +%s) + limit ))
  until "$@"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 0.5
  done
}

session_json() {
  XDG_CONFIG_HOME="$TMP/config" "$SMX_BIN" status --json 2>/dev/null \
    | jq -c --argjson pid "$WRAPPER" '.[] | select(.pid == $pid)'
}

CLAUDE_VERSION="$(claude --version 2>/dev/null | head -1)"
if [ "$(uname -s)" = Darwin ]; then
  OS="macOS $(sw_vers -productVersion) ($(uname -m))"
else
  OS="$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -s) $(uname -r) ($(uname -m))"
fi
# OS and CPU, not the hostname: results get committed, and a hostname often carries a name.
HOST="$(uname -s | tr "[:upper:]" "[:lower:]" | sed "s/darwin/macos/")-$(uname -m)"

echo "== starting claude under $SMX_BIN in $SMX_WORKDIR (idle ${IDLE_SECS}s)"
T kill-server 2>/dev/null || true
T new-session -d -s "$NAME" -x 160 -y 48 -c "$SMX_WORKDIR" \
  "env XDG_CONFIG_HOME='$TMP/config' SLEEPMAXXING_IDLE_SECS='$IDLE_SECS' '$SMX_BIN' run"
PANE_PID="$(T display-message -p -t "$NAME" '#{pane_pid}')"

# The wrapper is the pane process or its first descendant with a status file.
WRAPPER=""
find_wrapper() {
  local p
  for p in $(tree_pids "$PANE_PID"); do
    if XDG_CONFIG_HOME="$TMP/config" "$SMX_BIN" status --json 2>/dev/null | jq -e --argjson pid "$p" 'any(.[]; .pid == $pid)' >/dev/null; then
      WRAPPER=$p; return 0
    fi
  done
  return 1
}
wait_for 30 find_wrapper || { pane; die "wrapper never registered a session"; }
echo "   wrapper pid $WRAPPER"

prompt_ready() { pane_has '❯'; }
wait_for 60 prompt_ready || { pane; die "claude prompt never appeared (is $SMX_WORKDIR a trusted folder?)"; }
sleep 2
# A startup dialog (folder trust, a new project MCP server from a .mcp.json in
# this folder or above) takes the keys meant for the prompt. Answer it once by
# hand in $SMX_WORKDIR, then rerun.
if pane_has 'New MCP server found|Do you trust the files|Enter to confirm'; then
  pane
  die "claude is showing a startup dialog in $SMX_WORKDIR; open claude there once, answer it, then rerun"
fi

echo "== sending the prompt"
# Claude drops keystrokes typed while it is still starting, so retype until
# the text shows up in the prompt.
PROMPT="reply with just: ok"
typed() {
  T send-keys -t "$NAME" C-u
  T send-keys -t "$NAME" -l "$PROMPT"
  sleep 1.5
  pane_has "❯.{0,4}$PROMPT"
}
wait_for 60 typed || { pane; die "claude never took the typed prompt"; }
T send-keys -t "$NAME" Enter
answered() { pane_has "$ANSWER_RE"; }
wait_for 120 answered || { pane; die "no answer from claude within 120 s"; }
# Let the turn finish and MCP servers settle, well inside the idle window.
sleep 8

read -r AWAKE_KB AWAKE_N < <(tree_rss "$WRAPPER")
TREE_PIDS="$(tree_pids "$WRAPPER" | tr '\n' ' ')"
echo "   awake:  $(mb "$AWAKE_KB") MB in $AWAKE_N processes"

echo "== waiting for sleep (up to 180 s)"
T0=$(now)
is_asleep() { [ "$(session_json | jq -r '.asleep')" = true ]; }
if wait_for 180 is_asleep; then ASLEEP_OK=1; else ASLEEP_OK=0; fi
T1=$(now)
SLEEP_AFTER=$(awk -v a="$T0" -v b="$T1" 'BEGIN { printf "%.0f", b - a }')
HELD_BY="$(session_json | jq -r '.held_by // ""')"
sleep 3   # let the stopped processes be reaped
read -r ASLEEP_KB ASLEEP_N < <(tree_rss "$WRAPPER")
FREED_KB="$(session_json | jq -r '.freed_kb // 0')"
BADGE_OK=0; pane_has 'asleep.*any key wakes' && BADGE_OK=1
echo "   asleep: $(mb "$ASLEEP_KB") MB in $ASLEEP_N processes (after ${SLEEP_AFTER}s${HELD_BY:+, held by $HELD_BY})"

WAKE_S="n/a"; WOKEN_KB=0; WOKEN_N=0; KEY_OK=0; ANSWER_OK=0; WOKE_OK=0
if [ "$ASLEEP_OK" = 1 ]; then
  echo "== waking with one key"
  W0=$(now)
  T send-keys -t "$NAME" -l "$KEY"
  # The badge appears first; then wait until it has gone.
  sleep 0.2
  not_waking() { ! pane_has 'waking|any key wakes'; }
  if wait_for 120 not_waking; then
    W1=$(now)
    WAKE_S=$(awk -v a="$W0" -v b="$W1" 'BEGIN { printf "%.1f", b - a }')
    WOKE_OK=1
  fi
  sleep 6
  read -r WOKEN_KB WOKEN_N < <(tree_rss "$WRAPPER")
  SCREEN="$(pane)"
  LC_ALL=C "$GREP" -Eq "❯.{0,4}$KEY *\$" <<<"$SCREEN" && KEY_OK=1
  LC_ALL=C "$GREP" -Eq "$ANSWER_RE" <<<"$SCREEN" && ANSWER_OK=1
  [ "$(session_json | jq -r '.asleep')" = false ] || WOKE_OK=0
  echo "   woken:  $(mb "$WOKEN_KB") MB in $WOKEN_N processes, wake took ${WAKE_S}s"
  TREE_PIDS="$TREE_PIDS $(tree_pids "$WRAPPER" | tr '\n' ' ')"
fi

pf() { [ "$1" = 1 ] && echo PASS || echo FAIL; }
SAVED_KB=$(( AWAKE_KB - ASLEEP_KB ))
DATE="$(date +%Y-%m-%d)"
REPORT="$(cat <<EOF
# sleepmaxxing benchmark, $DATE, $HOST

- Claude Code: $CLAUDE_VERSION
- OS: $OS
- Wrapper: \`$("$SMX_BIN" --version 2>/dev/null || echo sleepmaxxing)\`
- Idle threshold: ${IDLE_SECS} s

| stage  | tree RSS | processes |
|--------|---------:|----------:|
| awake  | $(mb "$AWAKE_KB") MB | $AWAKE_N |
| asleep | $(mb "$ASLEEP_KB") MB | $ASLEEP_N |
| woken  | $(mb "$WOKEN_KB") MB | $WOKEN_N |

- Freed by sleep (awake - asleep): $(mb "$SAVED_KB") MB; wrapper's own figure (badge "freed N MB"): $(mb "$FREED_KB") MB
- Fell asleep ${SLEEP_AFTER} s after the measurement (threshold ${IDLE_SECS} s, counted from the last screen output)
- Wake: ${WAKE_S} s from the key to the badge gone

| check | result |
|-------|--------|
| session fell asleep within 180 s${HELD_BY:+ (held by: $HELD_BY)} | $(pf "$ASLEEP_OK") |
| asleep badge on the frozen screen | $(pf "$BADGE_OK") |
| one key woke it (badge gone, status awake) | $(pf "$WOKE_OK") |
| typed key ($KEY) is in the prompt | $(pf "$KEY_OK") |
| earlier answer is on screen after wake | $(pf "$ANSWER_OK") |
EOF
)"

echo
printf '%s\n' "$REPORT"
mkdir -p "$HERE/results"
OUT="$HERE/results/$DATE-$HOST.md"
printf '%s\n' "$REPORT" > "$OUT"
echo
echo "saved $OUT"
[ "$ASLEEP_OK$BADGE_OK$WOKE_OK$KEY_OK$ANSWER_OK" = 11111 ]
