#!/usr/bin/env bash
# Tester C: rapid fire. `sleep`/`wake` 20 times in a row with short gaps,
# then keys typed while the agent is still exiting for sleep (the 15 s kill
# grace window). Afterwards exactly one claude must run under the wrapper,
# nothing orphaned, CPU sane, and keys typed during the exit must not vanish.
# Cost: needs SMX_C_SID (a session under e2e-work/C).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT
SID=${SMX_C_SID:?set SMX_C_SID to a session id saved under e2e-work/C}

new_shell f1
W=$(start_wrapper f1 run --dangerously-skip-permissions --resume "$SID")
wait_prompt f1 60; wait_sid "$W" 30; sleep 2
start=$(date +%s)
for i in $(seq 1 20); do
  smx sleep "$W" >/dev/null 2>&1 &
  sleep 0.$((RANDOM % 9 + 1))
  smx wake "$W" >/dev/null 2>&1
  sleep 0.$((RANDOM % 9 + 1))
done
wait
note "20 rounds in $(( $(date +%s) - start )) s"
check "rapid: wrapper alive" alive "$W"
# settle: either asleep or awake with one claude
sleep 20
claudes=$(for p in $(descendants "$W"); do /bin/ps -o comm= -p "$p"; done | /usr/bin/grep -c '^claude$')
note "asleep=$(st "$W" asleep) claudes under wrapper=$claudes"
if [ "$(st "$W" asleep)" = True ]; then check "rapid: asleep holds no claude" [ "$claudes" -eq 0 ]
else check "rapid: awake holds exactly one claude" [ "$claudes" -eq 1 ]; fi
strays=""
for p in $(our_claudes); do echo " $(descendants "$W" | tr '\n' ' ') " | /usr/bin/grep -q " $p " || strays="$strays $p"; done
check "rapid: every claude of ours is under the wrapper" [ -z "$strays" ]
[ -n "$strays" ] && note "strays:$strays"
c=$(/bin/ps -o %cpu= -p "$W" | tr -d ' ' | cut -d. -f1)
check "rapid: wrapper CPU sane ($c%)" [ "${c:-0}" -lt 50 ]

# Make sure it is awake and usable.
[ "$(st "$W" asleep)" = True ] && T send-keys -t f1 "x" && wait_awake_child "$W" 30 && sleep 4 && T send-keys -t f1 BSpace
sleep 1
T send-keys -t f1 "m"; sleep 1
check "rapid: keys reach Claude afterwards" sh -c "tmux -L smx-C capture-pane -p -t f1 | grep -q '❯[^a-zA-Z]*m'"
T send-keys -t f1 BSpace; sleep 1

# Keys typed while Claude is exiting for sleep.
smx sleep "$W" >/dev/null &
sleep 0.15  # SIGUSR1 delivered and claude SIGTERMed; now type while it exits
for _ in $(seq 1 30); do T send-keys -t f1 "z"; sleep 0.03; done
wait_asleep "$W" 30
note "sent z's while exiting; asleep now"
T send-keys -t f1 "Q"
wait_awake_child "$W" 30; sleep 5
line=$(screen f1 | /usr/bin/grep '❯' | tail -1)
note "prompt after wake: $line"
check "keys typed during the sleep exit are not lost (prompt has a z)" sh -c "echo \"\$1\" | grep -q 'z'" _ "$line"
check "wake key arrived" sh -c "echo \"\$1\" | grep -q 'Q'" _ "$line"
T send-keys -t f1 C-u; sleep 0.5; T send-keys -t f1 C-c; sleep 0.5; T send-keys -t f1 C-c
wait_gone 20 "$W" && pass "exit" || fail "exit"
wait_shell f1 10
check_terminal_sane f1 "rapid exit"
summary
