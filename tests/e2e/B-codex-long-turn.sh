#!/usr/bin/env bash
# B attacks 6 + 8 (Codex): a long turn (sleep 90 via shell) with idle 20 s
# must stay awake until task_complete and then sleep within idle + ~10 s;
# Codex's redrawing status/spinner must not keep it awake once idle.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-long
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxlong
rm -f "$WORK/cx.txt"

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|To get started|OpenAI Codex' 40 || { fail "codex never drew"; screen "$S"; finish; }
sleep 4
send "$S" "Run the shell command: sleep 90 && echo cx-done > cx.txt   then reply with just: CXDONE"
say "turn started; watching 95 s"
if stays_awake "$S" 95; then pass "awake through a 90 s Codex turn"; else fail "slept during a running Codex turn"; screen "$S" | tail -10; fi
# Match Codex's answer line, not the prompt that contains the word; Codex may
# split the sleep into several polls, so the turn can run past the 95 s watch.
wait_screen "$S" '• CXDONE' 90 && [ -f "$WORK/cx.txt" ] && pass "turn completed (cx.txt)" || fail "cx.txt missing / no CXDONE"
t0=$SECONDS
if wait_asleep "$S" $((IDLE + 60)); then
    dt=$((SECONDS - t0))
    [ "$dt" -le $((IDLE + 12)) ] && pass "idle Codex slept ${dt}s after the turn" || fail "idle Codex took ${dt}s to sleep (> idle+12)"
else
    fail "idle Codex never slept; held_by=$(st "$S" '.held_by // "-"')"
fi
sid=$(st "$S" .session_id)
t send-keys -t "$S" -l "x"
sleep 15
! asleep "$S" && [ "$(st "$S" .session_id)" = "$sid" ] && pass "woke into the same Codex session $sid" || fail "wake failed or switched session"

# Interrupted turn: press Esc while the model is generating (no shell
# command: Codex's Esc aborts the turn but leaves a running exec alive as a
# background terminal, which rightly holds the session), then leave it idle:
# it must sleep within idle + ~12 s of the abort.
t send-keys -t "$S" BSpace; sleep 1
send "$S" "Without running any commands, write a 3000-word essay on the history of bridges."
sleep 8
t send-keys -t "$S" Escape
say "Esc sent mid-turn"
sleep 2; t send-keys -t "$S" Escape
t0=$SECONDS
if wait_asleep "$S" $((IDLE + 60)); then
    dt=$((SECONDS - t0))
    [ "$dt" -le $((IDLE + 12)) ] && pass "slept ${dt}s after an interrupted turn" || fail "took ${dt}s to sleep after an interrupted turn"
else
    fail "never slept after an interrupted turn; held_by=$(st "$S" '.held_by // "-"')"; screen "$S" | tail -6
fi
finish
