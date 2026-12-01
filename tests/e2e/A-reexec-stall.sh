#!/usr/bin/env bash
# Round 2b: force the slow-resume paths without loading the whole machine: right
# after the wake spawns the resumed claude, put it in background QoS
# (`taskpolicy -b`, macOS), which makes it start in ~6-12 s instead of ~1.3 s,
# right around DRAFT_WAIT (8 s). That is where the wrapper's paste fallback and
# the mod's put-back raced (round-2 F1: draft came back twice, or held keys wiped).
# (SIGSTOP can't be used: the pty leader turns a stopped claude into a Ctrl-Z.)
# Each round: draft, wake with A, type B while it starts; the box must be exactly
# draft+A+B and nothing submitted.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=reexec-stall; trap 'cleanup_sessions $S' EXIT
ROUNDS=${ROUNDS:-6}
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
LOG=$SMX_SCR/log-A-$S.txt
agent_pid() { local l; l=$(/usr/bin/pgrep -P "$(wpid $S)" | head -1); [ -n "$l" ] && /usr/bin/pgrep -P "$l" -x claude | head -1; }
for ((n = 1; n <= ROUNDS; n++)); do
  clear_box $S; d="reply with just: rxS$n"; send_text $S "$d"; sleep 3
  force_sleep $S || { fail "r$n: did not sleep"; continue; }; sleep 2
  send_text $S "A"
  p=""; for i in $(seq 1 150); do p=$(agent_pid); [ -n "$p" ] && break; sleep 0.02; done
  [ -n "$p" ] && taskpolicy -b -p "$p"
  sleep 1; send_text $S "B"
  wait_until 60 wake_done $S; sleep 6
  # a throttled claude's mod may report late: wait for a report newer than the wake
  wait_until 30 bash -c "[ -f $RT/sleepmaxxing/$(wpid $S).draft ]"; sleep 2
  box=$(draft_text $S)
  echo "   r$n: screen box: [$(screen $S | $GREP '^❯' | tail -1)]"
  echo "   r$n: throttled claude ${p:-none}; log: $($GREP 'pasting\|already\|not ready\|ready after\|put back\|dropped' "$LOG" | tail -2 | tr '\n' ' ')"
  check "r$n: box = draft + A + B (box=[$box])" [ "$box" = "${d}AB" ]
  check "r$n: nothing submitted" [ "$(submitted_count $S rxS$n)" = 0 ]
done
finish
