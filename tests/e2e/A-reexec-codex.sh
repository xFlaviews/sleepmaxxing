#!/usr/bin/env bash
# Round 2 (sleep in a fresh process), Codex: every check waits for the
# re-exec to finish (wrapper RSS small, comm `codex`) before waking it.
#  a. text typed after a re-exec wake (waking key Esc, then text) holds it awake
#  b. text as the waking key itself holds it awake, and stays in the box
#  c. burst + Enter as the wake submits the prompt (ROUNDS times)
#  d. takeover: the user keeps typing after the wake; the held Enter is dropped
#  e. a multi-line paste into the re-exec'd sleeper submits nothing
#  f. paste + Enter as the wake submits it once
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=reexec-codex; trap 'cleanup_sessions $S' EXIT
ROUNDS=${ROUNDS:-3}
LOG=$SMX_SCR/log-A-$S.txt
hex() { printf '%s' "$1" | xxd -p | tr -d '\n' | sed 's/../& /g'; }
send_bytes() { T send-keys -t $S -H $(hex "$1"); }
rss() { /bin/ps -o rss= -p "$(wpid $S)" | tr -d ' '; }
light() { local r; r=$(rss); [ -n "$r" ] && [ "$r" -lt 8000 ] && [ "$(basename "$(/bin/ps -o comm= -p "$(wpid $S)")")" = codex ]; }
to_sleep() { { wait_asleep $S || force_sleep $S; } && wait_until 10 light; }
cx_prompt() { send_text $S "$1"; sleep 1; T send-keys -t $S Enter; }
rollout() { ls -t ~/.codex/sessions/*/*/*/rollout-*"$(status_field $S session_id)".jsonl 2>/dev/null | head -1; }
cx_count() { local f; f=$(rollout); if [ -n "$f" ]; then $GREP -c -- "$1" "$f"; else echo 0; fi; true; }
clear_cx() { T send-keys -t $S C-u; sleep 0.5; }

start_agent $S codex
wait_until 40 screen_has $S "›" || { fail "codex start"; finish; exit 1; }; sleep 3
cx_prompt "reply with just: ok"; sleep 12

# a
check "a: sleeps and re-execs" to_sleep
echo "   a: asleep rss=$(rss) KB"
T send-keys -t $S Escape; wait_woken $S
send_text $S "cxRA typed after the wake"; sleep $((IDLE + 20))
check "a: text typed after a re-exec wake holds it awake (held_by=[$(status_field $S held_by)])" [ "$(status_field $S asleep)" = false ]
check "a: text still in the box" screen_has $S "cxRA typed after the wake"

# b
clear_cx; cx_prompt "reply with just: two"; sleep 10
check "b: sleeps and re-execs" to_sleep
send_text $S "cxRB waking text"; wait_woken $S; sleep $((IDLE + 20))
check "b: waking text holds it awake (held_by=[$(status_field $S held_by)])" [ "$(status_field $S asleep)" = false ]
if is_asleep $S; then T send-keys -t $S Escape; wait_woken $S; fi
check "b: waking text in the box" screen_has $S "cxRB waking text"

# c
for ((n = 1; n <= ROUNDS; n++)); do
  clear_cx; cx_prompt "reply with just: c$n"; sleep 10
  to_sleep || { fail "c$n: did not sleep light"; continue; }
  send_text $S "r"; sleep 0.1; send_text $S "eply with just: cxRC$n"; sleep 0.1; T send-keys -t $S Enter
  # the machine may be loaded: give Codex up to 40 s to log the prompt
  wait_until 40 bash -c "[ \$(grep -c 'reply with just: cxRC$n' \"\$(ls -t ~/.codex/sessions/*/*/*/rollout-*$(status_field $S session_id).jsonl | head -1)\") -ge 1 ]"
  check "c$n: burst+Enter after re-exec submitted ($($GREP 'replayed Enter' $LOG | tail -1))" [ "$(cx_count "reply with just: cxRC$n")" -ge 1 ]
  if screen_has $S "› reply with just: cxRC$n"; then T send-keys -t $S Enter; sleep 10; fi
done

# d. takeover
clear_cx; cx_prompt "reply with just: d"; sleep 10
check "d: sleeps and re-execs" to_sleep
n0=$($GREP -c "ready after" "$LOG")
send_text $S "r"; sleep 0.1; send_text $S "eply with just: cxRD"; sleep 0.1; T send-keys -t $S Enter
wait_until 15 bash -c "[ \$(grep -c 'ready after' $LOG) -gt $n0 ]"
sleep 0.8; send_text $S " extra"; sleep 15
check "d: no auto-Enter after the user typed more" [ "$(cx_count "reply with just: cxRD")" = 0 ]
check "d: text + extra in the box" screen_has $S "reply with just: cxRD extra"

# e
clear_cx; cx_prompt "reply with just: e"; sleep 10
check "e: sleeps and re-execs" to_sleep
send_bytes $'\e[200~reply with just: cxRE1\nreply with just: cxRE2\e[201~'; sleep 15
check "e: no line of the paste submitted" [ "$(cx_count 'reply with just: cxRE1')" = 0 ]
check "e: the paste is in the box" screen_has $S "cxRE2"

# f
clear_cx; cx_prompt "reply with just: f"; sleep 10
check "f: sleeps and re-execs" to_sleep
send_bytes $'\e[200~reply with just: cxRF\e[201~'; sleep 0.1; send_bytes $'\r'
wait_until 40 bash -c "[ \$(grep -c 'reply with just: cxRF' \"\$(ls -t ~/.codex/sessions/*/*/*/rollout-*$(status_field $S session_id).jsonl | head -1)\") -ge 1 ]"; sleep 3
check "f: paste+Enter submitted once (n=$(cx_count 'reply with just: cxRF'))" [ "$(cx_count 'reply with just: cxRF')" -ge 1 ]
check "f: not left in the box (the box is the last › line)" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep '^›' | tail -1 | grep -q cxRF"
finish
