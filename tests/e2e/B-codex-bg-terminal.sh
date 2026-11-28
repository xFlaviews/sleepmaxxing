#!/usr/bin/env bash
# B attack 6b (Codex): Codex 0.17x has background terminals that outlive a
# turn ("1 background terminal running · /ps to view"). The wrapper only
# reads task_started/task_complete from the session file, so once the turn
# ends a still-running background terminal does not hold the session.
# Expectation (README: "a background shell ... is running" keeps a session
# awake): stay awake until the job writes cxbg.txt.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-bg
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxbg
rm -f "$WORK/cxbg.txt"

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 4
MODE=${MODE:-terminal}
if [ "$MODE" = nohup ]; then
    # What Codex chose on its own when asked for "a background terminal".
    send "$S" "Run exactly this and end your turn without waiting: nohup sh -c 'sleep 120; echo cxbg > cxbg.txt' >/dev/null 2>&1 </dev/null &   Then reply with just: CX_BG_OK"
else
    # Codex's own background terminal: exec_command returns after yield_time_ms
    # and the process keeps running in a Codex-owned session (/ps lists it).
    send "$S" "Call exec_command with cmd 'sleep 120; echo cxbg > cxbg.txt' and yield_time_ms 1000. No nohup, no &. Do not poll or wait for it afterwards: end your turn right away by replying with just: CX_BG_OK"
fi
end=$((SECONDS + 120))
until /usr/bin/grep -q 'CX_BG_OK' <(screen "$S" | /usr/bin/grep -v 'reply with just') || [ $SECONDS -ge $end ]; do sleep 2; done
/usr/bin/pgrep -f 'echo cxbg' >/dev/null && say "job process alive at turn end: $(/usr/bin/pgrep -f 'echo cxbg' | tr '\n' ' ')" || say "job process NOT found at turn end"
screen "$S" | /usr/bin/grep -E 'background terminal|CX_BG_OK' | head -3
end=$((SECONDS + 130)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/cxbg.txt" ]; do
    if asleep "$S"; then
        slept=1; say "asleep; job process alive after sleep: $(/usr/bin/pgrep -f 'echo cxbg' | tr '\n' ' ')"
        screen "$S" | tail -6; break
    fi
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "awake while Codex's background terminal ran" || fail "slept while Codex's background terminal ran"
# The job may live in Codex's app-server daemon and survive the TUI: wait
# out its full 120 s before calling it killed.
end=$((SECONDS + 130)); until [ -f "$WORK/cxbg.txt" ] || [ $SECONDS -ge $end ]; do sleep 3; done
[ -f "$WORK/cxbg.txt" ] && pass "background job completed (cxbg.txt)" || fail "background job killed: cxbg.txt never written"
finish
