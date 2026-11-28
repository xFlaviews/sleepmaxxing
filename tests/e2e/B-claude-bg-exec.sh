#!/usr/bin/env bash
# B attack 2b (Claude): a background Bash job whose shell `exec`s its
# command. has_tool_processes() (session.rs:328) recognizes background
# shells by `shell-snapshots` in the argv of claude's direct children; after
# `exec` the child's argv is the command's, so the hold may vanish and the
# sleep kills the job. Expect: awake until bgx.txt appears.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/bgx
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-bgx
rm -f "$WORK/bgx.txt"

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "Use the Bash tool with run_in_background set to true to run exactly this (keep the exec): exec python3 -c \"import time; time.sleep(120); open('bgx.txt','w').write('done')  # BGXMARK\"   Do not wait for it. Reply with just: BGXSTARTED"
end=$((SECONDS + 60)); until /usr/bin/pgrep -f BGXMARK >/dev/null || [ $SECONDS -ge $end ]; do sleep 1; done
p=$(/usr/bin/pgrep -f BGXMARK | head -1)
[ -n "$p" ] || { fail "background job never started"; screen "$S" | tail -12; finish; }
say "job pid $p: $(/bin/ps -o ppid=,command= -p "$p" | cut -c1-80)"
end=$((SECONDS + 135)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/bgx.txt" ]; do
    if asleep "$S"; then slept=1; say "asleep; job alive: $(/bin/ps -o pid= -p "$p" || echo no)"; break; fi
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "awake while the exec'd background job ran" || fail "slept while the exec'd background job ran"
end=$((SECONDS + 130)); until [ -f "$WORK/bgx.txt" ] || [ $SECONDS -ge $end ] || ! /bin/ps -p "$p" >/dev/null; do sleep 2; done
sleep 2
[ -f "$WORK/bgx.txt" ] && pass "background job completed (bgx.txt)" || fail "background job killed (bgx.txt never written)"
finish
