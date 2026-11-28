#!/usr/bin/env bash
# B attack 1 (Claude): a long foreground Bash call (sleep 120) with an idle
# threshold of 20 s. Claude's screen barely changes while the tool runs; the
# session must stay awake the whole time and the command must finish.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/fg
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-fg
rm -f "$WORK/fg.txt"

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
# Claude Code refuses a bare foreground `sleep N`, so the wait is in python;
# the marker makes the process findable.
send "$S" "Use the Bash tool in the FOREGROUND (do not set run_in_background), with timeout 300000, to run exactly: python3 -c 'import time; time.sleep(120)  # BFGMARK' && echo done > fg.txt   Then reply with just: FGOK"
end=$((SECONDS + 60))
until /usr/bin/pgrep -f BFGMARK >/dev/null || [ $SECONDS -ge $end ]; do sleep 1; done
/usr/bin/pgrep -f BFGMARK >/dev/null || { fail "the foreground command never started"; screen "$S" | tail -15; finish; }
say "tool call started; watching 125 s"
if stays_awake "$S" 125; then pass "awake for 125 s during the foreground tool call"; else fail "slept during a running foreground tool call"; screen "$S" | tail -12; fi
wait_screen "$S" 'FGOK' 60 && [ -f "$WORK/fg.txt" ] && pass "command completed (fg.txt written)" || fail "fg.txt missing / no FGOK"
wait_asleep "$S" $((IDLE + 45)) && pass "slept after the turn ended" || fail "never slept after the turn; held_by=$(st "$S" '.held_by // "-"')"
finish
