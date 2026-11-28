#!/usr/bin/env bash
# B round 5 (Codex, alone in its dir): the wrapper identifies its session
# file by finding the file's first user message on one of its screen's `›`
# lines. Attack the screen-matching with first prompts that look different
# on screen than in the file. MODE:
#   long    a ~330-char first prompt (wraps past the 120-col screen width)
#   paste   a ~1500-char first prompt sent as a bracketed paste (Codex may
#           show a placeholder like "[Pasted Content N chars]" instead)
#   scroll  a short first prompt whose answer (400 lines) scrolls it off
# Expected: the session finds its own conversation, sleeps when idle, and
# wakes into it.
set -u
MODE=${MODE:-long}
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-first-$MODE
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxF$MODE
filler() { python3 -c "print(' '.join(['filler%d' % i for i in range($1)]))"; }

start "$S" codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen "$S" '›|OpenAI Codex' 40 || { fail "codex never drew"; finish; }
sleep 4
case $MODE in
long)   MARK=LONGOK; send "$S" "Reply with just the word LONGOK and ignore the rest of this message: $(filler 35)" ;;
paste)  MARK=PASTEOK
        printf 'Reply with just the word PASTEOK and ignore the rest of this message: %s' "$(filler 160)" > "$LOGDIR/paste-$MODE.txt"
        t load-buffer -b bpaste "$LOGDIR/paste-$MODE.txt"; t paste-buffer -p -b bpaste -t "$S"; sleep 2
        screen "$S" | /usr/bin/grep '›' | head -3
        t send-keys -t "$S" Enter ;;
scroll) MARK=SCROLLEND; send "$S" "Print the integers from 1 to 400, one per line, then a final line: SCROLLEND. No commands, no other text." ;;
esac
wait_screen "$S" "$MARK" 180 || fail "no $MARK answer"
sleep 4
id=$(for f in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -20); do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && { head -1 "$f" | jq -r .payload.id; break; }; done)
sa=$(st "$S" '.session_id // ""')
say "$MODE: A tracks '$sa', its conversation is '$id', held=$(st "$S" '.held_by // "-"')"
[ -n "$id" ] && [ "$sa" = "$id" ] && pass "$MODE: found its own conversation" || fail "$MODE: tracks '$sa', expected '$id'"
if wait_asleep "$S" $((IDLE + 30)); then
    pass "$MODE: slept when idle"
    t send-keys -t "$S" -l "z"; sleep 20
    /usr/bin/grep 'resume with' "$LOGDIR/$S.log" | tail -1
    /usr/bin/grep -q "$id" "$LOGDIR/$S.log" && pass "$MODE: resumed its own conversation" || fail "$MODE: resumed something else"
else
    fail "$MODE: never slept; held_by=$(st "$S" '.held_by // "-"')"
fi
finish
