#!/usr/bin/env bash
# Tester C: resize storms while awake, asleep, waking and stopping; tiny
# (1x1, 10x3) and huge (300x100) sizes plus a raw SIGWINCH flood. The wrapper
# must not die or spin, the badge must stay on the bottom row, and after a
# wake at a new size Claude must draw at that size with the typed key kept.
# Cost: one new session unless SMX_C_SID is set (then a --resume).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT

storm() { # session, count
  local i; for i in $(seq 1 "$2"); do T resize-window -t "$1" -x $((1 + RANDOM % 300)) -y $((1 + RANDOM % 100)); done
}
cpu_ok() { local c; c=$(/bin/ps -o %cpu= -p "$1" | tr -d ' ' | cut -d. -f1); [ "${c:-0}" -lt 50 ]; }

new_shell r1
if [ -n "${SMX_C_SID:-}" ]; then
  W=$(start_wrapper r1 run --dangerously-skip-permissions --resume "$SMX_C_SID")
  wait_prompt r1 60; wait_sid "$W" 30
else
  W=$(start_wrapper r1 run --dangerously-skip-permissions)
  wait_prompt r1 60
  T send-keys -t r1 "reply with just: ok"; sleep 1; T send-keys -t r1 Enter
  wait_sid "$W" 30; sleep 12
fi

# awake
for sz in "10 3" "1 1" "300 100" "2 2"; do set -- $sz; T resize-window -t r1 -x "$1" -y "$2"; sleep 0.4; done
storm r1 80
for _ in $(seq 1 500); do kill -WINCH "$W"; done
T resize-window -t r1 -x 100 -y 30; sleep 3
check "awake storm: wrapper alive" alive "$W"
check "awake storm: wrapper CPU sane" cpu_ok "$W"
check "awake storm: Claude redrew at 100 cols" sh -c "tmux -L smx-C capture-pane -p -t r1 | grep -q '^─\{100\}\$'"

# stopping + asleep
smx sleep "$W" >/dev/null &
storm r1 20
wait_asleep "$W" 30
check "storm while stopping: went to sleep" [ "$(st "$W" asleep)" = True ]
storm r1 60
for sz in "10 3" "1 1" "300 100"; do set -- $sz; T resize-window -t r1 -x "$1" -y "$2"; sleep 0.4; done
T resize-window -t r1 -x 10 -y 3; sleep 0.5
check "asleep 10x3: badge on the bottom row" sh -c "tmux -L smx-C capture-pane -p -t r1 | tail -1 | grep -q '💤'"
T resize-window -t r1 -x 120 -y 32; sleep 0.8
check "asleep: wrapper alive after storm" alive "$W"
check "asleep 120x32: badge on the bottom row" sh -c "tmux -L smx-C capture-pane -p -t r1 | tail -1 | grep -q '💤 asleep'"
# Known lossy: the frozen frame is clipped by a shrink and not restored by a grow.
if screen r1 | /usr/bin/grep -q '❯'; then pass "asleep: frozen frame survives shrink+grow"; else
  fail "asleep: frozen frame survives shrink+grow (cosmetic: frame clipped to the smallest size seen)"; fi
check "asleep: wrapper CPU sane" cpu_ok "$W"

# waking, with a storm while Claude resumes
T resize-window -t r1 -x 80 -y 20; sleep 0.3
T send-keys -t r1 "q"
for _ in $(seq 1 30); do T resize-window -t r1 -x $((10 + RANDOM % 150)) -y $((3 + RANDOM % 60)); sleep 0.05; done
T resize-window -t r1 -x 90 -y 25
wait_awake_child "$W" 30; sleep 5
check "after waking storm: Claude drew at 90 cols" sh -c "tmux -L smx-C capture-pane -p -t r1 | grep -q '^─\{90\}\$'"
note "prompt line: $(screen r1 | /usr/bin/grep '❯' | tail -1)"; tail -2 "$LOG" | sed 's/^/  log: /'
check "after waking storm: typed key in the prompt" sh -c "tmux -L smx-C capture-pane -p -t r1 | grep -q '❯[^a-zA-Z]*q'"

# wake at 10x3: Claude can't draw its box; the key must still arrive once it's big again
# (2 s after the BSpace so the draft mod has reported the empty box; see C-stale-draft.sh)
T send-keys -t r1 BSpace; sleep 2
smx sleep "$W" >/dev/null; wait_asleep "$W" 30
T resize-window -t r1 -x 10 -y 3; sleep 0.3
T send-keys -t r1 "w"; sleep 12
T resize-window -t r1 -x 100 -y 30; sleep 3
check "wake at 10x3: awake" [ "$(st "$W" asleep)" = False ]
note "prompt line: $(screen r1 | /usr/bin/grep '❯' | tail -1)"; tail -2 "$LOG" | sed 's/^/  log: /'
check "wake at 10x3: key kept" sh -c "tmux -L smx-C capture-pane -p -t r1 | grep -q '❯[^a-zA-Z]*w'"
T send-keys -t r1 BSpace

# exit cleanly
T send-keys -t r1 C-c; sleep 0.5; T send-keys -t r1 C-c
wait_gone 20 "$W" && pass "exit: wrapper gone" || fail "exit: wrapper gone"
wait_shell r1 10
check_terminal_sane r1 "resize exit"
summary
