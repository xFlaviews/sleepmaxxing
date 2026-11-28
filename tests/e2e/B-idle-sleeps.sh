#!/usr/bin/env bash
# B attack 8 (Claude): an idle session with nothing running must sleep within
# idle + ~10 s, even with the user's status line (omc HUD) and Claude's own
# footer redrawing. Then a key must wake it into the same conversation.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/idle
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=${S:-b-idle}

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; screen "$S"; finish; }
sleep 3
send "$S" "reply with just: PINEAPPLE"
wait_screen "$S" 'PINEAPPLE' 60 || fail "no reply"
# The reply is on screen; the turn ends a moment later.
t0=$SECONDS
trace_idle "$S" $((IDLE + 40)) "$LOGDIR/idle-trace-$S"
if wait_asleep "$S" $((IDLE + 40)); then
    dt=$((SECONDS - t0))
    say "asleep ${dt}s after the reply appeared (idle=$IDLE)"
    if [ "$dt" -le $((IDLE + 12)) ]; then pass "idle Claude slept in ${dt}s (<= idle+12)"; else fail "idle Claude took ${dt}s to sleep (> idle+12)"; fi
else
    fail "idle Claude never slept within $((IDLE + 40))s; held_by=$(st "$S" '.held_by // "-"')"
    screen "$S" | tail -8
fi

w=$(wrapper "$S")
rss=$(tree_rss "$w")
say "tree RSS asleep: ${rss} KB"
[ "${rss:-0}" -lt 30000 ] && pass "asleep tree RSS ${rss} KB" || fail "asleep tree RSS ${rss} KB (agent still running?)"
screen "$S" | /usr/bin/grep -q 'asleep' && pass "sleep badge drawn" || fail "no sleep badge on screen"

sid=$(st "$S" .session_id)
t send-keys -t "$S" -l "x"
if wait_screen "$S" 'PINEAPPLE' 30 && ! asleep "$S"; then
    sid2=$(st "$S" .session_id)
    [ "$sid" = "$sid2" ] && pass "woke into the same conversation ($sid)" || fail "woke into $sid2, slept as $sid"
else
    fail "did not wake with the earlier answer on screen"
fi
finish
