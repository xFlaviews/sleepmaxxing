#!/usr/bin/env bash
# B regression round 2 (Claude): after a sleep -> re-exec -> wake, a session
# that ran ANY background Bash before it slept must still sleep again.
# Why it can fail: `bg_seen` (the last bg_shell_at the wrapper accounted for)
# is not in the asleep state file, so the re-exec'd process starts it at 0.
# On wake the hook file still holds the old bg_shell_at, so the first tick
# takes every direct child of the new claude born since then (its MCP
# servers, which never exit) as background-command pids: held "background
# shell" for good.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/rx-bgseen
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-15}
S=b-rxbgs
rm -f "$WORK/q.txt"

claude_children() {
    local w l c; w=$(wrapper "$S")
    l=$(/bin/ps -axo pid=,ppid= | awk -v p="$w" '$2==p {print $1; exit}')
    c=$(/bin/ps -axo pid=,ppid= | awk -v p="$l" '$2==p {print $1; exit}')
    /bin/ps -axo pid=,ppid=,etime=,command= | awk -v p="$c" '$2==p' | cut -c1-110
}

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "Use the Bash tool with run_in_background set to true to run exactly: sleep 5; echo ok > q.txt   Do not wait for it. Reply with just: QSTARTED"
end=$((SECONDS + 60)); until [ -f "$WORK/q.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
[ -f "$WORK/q.txt" ] && pass "quick background job done" || fail "q.txt never written"
wait_asleep "$S" $((IDLE + 60)) && pass "slept after the job (re-exec)" || { fail "never slept before the wake; held_by=$(st "$S" '.held_by // "-"')"; finish; }
t send-keys -t "$S" -l "x"; sleep 12; t send-keys -t "$S" BSpace; sleep 1
asleep "$S" && { fail "did not wake"; finish; }
t0=$SECONDS
if wait_asleep "$S" $((IDLE + 40)); then
    pass "woken session slept again in $((SECONDS - t0)) s"
else
    fail "woken session never slept again; held_by=$(st "$S" '.held_by // "-"'); claude's direct children (no background command among them):"
    claude_children
fi
finish
