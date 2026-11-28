#!/usr/bin/env bash
# Tester C: the resume fails. While the session sleeps its transcript is
# moved away (only this test's own session, restored afterwards), then a key
# wakes it. The user must see why (not a blank or frozen tab), the wrapper
# must not spin, and the terminal must be usable afterwards.
# Cost: needs SMX_C_SID (a session under e2e-work/C).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
SID=${SMX_C_SID:?set SMX_C_SID to a session id saved under e2e-work/C}
TR=$(ls "$HOME"/.claude/projects/*/"$SID".jsonl | head -1)
[ -f "$TR" ] || { echo "no transcript for $SID"; exit 2; }
restore() { [ -f "$TR.smxc-bak" ] && mv "$TR.smxc-bak" "$TR"; cleanup_all; }
trap restore EXIT

new_shell b1
W=$(start_wrapper b1 run --dangerously-skip-permissions --resume "$SID")
wait_prompt b1 60; wait_sid "$W" 30
smx sleep "$W" >/dev/null; wait_asleep "$W" 30 || fail "went to sleep"
mv "$TR" "$TR.smxc-bak"
T send-keys -t b1 "k"
maxcpu=0
for _ in $(seq 1 40); do
  alive "$W" || break
  c=$(/bin/ps -o %cpu= -p "$W" | tr -d ' ' | cut -d. -f1); [ "${c:-0}" -gt "$maxcpu" ] && maxcpu=${c:-0}
  sleep 1
done
note "wrapper max CPU while waking: $maxcpu%"
check "wrapper CPU stays below 50%" [ "$maxcpu" -lt 50 ]
txt=$(screen b1)
echo "$txt" | /usr/bin/grep -v '^ *$' | tail -6 | sed 's/^/  screen: /'
if alive "$W"; then
  # Still running: then it must show something actionable, not the stale frame.
  check "still running: shows an error or a usable Claude" sh -c "echo \"\$1\" | grep -qiE 'no conversation|not found|error|resume'" _ "$txt"
  check "still running: not stuck on the waking badge" sh -c "! echo \"\$1\" | grep -q 'waking'" _ "$txt"
else
  pass "wrapper exited after the failed resume"
  check "error is visible to the user" sh -c "echo \"\$1\" | grep -qiE 'no conversation|not found|error'" _ "$txt"
  wait_shell b1 5 && pass "shell back" || fail "shell back"
  check_terminal_sane b1 "broken resume"
fi
summary
