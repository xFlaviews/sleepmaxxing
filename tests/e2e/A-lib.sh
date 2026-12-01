# shellcheck shell=bash
# Shared helpers for tester A's e2e attacks (sourced, not run).
# Isolation: tmux server smx-A, runtime/config dirs under $SMX_SCR, sessions in e2e-work/A.

SMX_SCR=${SMX_SCR:-${TMPDIR:-/tmp}/smx-e2e}
BIN=${SMX_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/target/release/sleepmaxxing}
RT=$SMX_SCR/rt-A
CFG=$SMX_SCR/cfg-A
WORK=${SMX_WORK:-${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/A}
IDLE=${SMX_IDLE:-20}
GREP=/usr/bin/grep
FAILS=0
A_T0=$(date +%s)

mkdir -p "$CFG/sleepmaxxing" "$RT" "$WORK"
[ -f "$CFG/sleepmaxxing/config.toml" ] || echo 'sleep_with_remote_control = true' > "$CFG/sleepmaxxing/config.toml"

T() { tmux -L smx-A "$@"; }
SMX() { env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFG" "$BIN" "$@"; }

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
check() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
finish() { echo "== $FAILS failed"; [ "$FAILS" -eq 0 ]; }

cleanup() { T kill-server 2>/dev/null || true; }

# start_agent <tmux-session> <wrapper args...>   e.g. start_agent s1 run --dangerously-skip-permissions
start_agent() {
  local name=$1; shift
  T new-session -d -s "$name" -x 120 -y 32 -c "$WORK" \
    "env XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFG SLEEPMAXXING_IDLE_SECS=$IDLE SLEEPMAXXING_LOG=$SMX_SCR/log-A-$name.txt $BIN $*"
}

wpid() { T display -p -t "$1" '#{pane_pid}'; }
status_json() { cat "$RT/sleepmaxxing/$(wpid "$1").json" 2>/dev/null; }
status_field() { status_json "$1" | jq -r ".$2"; }
is_asleep() { [ "$(status_field "$1" asleep)" = true ] && screen_has "$1" "asleep"; }
is_awake() { [ "$(status_field "$1" asleep)" = false ] && [ "$(status_field "$1" child_pid)" != null ]; }
screen() { T capture-pane -p -t "$1"; }
screen_has() { screen "$1" | $GREP -qF -- "$2"; }
# The box the Claude mod reports (exact text of the prompt), "" if none.
draft_text() { jq -r .text "$RT/sleepmaxxing/$(wpid "$1").draft" 2>/dev/null; }
draft_restored() { jq -r .restored "$RT/sleepmaxxing/$(wpid "$1").draft" 2>/dev/null; }
wlog() { cat "$SMX_SCR/log-A-$1.txt" 2>/dev/null; }

# wait_until <secs> <cmd...>
wait_until() { local t=$1; shift; local i; for ((i = 0; i < t * 4; i++)); do "$@" && return 0; sleep 0.25; done; return 1; }

# The conversation file of the session in tmux session $1.
transcript() { local sid; sid=$(status_field "$1" session_id); ls ~/.claude/projects/*/"$sid".jsonl 2>/dev/null | head -1; }
# How many user messages in the transcript contain $2 (0 = never submitted).
submitted_count() {
  local f; f=$(transcript "$1"); [ -n "$f" ] || { echo 0; return; }
  # only this script's messages: with A_REUSE the conversation holds earlier runs too
  jq -c --argjson t0 "$A_T0" 'select(.type=="user" and ((.timestamp // "") | sub("\\.[0-9]+Z$"; "Z") | (try fromdateiso8601 catch 0)) >= $t0) | .message.content | if type=="string" then . else (map(.text? // "") | join(" ")) end' "$f" 2>/dev/null \
    | $GREP -cF -- "$2"
}

send_text() { T send-keys -t "$1" -l -- "$2"; }
send_prompt() { send_text "$1" "$2"; sleep 1; T send-keys -t "$1" Enter; }

# Claude ready to take keys: prompt box drawn, mod reporting.
claude_ready() { screen_has "$1" "❯" && [ -f "$RT/sleepmaxxing/$(wpid "$1").draft" ]; }

# Start Claude and get a saved conversation (a session with none never sleeps).
start_claude() {
  local name=$1; shift
  # A_REUSE=<tmux session>: run on an already started Claude session (saves a
  # session start): it is renamed to this script's name and handed back at exit.
  if [ -n "${A_REUSE:-}" ] && T has-session -t "$A_REUSE" 2>/dev/null; then
    T rename-session -t "$A_REUSE" "$name"; A_REUSED=$name
    ln -sf "$SMX_SCR/log-A-$A_REUSE.txt" "$SMX_SCR/log-A-$name.txt"
    if is_asleep "$name"; then T send-keys -t "$name" x; wait_woken "$name"; fi
    clear_box "$name"; return 0
  fi
  start_agent "$name" run "$@"
  wait_until 40 claude_ready "$name" || { echo "claude did not start"; screen "$name"; return 1; }
  sleep 2
  send_prompt "$name" "reply with just: ok"
  wait_until 60 bash -c "tmux -L smx-A capture-pane -p -t $name | $GREP -q '⏺ ok\|⏺ Ok\|⏺ OK'" || { echo "no reply"; screen "$name"; return 1; }
  sleep 2
}

# Put to sleep now (still subject to held_by); wait until the screen is frozen.
# Retries: a request right after a key is refused ("typing") until the mod reports again.
force_sleep() {
  local i
  for ((i = 0; i < ${2:-20}; i++)); do
    is_asleep "$1" && return 0
    SMX sleep "$(wpid "$1")" >/dev/null 2>&1
    wait_until 2 is_asleep "$1" && return 0
  done
  return 1
}
# Wait for the idle timer to put it to sleep.
wait_asleep() { wait_until "${2:-$((IDLE + 30))}" is_asleep "$1"; }
# After a wake: resumed, prompt drawn and the waking badge gone.
# Past 8 s the wrapper reveals a slow agent before it is ready (held keys still
# held), so also wait for the log to say the wake finished.
wake_done() { awk '/wake input/{w=NR} /ready after|not ready in time/{r=NR} END{exit !(w && r > w)}' "$SMX_SCR/log-A-$1.txt" 2>/dev/null; }
wait_woken() { wait_until "${2:-40}" bash -c "! tmux -L smx-A capture-pane -p -t $1 | $GREP -q 'waking…\|asleep ·'" && wait_until 20 is_awake "$1" && wait_until 40 wake_done "$1" && sleep 3; }

# Kill this script's tmux sessions on exit; the server too when nothing else is left on it.
cleanup_sessions() {
  local s; for s in "$@"; do
    if [ -n "${A_REUSED:-}" ] && [ "$s" = "$A_REUSED" ]; then T rename-session -t "$s" "$A_REUSE"; rm -f "$SMX_SCR/log-A-$s.txt"; continue; fi
    T kill-session -t "$s" 2>/dev/null
  done
  [ -z "$(T list-sessions 2>/dev/null)" ] && cleanup
  return 0
}
# Clear Claude's prompt box (Ctrl-C clears typed text) and wait for the mod to report it.
# (Wakes it first with a plain key: a lone Ctrl-C only wakes a sleeping session.)
clear_box() { if is_asleep "$1"; then T send-keys -t "$1" x; wait_woken "$1"; fi; T send-keys -t "$1" C-c; wait_until 6 bash -c "[ -z \"\$(jq -r .text $RT/sleepmaxxing/$(wpid "$1").draft)\" ]"; sleep 1
  # Ctrl-C keeps Claude's `!` shell mode; Backspace on the empty box leaves it.
  if screen "$1" | LC_ALL=C $GREP -q '^!.\{0,3\}$'; then T send-keys -t "$1" BSpace; sleep 1; fi; }
