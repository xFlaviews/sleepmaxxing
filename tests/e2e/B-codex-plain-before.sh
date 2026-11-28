#!/usr/bin/env bash
# B round 3 (Codex): attack on "skip rollouts that started before this
# wrapper". A plain (unwrapped) Codex TUI P starts in the same directory
# 1 s BEFORE wrapper A. P's thread (and its session_meta timestamp) is
# created a few seconds after P launches, i.e. after A started, and its
# originator is codex-tui, so neither new rule excludes it. P is prompted
# first; A must still track its own conversation, stay awake through its
# turn when P gets a newer task_started, and wake into its own conversation.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-plain
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
rm -f "$WORK/a.txt"
REAL=$(command -v codex)

B_SESSIONS+=(b-cxP)
t new-session -d -s b-cxP -x 120 -y 32 -c "$WORK" "$REAL --dangerously-bypass-approvals-and-sandbox; sleep 600"
sleep 1
start b-cxA3 codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen b-cxP '›|OpenAI Codex' 40 && wait_screen b-cxA3 '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 3
send b-cxP "reply with just: PAPA"
wait_screen b-cxP '^• PAPA|PAPA$' 90
sleep 4
pid_file=$(for f in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -20); do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && /usr/bin/grep -q 'PAPA' "$f" && { echo "$f"; break; }; done)
pid_p=$(head -1 "$pid_file" | jq -r .payload.id); ts_p=$(head -1 "$pid_file" | jq -r .payload.timestamp)
sa=$(st b-cxA3 '.session_id // ""')
say "P's conversation $pid_p (session_meta ts $ts_p); A tracks '$sa'"
[ "$sa" = "$pid_p" ] && fail "A adopted the plain TUI's conversation before typing" || pass "A did not adopt P's conversation"

send b-cxA3 "Run the shell command: sleep 60 && echo a-done > a.txt   then reply with just: ALPHA"
sleep 6
send b-cxP "reply with just: PAPA2"
stays_awake b-cxA3 55 && pass "A awake during its own turn" || { fail "A slept during its own turn"; screen b-cxA3 | tail -5; }
end=$((SECONDS + 60)); until [ -f "$WORK/a.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
sleep 5
sa=$(st b-cxA3 '.session_id // ""')
ida=$(for f in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -20); do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && /usr/bin/grep -q 'ALPHA' "$f" && { head -1 "$f" | jq -r .payload.id; break; }; done)
say "A tracks '$sa'; A's real conversation '$ida'"
[ -n "$ida" ] && [ "$sa" = "$ida" ] && pass "A tracks its own conversation" || fail "A tracks '$sa', not its own '$ida'"
if wait_asleep b-cxA3 $((IDLE + 40)); then
    t send-keys -t b-cxA3 -l "z"; sleep 20
    screen b-cxA3 | /usr/bin/grep -q 'ALPHA' && pass "A woke into its own conversation" || { fail "A woke into another conversation"; screen b-cxA3 | /usr/bin/grep -E 'PAPA|ALPHA' | head; }
    /usr/bin/grep 'resume with' "$LOGDIR/b-cxA3.log" | tail -1
else
    say "A never slept; held_by=$(st b-cxA3 '.held_by // "-"')"
fi
finish
