#!/usr/bin/env bash
# B attack 4 (Claude): a long streamed answer with an idle threshold (10 s)
# far shorter than the generation. It must not sleep mid-answer: the final
# assistant message must reach the transcript with stop_reason end_turn
# before the session sleeps.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/stream
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-10}
S=b-stream

start "$S" run "$IDLE" --dangerously-skip-permissions
wait_screen "$S" '❯' 40 || { fail "claude prompt never drawn"; finish; }
sleep 3
send "$S" "Without using any tools, write directly in your reply a 2000-word essay on the history of tea, then end with the line: THE-END-OF-ESSAY"
sid=""
t0=$SECONDS; slept_at=""
while [ $((SECONDS - t0)) -lt 300 ]; do
    [ -z "$sid" ] && sid=$(st "$S" '.session_id // empty')
    if asleep "$S"; then slept_at=$SECONDS; break; fi
    sleep 1
done
say "asleep after $((slept_at - t0)) s (session $sid)"
tr=$(ls ~/.claude/projects/*/"$sid".jsonl 2>/dev/null | head -1)
last=$(/usr/bin/grep '"type":"assistant"' "$tr" | tail -1)
if echo "$last" | /usr/bin/grep -q 'THE-END-OF-ESSAY'; then pass "essay finished before sleep (THE-END-OF-ESSAY in transcript)"; else fail "slept before the essay finished"; fi
words=$(jq -rs '[.[] | select(.type=="assistant") | .message.content[]? | select(.type=="text") | .text] | join(" ")' "$tr" | wc -w)
say "assistant words in transcript: $words"
[ "$words" -gt 1200 ] && pass "full essay length ($words words)" || fail "essay truncated ($words words)"
finish
