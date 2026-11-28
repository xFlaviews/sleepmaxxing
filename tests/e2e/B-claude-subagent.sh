#!/usr/bin/env bash
# B attack 3 (Claude): subagents longer than the idle threshold.
#  a) a foreground subagent that waits 90 s in a foreground Bash call (python,
#     since Claude Code blocks a bare foreground `sleep N`); main turn blocked on it
#  b) a BACKGROUND subagent (Agent tool, run_in_background) that only writes
#     a long text with the Write tool: no shell process, and the main turn
#     has already ended, so the screen looks idle.
# Both must hold the session awake until the subagent finishes.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/sub
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-sub
rm -f "$WORK/sub.txt" "$WORK/essay.md"

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "Use the Agent tool (foreground, general-purpose) with this task: 'Use Bash in the foreground to run exactly: python3 -c \"import time; time.sleep(90)  # BSUBMARK\" && echo sub-done > sub.txt (timeout 200000), then reply done.' When it returns, reply with just: SUBOK"
say "a) foreground subagent; watching 100 s"
if stays_awake "$S" 100; then pass "a) awake during a foreground subagent"; else fail "a) slept during a foreground subagent"; screen "$S" | tail -12; fi
wait_screen "$S" 'SUBOK' 60 && [ -f "$WORK/sub.txt" ] && pass "a) subagent finished (sub.txt)" || fail "a) sub.txt missing / no SUBOK"

send "$S" "Start a BACKGROUND subagent with the Agent tool (run_in_background: true) whose task is: 'Write a 2500-word essay on the history of lighthouses, then save it with the Write tool to essay.md. Do not use Bash.' Do not wait for it. Reply with just: BGAGENT"
wait_screen "$S" 'BGAGENT' 60 || fail "b) no BGAGENT reply"
say "b) main turn over, background subagent writing; watching until essay.md exists"
end=$((SECONDS + 240)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/essay.md" ]; do
    asleep "$S" && { slept=1; say "asleep while background subagent running"; screen "$S" | tail -6; break; }
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "b) awake while the background subagent ran" || fail "b) slept with a background subagent running"
sleep 10
[ -f "$WORK/essay.md" ] && pass "b) background subagent finished (essay.md, $(wc -w < "$WORK/essay.md") words)" || fail "b) essay.md never written (subagent killed?)"
wait_asleep "$S" $((IDLE + 90)) && pass "slept after all work ended" || fail "never slept after work ended; held_by=$(st "$S" '.held_by // "-"')"
finish
