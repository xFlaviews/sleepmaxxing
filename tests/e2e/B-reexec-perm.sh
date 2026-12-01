#!/usr/bin/env bash
# B regression round 2 (Claude): a permission prompt in a session woken from a
# re-exec'd sleep. The woken process must still see the dialog as a hold
# (sleeping would drop the pending tool call), refuse a forced sleep, and
# sleep once the dialog is answered. Also: the permission mode chosen before
# the sleep (manual) comes back after the re-exec.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/rx-perm
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-15}
S=b-rxperm
rm -f "$WORK/perm.txt"

start "$S" run "$IDLE"
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 8
screen "$S" | /usr/bin/grep -q 'Continue without' && { t send-keys -t "$S" Enter; sleep 4; }
# Manual mode, so Bash asks first (the user's default may be auto mode).
for i in 1 2 3 4 5 6; do screen "$S" | /usr/bin/grep -q 'manual mode on' && break; t send-keys -t "$S" BTab; sleep 1; done
screen "$S" | /usr/bin/grep -q 'manual mode on' || say "could not find manual mode; footer: $(screen "$S" | tail -2 | tr '\n' ' ')"
send "$S" "reply with just: ok"
wait_asleep "$S" $((IDLE + 50)) && pass "slept (re-exec)" || { fail "never slept; held_by=$(st "$S" '.held_by // "-"')"; screen "$S" | tail -15; finish; }
case "$(/bin/ps -o command= -p "$(wrapper "$S")")" in claude*) pass "asleep as claude ...";; *) fail "asleep argv: $(/bin/ps -o command= -p "$(wrapper "$S")")";; esac
t send-keys -t "$S" -l "x"; sleep 12; t send-keys -t "$S" BSpace; sleep 2
asleep "$S" && { fail "did not wake"; finish; }
screen "$S" | /usr/bin/grep -q 'manual mode on' && pass "manual mode kept across the re-exec" || say "footer after wake: $(screen "$S" | tail -2 | tr '\n' ' ')"
send "$S" "use the Bash tool to run exactly: touch perm.txt"
wait_screen "$S" 'Do you want to proceed' 60 || { fail "no permission prompt after the wake"; screen "$S" | tail -8; finish; }
stays_awake "$S" $((IDLE + 25)) && pass "awake past idle with the prompt open (held_by=$(st "$S" '.held_by // "-"'))" || fail "slept with a permission prompt open"
smx sleep "$(wrapper "$S")" >/dev/null 2>&1; sleep 2
asleep "$S" && fail "forced sleep went through a permission prompt" || pass "forced sleep refused: $(st "$S" '.refused[1] // "-"')"
screen "$S" | /usr/bin/grep -q 'Do you want to proceed' && pass "prompt still on screen" || fail "prompt gone"
t send-keys -t "$S" Enter
end=$((SECONDS + 30)); until [ -f "$WORK/perm.txt" ] || [ $SECONDS -ge $end ]; do sleep 1; done
[ -f "$WORK/perm.txt" ] && pass "approved command ran" || fail "perm.txt missing after approving"
wait_asleep "$S" $((IDLE + 50)) && pass "slept after the prompt was answered" || fail "never slept after answering; held_by=$(st "$S" '.held_by // "-"')"
finish
