#!/usr/bin/env bash
# Attack: keys and pastes that arrive while a Claude session is asleep or waking.
# 1. A multi-line paste into a sleeping session must not submit anything (awake
#    Claude keeps it as one multi-line draft).
# 2. A burst typed during the wake with an Enter in the middle: what is before
#    the Enter is submitted once, the rest stays in the box.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=paste-wake; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }

printf 'pwQ1 reply with just: p1\npwQ2 reply with just: p2\npwQ3 tail' > "$SMX_SCR/A-pw.txt"
T load-buffer -b pw "$SMX_SCR/A-pw.txt"

# baseline: the same paste into the awake session
T paste-buffer -p -b pw -t $S; sleep 4
check "awake baseline: paste not submitted" [ "$(submitted_count $S pwQ1)" = 0 ]
check "awake baseline: paste kept whole as a draft" [ "$(draft_text $S)" = "$(cat "$SMX_SCR/A-pw.txt")" ]
clear_box $S

check "sleeps" force_sleep $S
T paste-buffer -p -b pw -t $S; wait_woken $S; sleep 10
check "asleep: line 1 of the paste not submitted" [ "$(submitted_count $S pwQ1)" = 0 ]
check "asleep: line 2 of the paste not submitted" [ "$(submitted_count $S pwQ2)" = 0 ]
check "asleep: the whole paste is in the box" [ "$(draft_text $S)" = "$(cat "$SMX_SCR/A-pw.txt")" ]

clear_box $S
check "sleeps again" force_sleep $S
send_text $S "b"; sleep 0.1; send_text $S "urstPW reply with just: bb"; sleep 0.1; T send-keys -t $S Enter; sleep 0.1; send_text $S "pwafter tail"
wait_woken $S; sleep 8
check "burst: text before Enter submitted exactly once" [ "$(submitted_count $S burstPW)" = 1 ]
check "burst: text after Enter left in the box" [ "$(draft_text $S)" = "pwafter tail" ]
check "burst: no agents panel left open" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep -qi 'describe a task for a new session'"
finish
