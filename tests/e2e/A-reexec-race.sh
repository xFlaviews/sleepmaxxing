#!/usr/bin/env bash
# Round 2: a draft typed 3 s before a forced sleep, and a key typed the moment
# the status says asleep (while the re-exec runs). Repeated ROUNDS times; meant
# to be run on a loaded machine too. Each round waits for the real "ready after"
# log line (not just the badge going away: past 8 s the wrapper reveals the
# agent before it is ready) before reading the box.
#  - the sleep must carry the draft ("asleep with a draft of N chars")
#  - the box after the wake must be draft + key
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=reexec-race; trap 'cleanup_sessions $S' EXIT
ROUNDS=${ROUNDS:-5}
LOG=$SMX_SCR/log-A-$S.txt
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
ready_n() { $GREP -c "ready after\|not ready in time" "$LOG"; }
for ((n = 1; n <= ROUNDS; n++)); do
  clear_box $S; d="reply with just: rxR$n"; send_text $S "$d"; sleep 3
  rep=$(cat "$RT/sleepmaxxing/$(wpid $S).draft" 2>/dev/null)
  a0=$($GREP -c "asleep" "$LOG"); r0=$(ready_n)
  kill -USR1 "$(wpid $S)"
  wait_until 30 bash -c "[ \"\$(jq -r .asleep $RT/sleepmaxxing/$(wpid $S).json)\" = true ]" || { fail "r$n: did not sleep"; continue; }
  send_text $S "E"
  wait_until 60 bash -c "[ \$(grep -c 'ready after\|not ready in time' $LOG) -gt $r0 ]"; sleep 3
  asl=$($GREP "asleep\|typed while going" "$LOG" | tail -n +$((a0 + 1)) | head -2 | tr '\n' ' ')
  box=$(draft_text $S)
  echo "   r$n: report before sleep=$rep"
  echo "   r$n: log: $asl / $($GREP 'ready after\|not ready\|pasting\|put back' "$LOG" | tail -2 | tr '\n' ' ')"
  check "r$n: box = draft + key (box=[$box])" [ "$box" = "${d}E" ]
  check "r$n: nothing submitted" [ "$(submitted_count $S rxR$n)" = 0 ]
done
finish
