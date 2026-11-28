#!/usr/bin/env bash
# B round 2 (Codex): attack on the "another codex shared this directory"
# guard, which only sees other WRAPPED Codex sessions. An unwrapped Codex in
# the same directory (`codex exec`, an IDE extension, a plain codex) writes
# rollouts there too. Wrapper A starts; before A's first prompt a plain
# `codex exec` runs in the same dir (so its rollout is the newest match);
# then A runs a 60 s turn while a second `codex exec` writes a newer event.
# A must: track its own conversation, stay awake through its turn, and wake
# into its own conversation.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-exec
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxE
rm -f "$WORK/a.txt"
REAL=$(command -v codex)

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|OpenAI Codex' 40 || { fail "codex A never drew"; finish; }
sleep 3
(cd "$WORK" && "$REAL" exec --dangerously-bypass-approvals-and-sandbox "reply with just: EXECONE" </dev/null >/dev/null 2>&1)
sleep 3
ex=$(st "$S" '.session_id // ""'); say "A tracks '$ex' after an unwrapped codex exec in its dir"
send "$S" "Run the shell command: sleep 60 && echo a-done > a.txt   then reply with just: ALPHA"
sleep 5
(cd "$WORK" && "$REAL" exec --dangerously-bypass-approvals-and-sandbox "reply with just: EXECTWO" </dev/null >/dev/null 2>&1) &
say "second codex exec running; watching A"
if stays_awake "$S" 55; then pass "A awake during its own turn"; else fail "A slept during its own running turn"; screen "$S" | tail -6; fi
wait
end=$((SECONDS + 60)); until [ -f "$WORK/a.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
sa=$(st "$S" '.session_id // ""')
ida=$(for f in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -30); do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && /usr/bin/grep -q 'ALPHA' "$f" && { head -1 "$f" | jq -r .payload.id; break; }; done)
say "A tracks '$sa'; A's real conversation '$ida'"
[ -n "$ida" ] && [ "$sa" = "$ida" ] && pass "A tracks its own conversation" || fail "A tracks '$sa', not its own '$ida'"
wait_asleep "$S" $((IDLE + 60)) || say "A not asleep; held_by=$(st "$S" '.held_by // "-"')"
if asleep "$S"; then
    t send-keys -t "$S" -l "z"; sleep 20
    scr=$(screen "$S")
    echo "$scr" | /usr/bin/grep -q 'ALPHA' && pass "A woke into its own conversation" || { fail "A woke into another conversation"; echo "$scr" | /usr/bin/grep -E 'EXEC|ALPHA|›' | head -5; }
    /usr/bin/grep 'resume with' "$LOGDIR/$S.log" | tail -1
fi
finish
