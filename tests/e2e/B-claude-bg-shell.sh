#!/usr/bin/env bash
# B attack 2 (Claude): a background Bash job (run_in_background) outlives the
# turn. With an idle threshold of 20 s the session must stay awake until the
# job finishes (bg.txt appears), and then go to sleep.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/bg
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-bg
rm -f "$WORK/bg.txt"

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "Use the Bash tool with run_in_background set to true to run exactly: sleep 150; echo bg-done > bg.txt   Do not wait for it or check on it. Reply with just: BGSTARTED"
wait_screen "$S" 'BGSTARTED' 60 || fail "no BGSTARTED reply"
say "turn over, background job running; watching until bg.txt appears"
end=$((SECONDS + 170)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/bg.txt" ]; do
    asleep "$S" && { slept=1; say "asleep while bg job running"; break; }
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "awake while the background shell ran" || fail "slept with a background shell running"
# If it slept, the job was killed with claude: bg.txt never appears.
sleep 5
[ -f "$WORK/bg.txt" ] && pass "background job completed (bg.txt)" || fail "background job never wrote bg.txt (killed?)"
wait_asleep "$S" $((IDLE + 90)) && pass "slept once the job ended" || fail "never slept after the job ended; held_by=$(st "$S" '.held_by // "-"')"
finish
