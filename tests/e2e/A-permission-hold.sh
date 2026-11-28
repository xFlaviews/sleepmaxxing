#!/usr/bin/env bash
# Attack: a Claude permission prompt left open past the idle time must keep
# the session awake (sleeping would drop the pending tool call).
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=perm-hold; trap 'cleanup_sessions $S' EXIT
start_agent $S run
# A first launch here may ask about project MCP servers: continue without them.
wait_until 40 bash -c "tmux -L smx-A capture-pane -p -t $S | grep -q 'Continue without\|❯'"
if screen_has $S "Continue without using this MCP server"; then T send-keys -t $S Enter; sleep 4; fi
wait_until 30 claude_ready $S; sleep 2
send_prompt $S "reply with just: ok"; sleep 12
# Manual mode, so the Bash call asks first (the user's default may be auto mode).
for i in 1 2 3 4 5; do screen_has $S "manual mode on" && break; T send-keys -t $S BTab; sleep 1; done
check "manual permission mode" screen_has $S "manual mode on"
send_prompt $S "use the Bash tool to run exactly: rm -f perm-probe-A.txt"
check "permission prompt shows" wait_until 40 screen_has $S "Do you want to proceed?"
sleep $((IDLE + 25))
check "still awake past idle with the prompt open" bash -c "[ \"\$(jq -r .asleep $RT/sleepmaxxing/$(wpid $S).json)\" = false ]"
SMX sleep "$(wpid $S)" >/dev/null 2>&1; sleep 1
check "forced sleep refused (held by the prompt)" bash -c "jq -r '.refused[1]' $RT/sleepmaxxing/$(wpid $S).json | grep -q permission_prompt"
check "prompt still on screen" screen_has $S "Do you want to proceed?"
T send-keys -t $S Escape
finish
