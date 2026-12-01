#!/usr/bin/env bash
# B attack 7 (Codex): two Codex sessions in the SAME directory. The wrapper
# picks Codex's session file as "the newest rollout whose cwd matches,
# touched since this wrapper started" (codex.rs find_session) and never
# re-checks it. Wrapper A starts first; B starts later and gets its first
# prompt first, so B's file is the newest match when A looks: A latches onto
# B's conversation. Consequences checked:
#   1. A's status session_id must be A's own, not B's
#   2. A must stay awake while A's own turn runs (it reads B's idle file)
#   3. after sleeping, A must wake into A's conversation, not B's
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-same
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
rm -f "$WORK/a.txt"

start b-cxA codex "$IDLE" --dangerously-bypass-approvals-and-sandbox
wait_screen b-cxA '›|OpenAI Codex' 40 || { fail "codex A never drew"; finish; }
sleep 3
say "A session before B exists: '$(st b-cxA '.session_id // ""')'"
start b-cxB codex 600 --dangerously-bypass-approvals-and-sandbox
wait_screen b-cxB '›|OpenAI Codex' 40 || { fail "codex B never drew"; finish; }
sleep 4
send b-cxB "reply with just: BRAVO"
wait_screen b-cxB 'BRAVO' 90 || fail "B never answered"
sleep 4
sa=$(st b-cxA '.session_id // ""'); sb=$(st b-cxB '.session_id // ""')
say "after B's prompt: A tracks '$sa', B tracks '$sb'"
[ -n "$sa" ] && [ "$sa" = "$sb" ] && fail "A tracks B's conversation ($sb) before A said anything"

send b-cxA "Run the shell command: sleep 60 && echo a-done > a.txt   then reply with just: ALPHA"
say "A's turn started (60 s of work)"
# A is held only by "keys typed since the last prompt", compared with the
# last event of the file it tracks (B's). Give B a newer event: if A reads
# B's file, B's quick finished turn is newer than A's keys and A looks idle.
sleep 5
send b-cxB "reply with just: BRAVO2"
say "B prompted again; watching A"
if stays_awake b-cxA 57; then pass "A awake during its own turn"; else fail "A slept during its own running turn (it reads B's idle session file)"; screen b-cxA | tail -8; fi
# Codex 0.17x runs turns in its shared app-server daemon, so a turn can
# outlive the TUI the wrapper stopped: give it the full 60 s before judging.
end=$((SECONDS + 60)); until [ -f "$WORK/a.txt" ] || [ $SECONDS -ge $end ]; do sleep 2; done
[ -f "$WORK/a.txt" ] && pass "A's command completed (a.txt)" || fail "A's work was killed: a.txt never written"
sa=$(st b-cxA '.session_id // ""'); sb=$(st b-cxB '.session_id // ""')
say "after A's turn: A tracks '$sa', B tracks '$sb'"
# Since round 3 two wrapped Codex sessions in one directory both clear their
# ids on purpose (ambiguous, never sleep): an empty id is the expected answer.
if [ -z "$sa" ]; then pass "A has no id (ambiguous by design), held_by=$(st b-cxA '.held_by // "-"')"
elif [ "$sa" != "$sb" ]; then pass "A and B track different conversations"
else fail "A tracks B's conversation $sb"; fi
ida=$(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -20 | while read -r f; do head -1 "$f" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && /usr/bin/grep -q 'ALPHA\|a-done' "$f" && head -1 "$f" | jq -r .payload.id && break; done)
say "A's real conversation id (file containing ALPHA): $ida"
if [ -z "$sa" ]; then :
elif [ -n "$ida" ] && [ "$sa" = "$ida" ]; then pass "A's wrapper tracks A's real conversation"
else fail "A's wrapper tracks '$sa', A's real conversation is '$ida'"; fi

# Make A sleep and wake it: which conversation comes back?
wait_asleep b-cxA $((IDLE + 60)) || smx sleep "$(wrapper b-cxA)" >/dev/null
wait_asleep b-cxA 20 || say "A would not sleep; held_by=$(st b-cxA '.held_by // "-"')"
t send-keys -t b-cxA -l "z"
sleep 20
scr=$(screen b-cxA)
if echo "$scr" | /usr/bin/grep -q 'ALPHA\|a-done'; then pass "A woke into its own conversation"
elif echo "$scr" | /usr/bin/grep -q 'BRAVO'; then fail "A woke into B's conversation (BRAVO on screen, no ALPHA)"; echo "$scr" | tail -15
else fail "A's woken screen shows neither conversation"; echo "$scr" | tail -15; fi
/usr/bin/grep 'resume with' "$LOGDIR/b-cxA.log" | tail -2
finish
