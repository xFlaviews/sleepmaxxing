#!/usr/bin/env bash
# B round 2 (Codex): attack on the "N background terminal(s) running" hold.
# Start a long Codex background terminal, end the turn, then kill the job
# from outside before the idle time. The hold must go away and the session
# must sleep (never-sleep check); also checks the hold is visible while it runs.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-killed
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxkill

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 4
send "$S" "Call exec_command with cmd 'sleep 300; echo cxk > cxk.txt' and yield_time_ms 1000. No nohup, no &. Do not poll or wait for it afterwards: end your turn right away by replying with just: CX_K_OK"
end=$((SECONDS + 120))
until /usr/bin/grep -q 'CX_K_OK' <(screen "$S" | /usr/bin/grep -v 'reply with just') || [ $SECONDS -ge $end ]; do sleep 2; done
sleep 3
screen "$S" | /usr/bin/grep -iE 'background terminal' | head -2
stays_awake "$S" $((IDLE + 10)) && pass "held while the background terminal runs ($(st "$S" '.held_by // "-"'))" || fail "slept with a background terminal running"
p=$(/usr/bin/pgrep -f 'echo cxk' | head -1)
say "killing job pid ${p:-none}"
[ -n "$p" ] && pkill -f 'echo cxk'
sleep 3
screen "$S" | /usr/bin/grep -iE 'background terminal' | head -2 || true
t0=$SECONDS
if wait_asleep "$S" $((IDLE + 60)); then pass "slept $((SECONDS - t0)) s after the job was killed"
else fail "never slept after the job was killed; held_by=$(st "$S" '.held_by // "-"')"; screen "$S" | tail -5; fi
finish
