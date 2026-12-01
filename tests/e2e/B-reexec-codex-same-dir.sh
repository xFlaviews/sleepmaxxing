#!/usr/bin/env bash
# B regression round 2 (Codex): another Codex starts in A's directory while A
# is asleep (in the re-exec'd process, whose own start time is the re-exec).
# MODE:
#   plain    an unwrapped codex P prompts while A sleeps
#   wrapped  a wrapped codex B prompts while A sleeps
#   twin     plain P sends A's exact first prompt while A sleeps
# A must wake into its own conversation, never track the other one, hold
# through its own turn, and on a later sleep/wake resume its own id again
# (or stay awake as ambiguous).
set -u
MODE=${MODE:-plain}
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/rx-same-$MODE
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
A=b-rxA$MODE; P=b-rxP$MODE
rm -f "$WORK/a.txt"
REAL=$(command -v codex)
FIRST="reply with just: ALPHAONE"
[ "$MODE" = twin ] && FIRST="reply with just the word TWINS and nothing else"

start "$A" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$A" '›|OpenAI Codex' 40 || { fail "codex A never drew"; finish; }
sleep 4
send "$A" "$FIRST"
wait_screen "$A" '• (ALPHAONE|TWINS)' 90 || say "A: no first reply"
sleep 3
ID=$(st "$A" '.session_id // ""'); say "A conversation $ID"
wait_asleep "$A" $((IDLE + 40)) && pass "A slept (re-exec)" || { fail "A never slept; held_by=$(st "$A" '.held_by // "-"')"; finish; }

if [ "$MODE" = wrapped ]; then
    start "$P" codex 600 --dangerously-bypass-approvals-and-sandbox
else
    B_SESSIONS+=("$P")
    t new-session -d -s "$P" -x 120 -y 32 -c "$WORK" "$REAL --dangerously-bypass-approvals-and-sandbox; sleep 600"
fi
wait_screen "$P" '›|OpenAI Codex' 40 || fail "P never drew"
sleep 4
PPROMPT="reply with just: PAPAONE"; [ "$MODE" = twin ] && PPROMPT=$FIRST
send "$P" "$PPROMPT"
wait_screen "$P" '• (PAPAONE|TWINS)' 90 || say "P: no reply"
sleep 3
asleep "$A" && pass "A still asleep while P worked" || fail "A woke by itself"
[ "$(st "$A" '.session_id // ""')" = "$ID" ] && pass "asleep A still names $ID" || fail "asleep A names '$(st "$A" '.session_id // ""')'"

t send-keys -t "$A" Enter
sleep 15
/usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1 | /usr/bin/grep -q "$ID" && pass "A resumed its own id" || fail "A resumed: $(/usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1)"
screen "$A" | /usr/bin/grep -q 'PAPAONE' && fail "A's woken screen shows P's conversation"
sa=$(st "$A" '.session_id // ""'); say "woken A tracks '$sa', held=$(st "$A" '.held_by // "-"')"
[ -z "$sa" ] || [ "$sa" = "$ID" ] && pass "woken A tracks its own id or none" || fail "woken A tracks '$sa' (not $ID)"

send "$A" "Run the shell command: sleep 40 && echo a-done > a.txt   then reply with just: ALPHATWO"
sleep 5
send "$P" "reply with just: PAPATWO"
stays_awake "$A" 40 && pass "A awake during its own turn" || { fail "A slept mid-turn"; screen "$A" | tail -4; }
end=$((SECONDS + 40)); until [ -f "$WORK/a.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
[ -f "$WORK/a.txt" ] && pass "A's turn finished" || fail "A's turn killed"
sleep 6
sa=$(st "$A" '.session_id // ""'); say "after A's turn: A tracks '$sa'"
[ -z "$sa" ] || [ "$sa" = "$ID" ] && pass "A never adopted P's conversation" || fail "A adopted '$sa' (own is $ID)"
if wait_asleep "$A" $((IDLE + 30)); then
    t send-keys -t "$A" Enter; sleep 15
    /usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1 | /usr/bin/grep -q "$ID" && pass "second wake resumed own id" || fail "second wake: $(/usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1)"
    screen "$A" | /usr/bin/grep -q 'ALPHATWO' && pass "second wake shows A's conversation" || fail "second wake screen lacks ALPHATWO"
else
    h=$(st "$A" '.held_by // "-"'); say "A stays awake: $h"
    echo "$h" | /usr/bin/grep -qi 'apart\|ambig' && pass "A held as ambiguous" || fail "A never sleeps for an unexpected reason: $h"
fi
finish
