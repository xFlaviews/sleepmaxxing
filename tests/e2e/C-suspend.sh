#!/usr/bin/env bash
# Tester C: job control. Ctrl-Z then `fg` while awake and while asleep, and
# an external SIGTSTP to the wrapper, with the wrapper run from a shell.
# After each `fg` the session must be usable: Claude redrawn (awake) or the
# frozen frame + badge (asleep), and sleep/wake must still work.
# Cost: needs SMX_C_SID (a session under e2e-work/C).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT
SID=${SMX_C_SID:?set SMX_C_SID to a session id saved under e2e-work/C}

new_shell z1
W=$(start_wrapper z1 run --dangerously-skip-permissions --resume "$SID")
wait_prompt z1 60; wait_sid "$W" 30

stopped() { [ "$(/bin/ps -o stat= -p "$1" | cut -c1)" = T ]; }

# awake: Claude handles Ctrl-Z itself
T send-keys -t z1 C-z; sleep 2
check "awake ^Z: wrapper stopped" stopped "$W"
check "awake ^Z: shell prompt shown" wait_shell z1 5
check "awake ^Z: cursor visible at the shell" [ "$(T display -p -t z1 '#{cursor_flag}')" = 1 ]
T send-keys -t z1 "fg" Enter; sleep 3
check "awake fg: wrapper running" sh -c "! [ \"\$(/bin/ps -o stat= -p $W | cut -c1)\" = T ]"
check "awake fg: Claude prompt redrawn" sh -c "tmux -L smx-C capture-pane -p -t z1 | grep -q '❯'"
T send-keys -t z1 "a"; sleep 2
check "awake fg: keys reach Claude" sh -c "tmux -L smx-C capture-pane -p -t z1 | grep -q '❯[^a-zA-Z]*a'"
T send-keys -t z1 BSpace; sleep 0.5

# asleep: ^Z is a key like any other
smx sleep "$W" >/dev/null; wait_asleep "$W" 30
T send-keys -t z1 C-z; sleep 6
note "asleep ^Z -> stat=$(/bin/ps -o stat= -p "$W") asleep=$(st "$W" asleep)"
screen z1 | /usr/bin/grep -v '^ *$' | tail -3 | sed 's/^/  screen: /'
if stopped "$W"; then
  note "asleep ^Z woke Claude and the replayed ^Z suspended it"
  T send-keys -t z1 "fg" Enter; sleep 4
fi
check "asleep ^Z: wrapper alive and running" sh -c "kill -0 $W && ! [ \"\$(/bin/ps -o stat= -p $W | cut -c1)\" = T ]"
check "asleep ^Z then fg: a usable screen (prompt or badge)" sh -c "tmux -L smx-C capture-pane -p -t z1 | grep -q '❯\|💤'"

# external SIGTSTP to the wrapper (e.g. a job-control-aware parent)
wait_awake_child "$W" 20
kill -TSTP "$W"; sleep 1.5
note "after SIGTSTP stat=$(/bin/ps -o stat= -p "$W")"
if stopped "$W"; then
  check "SIGTSTP: mouse/alt-screen modes off while stopped" [ "$(T display -p -t z1 '#{mouse_any_flag}#{alternate_on}')" = 00 ]
  check "SIGTSTP: tty given back cooked" sh -c "tmux -L smx-C send-keys -t z1 'stty -a | grep -o \"[-]*icanon\" | head -1' Enter; sleep 1; tmux -L smx-C capture-pane -p -t z1 | grep -q '^icanon'"
  T send-keys -t z1 "fg" Enter; sleep 3
fi
check "SIGTSTP then fg: tty back in raw mode (-icanon)" sh -c "stty -a -f \$(tmux -L smx-C display -p -t z1 '#{pane_tty}') | grep -q -- '-icanon'"
T send-keys -t z1 "b"; sleep 2
check "SIGTSTP then fg: keys reach Claude" sh -c "tmux -L smx-C capture-pane -p -t z1 | grep -q '❯[^a-zA-Z]*b'"
T send-keys -t z1 BSpace; sleep 0.5

# sleep/wake still work after all of that
smx sleep "$W" >/dev/null
check "after job control: can still sleep" wait_asleep "$W" 30
smx wake "$W" >/dev/null
check "after job control: can still wake" wait_awake_child "$W" 30
sleep 3
T send-keys -t z1 C-c; sleep 0.5; T send-keys -t z1 C-c
wait_gone 20 "$W" && pass "exit" || fail "exit"
wait_shell z1 10
check_terminal_sane z1 "suspend exit"
summary
