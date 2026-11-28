#!/usr/bin/env bash
# B attack 5 (Claude): scheduled work that lives only inside the claude
# process must hold the session awake past the idle threshold (20 s):
#  a) /loop on a 1-minute interval (CronCreate / ScheduleWakeup): ticks keep
#     arriving; after the loop is cancelled, the session sleeps.
#  b) the Monitor tool watching a slow command: held until it ends.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/loop
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-loop
rm -f "$WORK/mon.txt"

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "/loop 1m reply with just the word TICK and the current time from the date command"
say "a) loop started; watching 150 s"
if stays_awake "$S" 150; then pass "a) awake for 150 s with a /loop pending"; else fail "a) slept with a /loop pending"; fi
ticks=$(screen "$S" | /usr/bin/grep -c 'TICK')
t capture-pane -p -S -500 -t "$S" | /usr/bin/grep -c 'TICK' | { read -r n; say "TICK lines in scrollback: $n"; [ "$n" -ge 2 ] && pass "a) loop kept firing ($n TICKs)" || fail "a) loop fired $n times in 150 s"; }
held=$(st "$S" '.held_by // "-"'); say "held_by while looping: $held"
send "$S" "Cancel the loop now: delete every scheduled cron job / wakeup you created. Then reply with just: STOPPED"
wait_screen "$S" 'STOPPED' 90 || fail "a) no STOPPED reply"
if wait_asleep "$S" $((IDLE + 45)); then pass "a) slept after the loop was cancelled"; else fail "a) never slept after cancelling the loop; held_by=$(st "$S" '.held_by // "-"')"; fi

t send-keys -t "$S" -l "x"; sleep 15; t send-keys -t "$S" BSpace
wait_screen "$S" '❯' 30
send "$S" "Use the Monitor tool (not Bash) to watch this command: for i in 1 2 3; do sleep 30; echo mon\$i; done; echo fin > mon.txt   Reply with just MONSTARTED right after starting it, and do not wait for it."
wait_screen "$S" 'MONSTARTED' 90 || say "b) no MONSTARTED (Monitor tool may be unavailable)"
end=$((SECONDS + 110)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/mon.txt" ]; do
    asleep "$S" && { slept=1; break; }
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "b) awake while Monitor ran" || fail "b) slept while Monitor ran"
sleep 3
[ -f "$WORK/mon.txt" ] && pass "b) monitored command completed" || fail "b) monitored command never finished (killed?)"
finish
