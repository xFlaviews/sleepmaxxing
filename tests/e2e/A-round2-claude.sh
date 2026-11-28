#!/usr/bin/env bash
# Round 2 attacks on the F1/F2/F5 fixes (Claude). Every draft is a harmless
# "reply with just: X" so a wrong submit costs nothing.
# a. one input chunk = typed keys + a bracketed paste + typed keys, into a sleeping session
# b. a paste whose newlines are bare LF (no brackets) into a sleeping session
# c. Enter and text in one chunk ("\rabc") as the waking chunk, with a draft
# d. keys with an Enter among them typed while the agent is exiting for sleep
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=r2-claude; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
hex() { printf '%s' "$1" | xxd -p | tr -d '\n' | sed 's/../& /g'; }
send_bytes() { T send-keys -t $S -H $(hex "$1"); }

# a
clear_box $S; check "a: sleeps" force_sleep $S
send_bytes $'reply with just: r2a\e[200~ L1\nr2aL2\e[201~ tail'
wait_woken $S; sleep 4
check "a: nothing submitted" [ "$(submitted_count $S r2a)" = 0 ]
check "a: box = typed + paste + typed (box=[$(draft_text $S)])" [ "$(draft_text $S)" = $'reply with just: r2a L1\nr2aL2 tail' ]

# b
clear_box $S; check "b: sleeps" force_sleep $S
send_bytes $'reply with just: r2b1\nreply with just: r2b2'
wait_woken $S; sleep 4
check "b: line 1 not submitted" [ "$(submitted_count $S r2b1)" = 0 ]
check "b: both lines in the box (box=[$(draft_text $S)])" [ "$(draft_text $S)" = $'reply with just: r2b1\nreply with just: r2b2' ]

# c
clear_box $S; send_text $S "reply with just: r2c"; sleep 3; check "c: sleeps" force_sleep $S
send_bytes $'\rabc'
wait_woken $S; sleep 6
echo "   c: draft submitted $(submitted_count $S r2c) times; box=[$(draft_text $S)]"
check "c: draft not lost (in box or sent with the Enter)" bash -c "[ $(submitted_count $S r2c) -ge 1 ] || [[ '$(draft_text $S)' == *r2c* ]]"
check "c: typed abc not lost" bash -c "[[ '$(draft_text $S)' == *abc* ]] || [ $(submitted_count $S r2cabc) -ge 1 ]"

# d
clear_box $S; send_text $S "reply with just: r2d"; sleep 3
kill -USR1 "$(wpid $S)"; sleep 0.1; send_bytes $'X\rdef'
sleep 4; if is_asleep $S; then send_text $S "W"; fi; wait_woken $S; sleep 6
echo "   d: 'r2dX' submitted $(submitted_count $S r2dX) times, 'r2d' alone $(submitted_count $S r2d); box=[$(draft_text $S)]"
check "d: the Enter submitted draft+X exactly once" [ "$(submitted_count $S r2dX)" = 1 ]
check "d: def left in the box (W only if it stayed asleep)" bash -c "[[ '$(draft_text $S)' == def* ]]"
finish
