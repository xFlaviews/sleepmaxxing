# shellcheck shell=bash
# Shared helpers for tester C's adversarial e2e scripts (sourced, not run).
# Isolation: own tmux server (smx-C), own XDG runtime/config dirs, own work dir.
# Every wrapper is started from a plain bash inside the pane, so the pane
# survives the wrapper and its terminal modes can be inspected afterwards.

SCR=${SMX_SCR:-${TMPDIR:-/tmp}/smx-e2e}
BIN=${SMX_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/target/release/sleepmaxxing}
T() { tmux -L smx-C "$@"; }
RT=$SCR/rt-C
CFG=$SCR/cfg-C
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/C
LOG=$SCR/log-C.txt
IDLE=${SMX_IDLE:-20}
FAILS=0
PASSES=0
STARTED_PIDS=()

mkdir -p "$RT" "$CFG/sleepmaxxing" "$WORK"
grep -q sleep_with_remote_control "$CFG/sleepmaxxing/config.toml" 2>/dev/null ||
  printf 'sleep_with_remote_control = true\n' >> "$CFG/sleepmaxxing/config.toml"

SMX_ENV="XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFG SLEEPMAXXING_LOG=$LOG SLEEPMAXXING_IDLE_SECS=$IDLE"

pass() { echo "PASS: $*"; PASSES=$((PASSES + 1)); }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
note() { echo "  .. $*"; }

smx() { env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFG" "$BIN" "$@"; }

# status JSON field for wrapper pid $1: field $2 (python one-liner keeps it portable)
st() {
  smx status --json | /usr/bin/python3 -c "
import json,sys
for s in json.load(sys.stdin):
    if s['pid']==int(sys.argv[1]):
        v=s.get(sys.argv[2]); print('' if v is None else v); break
" "$1" "$2"
}

# New pane running a bare shell; $1 = session name, $2/$3 = size.
new_shell() {
  T new-session -d -s "$1" -x "${2:-120}" -y "${3:-32}" "env PS1='SH\$ ' bash --norc --noprofile"
  sleep 0.5
  T send-keys -t "$1" "cd $WORK" Enter
}

# Start the wrapper in the shell of session $1 with args "$2...". Echo its pid.
start_wrapper() {
  local s=$1; shift
  T send-keys -t "$s" "env $SMX_ENV $BIN $*" Enter
  local pid=""
  for _ in $(seq 1 40); do
    pid=$(/usr/bin/pgrep -P "$(pane_pid "$s")" -f "$BIN" | head -1)
    [ -n "$pid" ] && break
    sleep 0.25
  done
  STARTED_PIDS+=("$pid")
  echo "$pid"
}

pane_pid() { T display -p -t "$1" '#{pane_pid}'; }
screen() { T capture-pane -p -t "$1"; }

# Wait until the pane shows Claude's prompt box (up to $2 s).
wait_prompt() {
  for _ in $(seq 1 "${2:-40}"); do
    screen "$1" | /usr/bin/grep -q '❯' && screen "$1" | /usr/bin/grep -q 'bypass\|for shortcuts\|─────' && return 0
    sleep 1
  done
  return 1
}

# Wait until wrapper $1 reports a session id (hooks fired), up to $2 s.
wait_sid() {
  for _ in $(seq 1 "${2:-40}"); do
    [ -n "$(st "$1" session_id)" ] && return 0
    sleep 1
  done
  return 1
}

wait_asleep() {
  for _ in $(seq 1 "${2:-60}"); do
    [ "$(st "$1" asleep)" = "True" ] && return 0
    sleep 1
  done
  return 1
}

wait_awake_child() {
  for _ in $(seq 1 "${2:-40}"); do
    [ "$(st "$1" asleep)" = "False" ] && [ -n "$(st "$1" child_pid)" ] && return 0
    sleep 1
  done
  return 1
}

# Every descendant pid of $1 (not $1 itself).
descendants() {
  /bin/ps -axo pid=,ppid= | /usr/bin/awk -v root="$1" '
    { parent[$1]=$2 }
    END { for (p in parent) { q=p; while (q in parent && q!=1 && q!=0) { q=parent[q]; if (q==root) { print p; break } } } }'
}

alive() { kill -0 "$1" 2>/dev/null; }

# Pids alive among the list given.
alive_of() { local p; for p in "$@"; do alive "$p" && echo "$p"; done; }

# Waits up to $1 s for none of pids "${@:2}" to be alive.
wait_gone() {
  local secs=$1; shift
  for _ in $(seq 1 $((secs * 4))); do
    [ -z "$(alive_of "$@")" ] && return 0
    sleep 0.25
  done
  return 1
}

# Wait for the shell prompt to come back in pane $1.
wait_shell() {
  for _ in $(seq 1 "${2:-30}"); do
    screen "$1" | /usr/bin/grep -v '^ *$' | /usr/bin/tail -1 | /usr/bin/grep -q 'SH\$' && return 0
    sleep 1
  done
  return 1
}

# The pane is usable after the wrapper exited: cursor visible, no mouse
# reporting, no alternate screen, tty in cooked mode (icanon + echo),
# no bracketed paste. Prints one PASS/FAIL per property; $2 = label.
check_terminal_sane() {
  local s=$1 label=$2
  local flags
  flags=$(T display -p -t "$s" '#{cursor_flag} #{mouse_any_flag} #{alternate_on}')
  check "$label: cursor visible" [ "$(echo "$flags" | cut -d' ' -f1)" = 1 ]
  check "$label: mouse reporting off" [ "$(echo "$flags" | cut -d' ' -f2)" = 0 ]
  check "$label: alternate screen off" [ "$(echo "$flags" | cut -d' ' -f3)" = 0 ]
  T send-keys -t "$s" "clear; stty -a | tr ' ' '\n' | grep -E '^-?(icanon|echo)\$' | tr '\n' ' '; echo; cat -v" Enter
  sleep 1
  T set-buffer -b smxc "PASTED"
  T paste-buffer -p -b smxc -t "$s"
  sleep 0.3
  T send-keys -t "$s" Enter C-d
  sleep 0.7
  local txt
  txt=$(screen "$s")
  check "$label: tty cooked (icanon echo)" sh -c "echo \"\$1\" | grep -q '^icanon echo' " _ "$txt"
  check "$label: bracketed paste off" sh -c "! echo \"\$1\" | grep -q '200~'" _ "$txt"
  echo "$txt" | /usr/bin/grep -E 'icanon|PASTED' | sed 's/^/  .. /'
}

# Claude processes started by us: argv carries our wrapper's hook settings path.
our_claudes() { /bin/ps -axo pid=,args= | /usr/bin/grep -F "$RT/" | /usr/bin/grep -v grep | /usr/bin/awk '{print $1}'; }

cleanup_all() {
  T kill-server 2>/dev/null
  local p
  for p in "${STARTED_PIDS[@]}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
  for p in $(our_claudes); do kill -9 "$p" 2>/dev/null; done
}

summary() {
  echo "== $PASSES passed, $FAILS failed"
  [ "$FAILS" -eq 0 ]
}
