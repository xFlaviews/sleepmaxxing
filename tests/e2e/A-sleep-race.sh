#!/usr/bin/env bash
# Attack: timing around the moment a Claude session falls asleep or wakes.
# 1. Keys typed 0.05-0.7 s after the sleep starts (claude still exiting) must not vanish.
# 2. Waking twice at once (CLI wake + keys + SIGUSR2 + keys): one resume, keys in order.
# 3. A draft cleared right before a (forced) sleep must not come back on wake.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=sleep-race; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
LOG=$SMX_SCR/log-A-$S.txt

for d in 0.05 0.3 0.7; do
  clear_box $S; send_text $S "reply with just: pre"; sleep 3
  kill -USR1 "$(wpid $S)"; sleep $d; send_text $S "TYPED"
  sleep 4                               # exits; a fixed wrapper then wakes with TYPED
  if is_asleep $S; then send_text $S "W"; fi
  wait_woken $S
  box=$(draft_text $S)
  check "keys typed ${d}s into the sleep are kept (box=[$box])" bash -c "[[ '$box' == *TYPED* ]]"
done

clear_box $S; send_text $S "reply with just: dbl"; sleep 3
check "double wake: sleeps" force_sleep $S
n=$($GREP -c "resume with" "$LOG")
SMX wake "$(wpid $S)" >/dev/null; send_text $S "K1"; sleep 0.05; kill -USR2 "$(wpid $S)"; send_text $S "K2"
wait_woken $S
check "double wake: one resume" [ "$($GREP -c "resume with" "$LOG")" = $((n + 1)) ]
check "double wake: keys in order after the draft" [ "$(draft_text $S)" = "reply with just: dblK1K2" ]

clear_box $S; send_text $S "reply with just: ghost text"; sleep 3
check "ghost: sleeps" force_sleep $S
send_text $S "x"; wait_woken $S   # awake again with the draft back
T send-keys -t $S C-c; sleep 0.3  # clear it, then sleep before the mod reports the empty box
check "ghost: box empty on screen after ^C" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep -q '^❯.*ghost text'"
kill -USR1 "$(wpid $S)"; wait_until 20 is_asleep $S
send_text $S "W"; wait_woken $S
check "ghost: the cleared draft does not come back (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "W" ]  # with the fix the stale report is dropped
finish
