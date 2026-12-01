#!/usr/bin/env bash
# B regression round 2 (Codex), one session, IDLE=20: holds after a sleep ->
# re-exec -> wake cycle. The woken session runs in the fresh process that
# restored the Codex session file/id from the asleep state file.
#   0  first sleep re-execs (same pid, argv `codex ...`, state file consumed,
#      id kept); woken by Enter (which only wakes) it idles back to sleep
#   1  a 45 s Codex turn holds the woken session, then it sleeps
#   2  a Codex background terminal holds the woken session, then it sleeps
#   3  every wake resumed the original conversation id
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/rx-cx
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-rxcx
rm -f "$WORK"/{turn,cxbg}.txt "$LOGDIR/$S.log"

wake_up() {
    t send-keys -t "$S" Enter
    local end=$((SECONDS + 60))
    while [ $SECONDS -lt $end ]; do ! asleep "$S" && ! screen "$S" | /usr/bin/grep -q 'waking' && break; sleep 1; done
    sleep 8
}
# send, and if the prompt is still sitting unsent in the box 6 s later (seen
# once 8 s after a resume: Codex dropped the separate Enter), press Enter again
# and say so; the hold under test needs the turn to have started.
send_cx() {
    send "$S" "$1"; sleep 6
    if screen "$S" | /usr/bin/grep -A1 '^›' | /usr/bin/grep -qF "${1:0:40}" && ! screen "$S" | /usr/bin/grep -q 'esc to interrupt'; then
        say "NOTE: Enter after a resume left the prompt unsent; pressing Enter again"; t send-keys -t "$S" Enter
    fi
}
sleeps_in() {
    local t0=$SECONDS
    if wait_asleep "$S" "$2"; then
        local dt=$((SECONDS - t0)); say "$1: asleep after ${dt}s"
        [ $dt -le $((IDLE + 12)) ] && pass "$1: slept in ${dt}s (<= idle+12)" || fail "$1: took ${dt}s to sleep (> idle+12)"
    else fail "$1: never slept in $2 s; held_by=$(st "$S" '.held_by // "-"')"; fi
}

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 4
W0=$(wrapper "$S")
send "$S" "reply with just: RXONE"
wait_screen "$S" '• RXONE' 90 || say "no RXONE reply seen"
sleep 3
ID=$(st "$S" '.session_id // ""'); say "conversation $ID"
[ -n "$ID" ] || fail "no session id after the first turn"

# 0
sleeps_in "0 first sleep" $((IDLE + 40))
sleep 2
w=$(wrapper "$S"); cmd=$(/bin/ps -o command= -p "$w")
[ "$w" = "$W0" ] && pass "0 same pid asleep" || fail "0 pid changed $W0 -> $w"
case "$cmd" in codex*) pass "0 argv asleep: $cmd";; *) fail "0 argv asleep '$cmd'";; esac
ls "$RT"/sleepmaxxing/*.asleep.json >/dev/null 2>&1 && fail "0 asleep state file left behind" || pass "0 asleep state file consumed"
[ "$(st "$S" '.session_id // ""')" = "$ID" ] && pass "0 id kept across the re-exec" || fail "0 id after re-exec '$(st "$S" '.session_id // ""')' != $ID"
wake_up
say "woken modes: $(t display -p -t "$S" 'alt=#{alternate_on} any=#{mouse_any_flag} sgr=#{mouse_sgr_flag}')"
[ "$(st "$S" '.session_id // ""')" = "$ID" ] && pass "0 woken session tracks $ID" || fail "0 woken session tracks '$(st "$S" '.session_id // ""')'"
sleeps_in "0 woken (Enter) session idles back to sleep" $((IDLE + 40))
wake_up

# 1
send_cx "Run the shell command: sleep 45 && echo t > turn.txt   then reply with just: TURNDONE"
stays_awake "$S" 45 && pass "1 awake through a 45 s turn after a re-exec wake" || { fail "1 slept mid-turn after a re-exec wake"; screen "$S" | tail -5; }
end=$((SECONDS + 40)); until [ -f "$WORK/turn.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
[ -f "$WORK/turn.txt" ] && pass "1 turn finished" || fail "1 turn.txt missing"
wait_screen "$S" '• TURNDONE' 30
sleeps_in "1 after the turn" $((IDLE + 40))
wake_up

# 2
send_cx "Call exec_command with cmd 'sleep 75; echo cxbg > cxbg.txt' and yield_time_ms 1000. No nohup, no &. Do not poll or wait for it afterwards: end your turn right away by replying with just: CX_BG_OK"
end=$((SECONDS + 90)); slept=0; last=""
while [ $SECONDS -lt $end ] && [ ! -f "$WORK/cxbg.txt" ]; do
    [ -n "$(wrapper "$S")" ] || { fail "2 wrapper process gone (pane: $(/bin/ps -o command= -p "$(/bin/ps -axo pid=,ppid= | awk -v p="$(wpid "$S")" '$2==p {print $1; exit}')"))"; screen "$S" | tail -12; break; }
    asleep "$S" && { slept=1; say "asleep; footer: $(screen "$S" | /usr/bin/grep 'background terminal')"; break; }
    h=$(st "$S" '.held_by // "-"'); [ "$h" != "$last" ] && say "2 held_by: $h" && last=$h
    sleep 3
done
[ $slept = 0 ] && pass "2 awake while a background terminal ran" || fail "2 slept while a background terminal ran"
end=$((SECONDS + 90)); until [ -f "$WORK/cxbg.txt" ] || [ $SECONDS -ge $end ]; do sleep 3; done
[ -f "$WORK/cxbg.txt" ] && pass "2 background job finished" || fail "2 cxbg.txt never written"
wait_asleep "$S" $((IDLE + 60)) && pass "2 slept after the background terminal ended" || fail "2 never slept after it; held_by=$(st "$S" '.held_by // "-"')"

# 3
ids=$(/usr/bin/grep 'resume with' "$LOGDIR/$S.log" | /usr/bin/grep -o '[0-9a-f]\{8\}-[0-9a-f-]\{27\}' | sort -u)
say "resumed ids: $(echo $ids)"
[ "$ids" = "$ID" ] && pass "3 every wake resumed $ID" || fail "3 resumed ids '$ids' != $ID"
finish
