#!/usr/bin/env bash
# Round 2 attacks on the F4/F6 fixes (Codex).
# e. text typed during a turn, then the turn interrupted with Esc: must still hold awake
# g. a fast burst + Enter as the wake
# f. a multi-line paste into a sleeping Codex must not submit anything
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=r2-codex; trap 'cleanup_sessions $S' EXIT
start_agent $S codex
wait_until 40 screen_has $S "›" || { fail "codex start"; finish; exit 1; }; sleep 3
cx_prompt() { send_text $S "$1"; sleep 1; T send-keys -t $S Enter; }
rollout() { ls -t ~/.codex/sessions/*/*/*/rollout-*"$(status_field $S session_id)".jsonl 2>/dev/null | head -1; }
cx_count() { local f; f=$(rollout); if [ -n "$f" ]; then $GREP -c -- "$1" "$f"; else echo 0; fi; true; }
cx_prompt "reply with just: ok"; sleep 12

# e
cx_prompt "run the shell command: sleep 40 ; then reply with just: done"; sleep 8
send_text $S "cxE typed during the turn"; sleep 2
T send-keys -t $S Escape; sleep 3
screen $S | tail -6
sleep $((IDLE + 20))
check "e: still awake after Esc-interrupt with text typed during the turn (held_by=[$(status_field $S held_by)])" [ "$(status_field $S asleep)" = false ]
if is_asleep $S; then T send-keys -t $S Escape; wait_woken $S; fi
check "e: the text is still in the box" screen_has $S "cxE typed during the turn"

# f
T send-keys -t $S C-u; sleep 0.5; cx_prompt "reply with just: three"
wait_asleep $S || force_sleep $S
check "f: asleep" is_asleep $S
printf 'reply with just: cxF1\nreply with just: cxF2' > "$SMX_SCR/A-cxf.txt"
T load-buffer -b cxf "$SMX_SCR/A-cxf.txt"; T paste-buffer -p -b cxf -t $S
sleep 15
check "f: no line of the paste submitted" [ "$(cx_count 'reply with just: cxF1')" = 0 ]
check "f: the paste is in the box" screen_has $S "cxF2"
screen $S | tail -8

# g. (diagnosis of the A-codex-draft.sh burst failure) wake with a burst + Enter, dump the box
T send-keys -t $S C-u; sleep 0.5; cx_prompt "reply with just: four"
wait_asleep $S || force_sleep $S
send_text $S "r"; sleep 0.1; send_text $S "eply with just: cxG"; sleep 0.1; T send-keys -t $S Enter
sleep 15
check "g: burst + Enter submitted" [ "$(cx_count 'reply with just: cxG')" -ge 1 ]
screen $S | tail -10; tail -4 "$SMX_SCR/log-A-$S.txt"
finish
