#!/usr/bin/env bash
# Attack: Codex can't report its prompt box, so any key since the last prompt
# must keep it awake; it must still sleep once the prompt is sent; a draft typed
# while a turn runs must also keep it awake; a fast burst + Enter must wake and submit.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=codex-draft; trap 'cleanup_sessions $S' EXIT
start_agent $S codex
wait_until 40 screen_has $S "›" || { fail "codex start"; finish; exit 1; }; sleep 3
cx_prompt() { send_text $S "$1"; sleep 1; T send-keys -t $S Enter; }
rollout() { ls -t ~/.codex/sessions/*/*/*/rollout-*"$(status_field $S session_id)".jsonl 2>/dev/null | head -1; }
cx_count() { local f; f=$(rollout); if [ -n "$f" ]; then $GREP -c -- "$1" "$f"; else echo 0; fi; true; }
cx_prompt "reply with just: ok"; sleep 12

send_text $S "cxA unsent draft"; sleep $((IDLE + 25))
check "unsent text keeps it awake past idle" [ "$(status_field $S asleep)" = false ]
check "held by keys typed" bash -c "[ \"\$(jq -r .held_by $RT/sleepmaxxing/$(wpid $S).json)\" = 'keys typed since the last prompt' ]"

T send-keys -t $S C-u; sleep 0.5; cx_prompt "reply with just: two"
check "sleeps once the prompt is sent" wait_asleep $S

# draft typed while a turn runs, never sent
send_text $S "r"; wait_woken $S; T send-keys -t $S C-u; sleep 0.5
cx_prompt "run the shell command: sleep 25 ; then reply with just: done"; sleep 8
send_text $S "cxB typed during the turn"; sleep 2
sleep $((25 + IDLE + 20))
check "draft typed during a turn keeps it awake" [ "$(status_field $S asleep)" = false ]
# wake it (if it slept) and look at the live box, not the frozen screen
if is_asleep $S; then T send-keys -t $S Escape; wait_woken $S; fi
check "draft typed during a turn still in the box after wake" screen_has $S "cxB typed during the turn"

# fast burst + Enter wakes and submits
T send-keys -t $S C-u; sleep 0.5; cx_prompt "reply with just: three"
wait_asleep $S || force_sleep $S
send_text $S "r"; sleep 0.1; send_text $S "eply with just: cxburst"; sleep 0.1; T send-keys -t $S Enter
sleep 15
check "burst + Enter submitted (rollout has it as a prompt)" [ "$(cx_count 'reply with just: cxburst')" -ge 1 ]
# Codex also shows sent prompts as "› ..." in the history: the box is the last "›" line.
check "burst text not left unsent in the box" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep '^›' | tail -1 | grep -q cxburst"
finish
