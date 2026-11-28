#!/usr/bin/env bash
# Attack: the very first key that wakes a Claude session with an unsent draft
# is Enter, Escape, Ctrl-C or an arrow. None of them may submit or destroy the draft.
# (Drafts are harmless prompts, so a wrong submit costs little.)
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=wake-keys; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }

# wake_with <tmux key> <marker>: draft "<marker> reply with just: x", sleep, wake with the key.
wake_with() {
  clear_box $S
  send_text $S "$2 reply with just: x"; sleep 3
  force_sleep $S || { fail "$1: did not sleep"; return 1; }
  T send-keys -t $S "$1"; wait_woken $S; sleep 4
}

wake_with Enter wkEnter
check "Enter: draft not submitted" [ "$(submitted_count $S wkEnter)" = 0 ]
check "Enter: draft still in the box" [ "$(draft_text $S)" = "wkEnter reply with just: x" ]

wake_with C-c wkCtrlC
check "Ctrl-C: draft not submitted" [ "$(submitted_count $S wkCtrlC)" = 0 ]
check "Ctrl-C: draft still in the box" [ "$(draft_text $S)" = "wkCtrlC reply with just: x" ]

wake_with Escape wkEsc
check "Escape: draft not submitted" [ "$(submitted_count $S wkEsc)" = 0 ]
check "Escape: draft still in the box" [ "$(draft_text $S)" = "wkEsc reply with just: x" ]

wake_with Up wkUp
check "Up: draft not submitted" [ "$(submitted_count $S wkUp)" = 0 ]
T send-keys -t $S Down; sleep 1.5
check "Up: draft reachable again with Down (as in plain Claude)" [ "$(draft_text $S)" = "wkUp reply with just: x" ]
finish
