#!/usr/bin/env bash
# B round 4 (Codex): races against the "candidate only if created at/after
# the first text key typed in this wrapper" rule. Wrapper A and a plain
# (unwrapped) Codex P share one directory. MODE:
#   a  A types its prompt, P submits a prompt, then A presses Enter
#   b  A and P press Enter within the same second
#   c  A types text and deletes it, P submits a prompt, A stays idle
#      (then A prompts later)
#   d  A and P send the IDENTICAL first prompt, 2 s apart (expect ambiguous)
# Required: A tracks its own conversation OR is marked ambiguous and stays
# awake; A never sleeps mid-turn and never wakes into P's conversation.
set -u
MODE=${MODE:-a}
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-race-$MODE
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
A=b-rA$MODE; P=b-rP$MODE
rm -f "$WORK/a.txt"
REAL=$(command -v codex)
APROMPT="Run the shell command: sleep 60 && echo a-done > a.txt   then reply with just: ALPHA"
typeA() { t send-keys -t "$A" -l "$APROMPT"; }

start "$A" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
B_SESSIONS+=("$P")
t new-session -d -s "$P" -x 120 -y 32 -c "$WORK" "$REAL --dangerously-bypass-approvals-and-sandbox; sleep 600"
wait_screen "$A" '›|OpenAI Codex' 40 && wait_screen "$P" '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 4
held() { st "$A" '.held_by // "-"'; }
own_id() { for f in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -20); do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && /usr/bin/grep -q "$1" "$f" && { head -1 "$f" | jq -r .payload.id; break; }; done; }

case $MODE in
a)  typeA; sleep 2
    t send-keys -t "$P" -l "reply with just: PAPA"; sleep 1; t send-keys -t "$P" Enter
    wait_screen "$P" '• PAPA' 90; sleep 3
    say "before A's Enter: A tracks '$(st "$A" '.session_id // ""')', held=$(held)"
    t send-keys -t "$A" Enter ;;
b)  typeA; t send-keys -t "$P" -l "reply with just: PAPA"; sleep 2
    t send-keys -t "$A" Enter; t send-keys -t "$P" Enter
    say "both Enters sent" ;;
c)  t send-keys -t "$A" -l "hello there"; sleep 1
    for i in $(seq 11); do t send-keys -t "$A" BSpace; done; sleep 1
    t send-keys -t "$P" -l "reply with just: PAPA"; sleep 1; t send-keys -t "$P" Enter
    wait_screen "$P" '• PAPA' 90; sleep 3
    say "A idle after typed+deleted text; P prompted. A tracks '$(st "$A" '.session_id // ""')', held=$(held)"
    if wait_asleep "$A" $((IDLE + 30)); then
        say "A slept while idle; waking it"
        t send-keys -t "$A" -l "q"; sleep 20
        screen "$A" | /usr/bin/grep -q 'PAPA' && fail "c) A (never prompted) woke into P's conversation" || pass "c) A woke without P's conversation"
        /usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1
        t send-keys -t "$A" BSpace; sleep 1
    else
        pass "c) A stayed awake (held=$(held))"
    fi
    sleep 2; typeA; sleep 1; t send-keys -t "$A" Enter ;;
d)  TWIN="reply with just the word TWINS and nothing else"
    t send-keys -t "$A" -l "$TWIN"; t send-keys -t "$P" -l "$TWIN"; sleep 1
    t send-keys -t "$A" Enter; sleep 2; t send-keys -t "$P" Enter
    wait_screen "$A" '• TWINS' 90; wait_screen "$P" '• TWINS' 90; sleep 4
    say "after identical first prompts: A tracks '$(st "$A" '.session_id // ""')', held=$(held)"
    if wait_asleep "$A" $((IDLE + 30)); then
        fail "d) A slept after an identical-prompt race (should be ambiguous)"
        t send-keys -t "$A" -l "q"; sleep 20; /usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1; t send-keys -t "$A" BSpace
    else pass "d) A stayed awake after identical prompts (held=$(held))"; fi
    sleep 1; typeA; sleep 1; t send-keys -t "$A" Enter ;;
esac
sleep 6
t send-keys -t "$P" -l "reply with just: PAPA2"; sleep 1; t send-keys -t "$P" Enter
stays_awake "$A" 50 && pass "$MODE) A awake during its own turn" || { fail "$MODE) A slept during its own turn"; screen "$A" | tail -4; }
end=$((SECONDS + 60)); until [ -f "$WORK/a.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
sleep 8
sa=$(st "$A" '.session_id // ""'); ida=$(own_id ALPHA); h=$(held)
say "after the turn: A tracks '$sa', A's real conversation '$ida', held=$h"
if [ "$sa" = "$ida" ]; then pass "$MODE) A tracks its own conversation"
elif [ -z "$sa" ]; then pass "$MODE) A has no id (ambiguous/unknown), held=$h"
else fail "$MODE) A tracks '$sa', not its own '$ida'"; fi
if wait_asleep "$A" $((IDLE + 30)); then
    t send-keys -t "$A" -l "z"; sleep 20
    if screen "$A" | /usr/bin/grep -q 'ALPHA'; then pass "$MODE) A slept and woke into its own conversation"
    else fail "$MODE) A woke into another conversation"; screen "$A" | /usr/bin/grep -E 'PAPA|ALPHA|›' | head -4; fi
    /usr/bin/grep 'resume with' "$LOGDIR/$A.log" | tail -1
else
    held2=$(held); say "A stays awake after the turn: $held2"
    echo "$held2" | /usr/bin/grep -qi 'ambig\|another codex\|apart' && pass "$MODE) A held as ambiguous" || fail "$MODE) A never sleeps for an unexpected reason: $held2"
fi
finish
