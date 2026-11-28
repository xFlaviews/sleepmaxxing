#!/usr/bin/env bash
# B round 2 (Claude), one session, IDLE=15:
#  a) regression: 60 s foreground Bash wait must hold
#  b) regression: background Bash (run_in_background) must hold until it ends
#  c) NEW: a background job that daemonizes (forks, parent exits, job's
#     parent becomes 1). Claude considers the shell finished. Whether or not
#     the wrapper holds, the sleep must not kill the job: it must still
#     write dmn.txt after the session sleeps.
#  d) regression: a long streamed answer must finish before the sleep
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/dmn
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-15}
S=b-dmn
rm -f "$WORK"/{fg,bg,dmn}.txt

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3

# a) foreground wait
send "$S" "Use the Bash tool in the FOREGROUND (do not set run_in_background), timeout 200000, to run exactly: python3 -c 'import time; time.sleep(60)  # BDFGMARK' && echo ok > fg.txt   Then reply with just: AOK"
end=$((SECONDS + 60)); until /usr/bin/pgrep -f BDFGMARK >/dev/null || [ $SECONDS -ge $end ]; do sleep 1; done
/usr/bin/pgrep -f BDFGMARK >/dev/null || fail "a) foreground command never started"
stays_awake "$S" 62 && pass "a) awake during a 60 s foreground call" || fail "a) slept during a foreground call"
end=$((SECONDS + 40)); until [ -f "$WORK/fg.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
[ -f "$WORK/fg.txt" ] && pass "a) fg.txt written" || fail "a) fg.txt missing"
wait_asleep "$S" $((IDLE + 40)) && pass "a) slept after the turn" || fail "a) never slept after the turn; held_by=$(st "$S" '.held_by // "-"')"
t send-keys -t "$S" -l "x"; sleep 12; t send-keys -t "$S" BSpace; sleep 2

# b) background shell
send "$S" "Use the Bash tool with run_in_background true to run exactly: python3 -c 'import time; time.sleep(90)  # BDBGMARK' && echo ok > bg.txt   Do not wait for it. Reply with just: BOK"
end=$((SECONDS + 60)); until /usr/bin/pgrep -f BDBGMARK >/dev/null || [ $SECONDS -ge $end ]; do sleep 1; done
end=$((SECONDS + 110)); slept=0
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/bg.txt" ]; do asleep "$S" && { slept=1; break; }; sleep 3; done
[ $slept = 0 ] && pass "b) awake while the background shell ran (held_by seen: $(st "$S" '.held_by // "-"'))" || fail "b) slept while the background shell ran"
sleep 3; [ -f "$WORK/bg.txt" ] && pass "b) bg.txt written" || fail "b) bg.txt missing"
wait_asleep "$S" $((IDLE + 60)) && pass "b) slept after the job ended" || fail "b) never slept after the job; held_by=$(st "$S" '.held_by // "-"')"
t send-keys -t "$S" -l "x"; sleep 12; t send-keys -t "$S" BSpace; sleep 2

# c) daemonized job
send "$S" "Use the Bash tool (foreground is fine) to run exactly: nohup python3 -c 'import time; time.sleep(75); open(\"dmn.txt\",\"w\").write(\"ok\")  # BDMNMARK' >/dev/null 2>&1 </dev/null & disown; echo launched   Reply with just: COK"
end=$((SECONDS + 60)); until /usr/bin/pgrep -f BDMNMARK >/dev/null || [ $SECONDS -ge $end ]; do sleep 1; done
p=$(/usr/bin/pgrep -f BDMNMARK | head -1)
[ -n "$p" ] && say "c) daemon pid $p ppid $(/bin/ps -o ppid= -p "$p")" || fail "c) daemon never started"
if wait_asleep "$S" 70; then say "c) session slept with the daemon alive=$(/bin/ps -p "$p" >/dev/null && echo yes || echo no), held_by before: -"; else say "c) session held: $(st "$S" '.held_by // "-"')"; fi
end=$((SECONDS + 90)); until [ -f "$WORK/dmn.txt" ] || [ $SECONDS -ge $end ] || ! /bin/ps -p "${p:-1}" >/dev/null; do sleep 2; done
sleep 2; [ -f "$WORK/dmn.txt" ] && pass "c) daemonized job survived and wrote dmn.txt" || fail "c) daemonized job died (dmn.txt never written)"
asleep "$S" || wait_asleep "$S" $((IDLE + 40)) || fail "c) never slept after the daemon; held_by=$(st "$S" '.held_by // "-"')"
t send-keys -t "$S" -l "x"; sleep 12; t send-keys -t "$S" BSpace; sleep 2

# d) long answer
send "$S" "Without using any tools, write in your reply a 1500-word essay on the history of maps, ending with the line: MAPS-END-MARK"
wait_asleep "$S" 300
sid=$(st "$S" .session_id); tr=$(ls ~/.claude/projects/*/"$sid".jsonl 2>/dev/null | head -1)
/usr/bin/grep '"type":"assistant"' "$tr" | tail -1 | /usr/bin/grep -q 'MAPS-END-MARK' && pass "d) answer finished before sleeping" || fail "d) slept before the answer finished"
finish
