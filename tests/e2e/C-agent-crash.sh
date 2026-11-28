#!/usr/bin/env bash
# Tester C: the agent under the wrapper dies on its own (SIGKILL), and the
# wrapper itself dies hard (SIGKILL, as on a panic=abort or OOM kill).
#  1. SIGKILL claude while awake: the wrapper must exit (agent quit), restore
#     the terminal, and leave no MCP server behind.
#  2. SIGKILL the PTY leader while awake: same.
#  3. SIGKILL claude while it is being stopped for sleep: still goes to sleep.
#  4. SIGKILL the wrapper while awake: nothing it started may keep running
#     (the agent and its MCP servers should get SIGHUP when the PTY goes away).
# Cost: needs SMX_C_SID (a session under e2e-work/C) or makes one; then resumes.
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT

SID=${SMX_C_SID:?set SMX_C_SID to a session id saved under e2e-work/C}

open() { # session -> wrapper pid
  new_shell "$1"
  local w; w=$(start_wrapper "$1" run --dangerously-skip-permissions --resume "$SID")
  wait_prompt "$1" 60 >/dev/null; wait_sid "$w" 30; wait_awake_child "$w" 20
  echo "$w"
}
leader_of() { /bin/ps -axo pid=,ppid=,args= | /usr/bin/awk -v p="$1" '$2==p && /__pty-leader/ {print $1}'; }

# 1
W=$(open k1); C=$(st "$W" child_pid); before=$(descendants "$W")
note "wrapper $W claude $C"
kill -9 "$C"
wait_gone 10 "$W" && pass "kill claude: wrapper exits" || fail "kill claude: wrapper exits"
# shellcheck disable=SC2086
wait_gone 15 $before && pass "kill claude: no MCP server left" || fail "kill claude: left: $(alive_of $before | tr '\n' ' ')"
wait_shell k1 10 && pass "kill claude: shell back" || fail "kill claude: shell back"
check_terminal_sane k1 "kill claude"
T kill-session -t k1

# 2
W=$(open k2); L=$(leader_of "$W"); before=$(descendants "$W")
note "wrapper $W leader $L"
kill -9 "$L"
wait_gone 10 "$W" && pass "kill leader: wrapper exits" || fail "kill leader: wrapper exits"
# shellcheck disable=SC2086
wait_gone 15 $before && pass "kill leader: claude + MCP gone" || fail "kill leader: left: $(alive_of $before | tr '\n' ' ')"
wait_shell k2 10 && pass "kill leader: shell back" || fail "kill leader: shell back"
check_terminal_sane k2 "kill leader"
T kill-session -t k2

# 3
W=$(open k3); C=$(st "$W" child_pid)
smx sleep "$W" >/dev/null &
sleep 0.3  # smx sleep has sent SIGUSR1; the wrapper has SIGTERMed claude
kill -9 "$C" 2>/dev/null
wait_asleep "$W" 20 && pass "kill claude while stopping: asleep" || fail "kill claude while stopping: asleep (asleep=$(st "$W" asleep))"
check "kill claude while stopping: wrapper alive" alive "$W"
T send-keys -t k3 "y"
wait_awake_child "$W" 30; sleep 5
check "kill claude while stopping: wakes with the key" sh -c "tmux -L smx-C capture-pane -p -t k3 | grep -q '❯[^a-zA-Z]*y'"
T send-keys -t k3 BSpace C-c; sleep 0.5; T send-keys -t k3 C-c; wait_gone 20 "$W"
T kill-session -t k3

# 4
W=$(open k4); before=$(descendants "$W")
kill -9 "$W"
wait_gone 5 "$W"
# shellcheck disable=SC2086
if wait_gone 20 $before; then pass "kill -9 wrapper: claude + MCP servers gone"; else
  fail "kill -9 wrapper: still running 20 s later: $(for p in $(alive_of $before); do /bin/ps -o pid=,ppid=,comm= -p "$p"; done | tr '\n' ';')"
fi
summary
