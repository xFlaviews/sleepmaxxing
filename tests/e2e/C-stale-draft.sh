#!/usr/bin/env bash
# Tester C (found while checking keys across resize/wake): text typed and then
# deleted comes back after a sleep forced within ~0.5 s of the delete.
# held_by() sees an empty prompt box on screen and lets it sleep, but
# try_hibernate() then takes the draft from the mod's last report, which
# still holds the deleted text (reports come at most once a second).
# Cost: needs SMX_C_SID (a session under e2e-work/C).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT
SID=${SMX_C_SID:?set SMX_C_SID to a session id saved under e2e-work/C}

new_shell d1
W=$(start_wrapper d1 run --dangerously-skip-permissions --resume "$SID")
wait_prompt d1 60; wait_sid "$W" 30; sleep 2
for round in 1 2 3; do
  T send-keys -t d1 abc; sleep 3
  T send-keys -t d1 BSpace BSpace BSpace; sleep 0.4
  smx sleep "$W" >/dev/null
  wait_asleep "$W" 30 || { note "round $round: refused: $(st "$W" held_by)"; continue; }
  T send-keys -t d1 x
  wait_awake_child "$W" 30; sleep 9
  line=$(screen d1 | /usr/bin/grep '❯' | tail -1)
  note "round $round prompt after wake: $line"
  check "round $round: deleted text does not come back" sh -c "! echo \"\$1\" | grep -q abc" _ "$line"
  T send-keys -t d1 C-u; sleep 2
done
T send-keys -t d1 C-c; sleep 0.5; T send-keys -t d1 C-c
wait_gone 20 "$W"
summary
