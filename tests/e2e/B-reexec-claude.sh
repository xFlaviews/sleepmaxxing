#!/usr/bin/env bash
# B regression round 2 (Claude), one session, IDLE=15: since c672330 a sleeping
# wrapper re-execs itself (same pid) and the woken session runs in that fresh
# process. Everything that holds a session awake must still work there, the
# idle clock must still run, and the asleep frame's terminal modes (alt
# screen, SGR mouse) must not leak into the woken agent.
#   0  first sleep: re-exec happened (state file consumed, same pid, argv
#      `claude ...`, small RSS); woken session sleeps again in idle+12
#   M  mouse while awake: modes after wake match a never-slept Claude;
#      a click/wheel is not typed into the prompt; motion/clicks don't hold
#      the session forever
#   1  background shell (run_in_background) holds, then sleeps
#   2  background job that `exec`s holds, then sleeps
#   3  background subagent holds, then sleeps
#   4  /loop 1m holds, sleeps once cancelled
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/reexec
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-15}
S=b-rx
PHASES=${PHASES:-0 M 1 2 3 4}
rm -f "$WORK"/{bg,bgx,sub}.txt

flags() { t display -p -t "$S" 'alt=#{alternate_on} any=#{mouse_any_flag} std=#{mouse_standard_flag} btn=#{mouse_button_flag} sgr=#{mouse_sgr_flag}'; }
# The prompt box's input line (the lowest `❯` line).
box_line() { screen "$S" | /usr/bin/grep '❯' | tail -1; }
wake_up() {
    t send-keys -t "$S" -l "x"
    local end=$((SECONDS + 60))
    while [ $SECONDS -lt $end ]; do
        ! asleep "$S" && screen "$S" | /usr/bin/grep -q '❯' && ! screen "$S" | /usr/bin/grep -q 'waking' && break
        sleep 1
    done
    sleep 3; t send-keys -t "$S" BSpace; sleep 1
}
# sleeps_in <label> <max secs>: asleep within max seconds from now.
sleeps_in() {
    local t0=$SECONDS
    if wait_asleep "$S" "$2"; then
        local dt=$((SECONDS - t0)); say "$1: asleep after ${dt}s"
        [ $dt -le $((IDLE + 12)) ] && pass "$1: slept in ${dt}s (<= idle+12)" || fail "$1: took ${dt}s to sleep (> idle+12)"
    else
        fail "$1: never slept in $2 s; held_by=$(st "$S" '.held_by // "-"')"
    fi
}
# holds_until <label> <file> <max secs>: awake until file exists, then sleeps.
holds_until() {
    local end=$((SECONDS + $3)) slept=0 last=""
    while [ $SECONDS -lt $end ] && [ ! -f "$WORK/$2" ]; do
        asleep "$S" && { slept=1; break; }
        local h; h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "$1 held_by: $h" && last=$h
        sleep 3
    done
    [ $slept = 0 ] && pass "$1: awake while it ran (held_by: $last)" || fail "$1: slept while it ran"
    local e2=$((SECONDS + 90)); until [ -f "$WORK/$2" ] || [ $SECONDS -ge $e2 ]; do sleep 2; done
    [ -f "$WORK/$2" ] && pass "$1: job finished ($2)" || fail "$1: job killed ($2 never written)"
    # Claude may take a turn to report the finished job: no timing here.
    wait_asleep "$S" $((IDLE + 90)) && pass "$1: slept after the job" || fail "$1: never slept after the job; held_by=$(st "$S" '.held_by // "-"')"
}

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
W0=$(wrapper "$S")
FRESH=$(flags); say "never-slept Claude modes: $FRESH"
send "$S" "reply with just: ok"
wait_screen "$S" '⏺ ok' 60 || say "no ok reply seen"

for phase in $PHASES; do case $phase in
0)
    sleeps_in "0 first sleep" $((IDLE + 40))
    sleep 2
    w=$(wrapper "$S"); cmd=$(/bin/ps -o command= -p "$w")
    [ "$w" = "$W0" ] && pass "0 same pid asleep ($w)" || fail "0 pid changed $W0 -> $w"
    case "$cmd" in claude*) pass "0 argv asleep: $cmd";; *) fail "0 argv asleep is '$cmd' (expected claude ...)";; esac
    ls "$RT"/sleepmaxxing/*.asleep.json >/dev/null 2>&1 && fail "0 asleep state file left behind: $(ls "$RT"/sleepmaxxing/*.asleep.json)" || pass "0 asleep state file consumed"
    rss=$(tree_rss "$w"); [ "$rss" -lt 8000 ] && pass "0 asleep tree RSS ${rss} KB" || fail "0 asleep tree RSS ${rss} KB"
    /usr/bin/grep -q 're-exec to sleep light failed' "$LOGDIR/$S.log" && fail "0 re-exec failed (log)"
    say "asleep modes: $(flags)"
    wake_up
    say "woken modes: $(flags)"
    sleeps_in "0 woken session idles back to sleep" $((IDLE + 40))
    wake_up ;;
M)
    woke=$(flags); say "M modes after a wake: $woke (fresh: $FRESH)"
    [ "$woke" = "$FRESH" ] && pass "M terminal modes after wake match a never-slept Claude" || fail "M modes after wake '$woke' differ from a never-slept Claude '$FRESH'"
    # What a terminal with these modes sends on a click and a wheel notch.
    # Output after a wake must reach the terminal's scrollback (main screen).
    h0=$(t display -p -t "$S" '#{history_size}')
    send "$S" "Without using tools, reply with the numbers 1 to 60, one per line, then the word HISTEND"
    wait_screen "$S" '^ +HISTEND$' 90 || say "M no HISTEND seen"
    sleep 3; h1=$(t display -p -t "$S" '#{history_size}')
    [ "${h1:-0}" -gt "${h0:-0}" ] && pass "M scrollback grows after a wake ($h0 -> $h1 lines)" || fail "M scrollback did not grow after a wake ($h0 -> $h1, alt=$(t display -p -t "$S" '#{alternate_on}'))"
    t send-keys -t "$S" -l $'\e[<0;20;5M'; t send-keys -t "$S" -l $'\e[<0;20;5m'; t send-keys -t "$S" -l $'\e[<64;20;5M'
    sleep 3
    bl=$(box_line); say "M prompt line after click+wheel: '$bl'"
    echo "$bl" | /usr/bin/grep -q '\[<\|;20;5\|<0;\|<64' && fail "M mouse report typed into the prompt as text: '$bl'" || pass "M click/wheel did not type into the prompt"
    t0=$SECONDS
    # Motion only (button 35 = no button + motion), every 3 s for idle+15 s.
    end=$((SECONDS + IDLE + 15)); slept=0
    while [ $SECONDS -lt $end ]; do t send-keys -t "$S" -l $'\e[<35;30;8M'; asleep "$S" && { slept=1; break; }; sleep 3; done
    [ $slept = 1 ] && say "M motion did not count as use (slept after $((SECONDS - t0))s)" || say "M motion counted as use: awake $((SECONDS - t0))s of motion (held_by=$(st "$S" '.held_by // "-"'))"
    asleep "$S" || sleeps_in "M after the last mouse event" $((IDLE + 40))
    bl=$(box_line); echo "$bl" | /usr/bin/grep -q '\[<\|;30;8' && fail "M motion typed into the prompt: '$bl'"
    wake_up ;;
1)
    send "$S" "Use the Bash tool with run_in_background set to true to run exactly: python3 -c 'import time; time.sleep(60)  # BRXBG' && echo ok > bg.txt   Do not wait for it or check on it. Reply with just: BGSTARTED"
    holds_until "1 background shell" bg.txt 120
    wake_up ;;
2)
    send "$S" "Use the Bash tool with run_in_background set to true to run exactly this (keep the exec): exec python3 -c \"import time; time.sleep(60); open('bgx.txt','w').write('done')  # BRXEXEC\"   Do not wait for it. Reply with just: BGXSTARTED"
    holds_until "2 exec'd background job" bgx.txt 120
    wake_up ;;
3)
    send "$S" "Start a BACKGROUND subagent with the Agent tool (run_in_background: true, general-purpose) whose task is: 'Use Bash in the foreground (timeout 200000) to run exactly: python3 -c \"import time; time.sleep(60)  # BRXSUB\" && echo done > sub.txt then reply done.' Do not wait for it. Reply with just: SUBSTARTED"
    holds_until "3 background subagent" sub.txt 150
    wake_up ;;
4)
    send "$S" "/loop 1m reply with just the word TICK"
    stays_awake "$S" 100 && pass "4 /loop held for 100 s" || fail "4 slept with a /loop pending"
    send "$S" "Cancel the loop now: delete every scheduled cron job / wakeup you created. Then reply with just: STOPPED"
    wait_screen "$S" 'STOPPED' 90 || fail "4 no STOPPED reply"
    sleeps_in "4 after cancelling the loop" $((IDLE + 60)) ;;
esac; done
finish
