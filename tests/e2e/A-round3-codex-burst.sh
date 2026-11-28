#!/usr/bin/env bash
# Round 3: Codex wake with a fast burst + Enter, repeated (R2-1 was flaky).
# Each round: put Codex to sleep after a turn, wake it with "r", +0.1 s the rest
# of a prompt, +0.1 s Enter; the prompt must be submitted.
#   kind "turn":  the turn before the sleep ran a shell command (as in A-codex-draft F6)
#   kind "short": the turn before was a short reply (as in A-round2-codex g)
#   kind "slow":  a key every 150 ms, Enter last
# ROUNDS (default 5) of turn and short, then one slow.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=r3-codex; trap 'cleanup_sessions $S' EXIT
ROUNDS=${ROUNDS:-5}
start_agent $S codex
wait_until 40 screen_has $S "›" || { fail "codex start"; finish; exit 1; }; sleep 3
cx_prompt() { send_text $S "$1"; sleep 1; T send-keys -t $S Enter; }
rollout() { ls -t ~/.codex/sessions/*/*/*/rollout-*"$(status_field $S session_id)".jsonl 2>/dev/null | head -1; }
cx_count() { local f; f=$(rollout); if [ -n "$f" ]; then $GREP -c -- "$1" "$f"; else echo 0; fi; true; }
LOG=$SMX_SCR/log-A-$S.txt
cx_prompt "reply with just: ok"; sleep 12

round() {  # round <kind> <n>
  local kind=$1 n=$2 tag="cx$1$2"
  if [ "$kind" = turn ]; then cx_prompt "run the shell command: sleep 3 ; then reply with just: t$n"; sleep 15
  else cx_prompt "reply with just: s$n"; sleep 10; fi
  wait_asleep $S || force_sleep $S || { fail "$tag: did not sleep"; return; }
  local t0; t0=$(python3 -c 'import time; print(time.time())')
  # screen every 200 ms for 14 s, to see what was on screen around the replayed Enter
  ( for ((k = 0; k < 70; k++)); do echo "--- +$(python3 -c "import time; print(round(time.time()-$t0,1))")s"; T capture-pane -p -t $S | grep -v '^\s*$' | tail -4; sleep 0.2; done ) > "$SMX_SCR/A-screens-$tag.txt" 2>&1 &
  if [ "$kind" = takeover ]; then
    # the user keeps typing 1 s after the wake: the held Enter must be dropped
    local n0; n0=$($GREP -c "ready after" "$LOG" 2>/dev/null); n0=${n0:-0}
    send_text $S "r"; sleep 0.1; send_text $S "eply with just: $tag"; sleep 0.1; T send-keys -t $S Enter
    # once Codex is ready (logged) and the Enter is still held, keep typing
    wait_until 15 bash -c "[ \$(grep -c 'ready after' $LOG) -gt $n0 ]"
    sleep 0.8; send_text $S " extra"
    echo "   $tag: typed ' extra' at +$(python3 -c "import time; print(round(time.time()-$t0,1))")s"
    sleep 15
    check "$tag: no auto-Enter after the user typed more" [ "$(cx_count "reply with just: $tag")" = 0 ]
    check "$tag: text + extra still in the box" screen_has $S "reply with just: $tag extra"
    T send-keys -t $S C-u; sleep 0.5; cx_prompt "reply with just: after-$tag"; sleep 10
    return
  elif [ "$kind" = twoenter ]; then
    # two Enters in the held input: "<A>⏎<B>⏎"
    send_text $S "r"; sleep 0.1; send_text $S "eply with just: ${tag}A"; T send-keys -t $S Enter
    send_text $S "reply with just: ${tag}B"; T send-keys -t $S Enter
    sleep 25
    echo "   $tag: A sent $(cx_count "reply with just: ${tag}A")x, B sent $(cx_count "reply with just: ${tag}B")x; log: $($GREP 'replayed Enter' "$LOG" | tail -2 | tr '\n' ' ')"
    screen $S | grep -v '^\s*$' | tail -6 | sed 's/^/   | /'
    check "$tag: A submitted" [ "$(cx_count "reply with just: ${tag}A")" -ge 1 ]
    check "$tag: B not lost (submitted or in the box)" bash -c "[ $(cx_count "reply with just: ${tag}B") -ge 1 ] || tmux -L smx-A capture-pane -p -t $S | grep -q '${tag}B'"
    if screen_has $S "${tag}B"; then T send-keys -t $S Enter; sleep 10; fi
    return
  elif [ "$kind" = slow ]; then
    local text="reply with just: $tag" i
    for ((i = 0; i < ${#text}; i++)); do send_text $S "${text:i:1}"; sleep 0.15; done
    T send-keys -t $S Enter
  else
    send_text $S "r"; sleep 0.1; send_text $S "eply with just: $tag"; sleep 0.1; T send-keys -t $S Enter
  fi
  sleep 15
  local ready; ready=$($GREP "ready after" "$LOG" | tail -1 | awk '{print $4}')
  # key -> prompt submitted, from the rollout's timestamp of the user message
  local ts e2e; ts=$($GREP -m1 "\"text\":\"reply with just: $tag\"" "$(rollout)" | jq -r .timestamp 2>/dev/null)
  e2e=$( [ -n "$ts" ] && python3 -c "import datetime; print(round(datetime.datetime.fromisoformat('${ts%Z}+00:00').timestamp()-$t0,2))" || echo none)
  local sent; sent=$($GREP 'replayed Enter' "$LOG" | tail -1 | $GREP -o 'after [0-9.]*s')
  check "$tag submitted (ready after $ready, key->submitted ${e2e}s, log: ${sent:-no replayed-Enter line})" [ "$(cx_count "reply with just: $tag")" -ge 1 ]
  # leftovers would hold it awake: send whatever is left so the next round can sleep
  if screen_has $S "› reply with just: $tag"; then T send-keys -t $S Enter; sleep 10; fi
}
for ((n = 1; n <= ROUNDS; n++)); do round turn $n; round short $n; done
[ -n "${SKIP_SLOW:-}" ] || round slow 1
if [ -n "${EXTRA:-}" ]; then round takeover 1; round twoenter 1; fi
finish
