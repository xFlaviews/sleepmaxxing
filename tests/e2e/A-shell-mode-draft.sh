#!/usr/bin/env bash
# Attack: a draft typed in Claude's shell mode ("!"). A text-only restore loses
# the mode (Enter would then send the command to the model), so the session
# must stay awake while it holds one (round-2 behavior: "unsent shell command").
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=shell-mode; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
send_text $S "!"; sleep 0.5; send_text $S "echo smA-bang"; sleep 3
check "box is in shell mode" bash -c "tmux -L smx-A capture-pane -p -t $S | grep -q '^!.*echo smA-bang'"
sleep $((IDLE + 20))
check "stays awake past idle with a shell-mode draft" [ "$(status_field $S asleep)" = false ]
SMX sleep "$(wpid $S)" >/dev/null 2>&1; sleep 1
check "forced sleep refused (held_by=[$(status_field $S held_by)])" bash -c "jq -r '.refused[1]' $RT/sleepmaxxing/$(wpid $S).json | grep -qi 'shell'"
check "still in shell mode with the command" bash -c "tmux -L smx-A capture-pane -p -t $S | grep -q '^!.*echo smA-bang'"
finish
