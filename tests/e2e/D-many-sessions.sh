#!/usr/bin/env bash
# D: N Claude sessions under the wrapper at once. One tiny prompt each, then
# all idle -> all must fall asleep; total tree RSS awake vs asleep, sum of the
# wrappers' RSS asleep; then one key each -> all must wake with the key in the
# prompt and the earlier answer back on screen; nothing left over.
#
# SMX_IDS="id ..." resumes those conversations instead of starting new ones
# (no new-session cost; the prompt is still sent).
# Env: SMX_IDS  SMX_N (8; CI: 2)  SMX_IDLE_SECS (30)  SMX_SLEEP_WAIT (240)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"

N="${SMX_N:-8}"
IDLE="${SMX_IDLE_SECS:-30}"
SLEEP_WAIT="${SMX_SLEEP_WAIT:-240}"
d_setup many
export SLEEPMAXXING_LOG="$SMX_SCR/log-D-many.txt"
: > "$SLEEPMAXXING_LOG"
# Start with a huge threshold so nothing sleeps before the awake measurement;
# the wrapper rereads the config every tick.
set_idle_minutes 600

declare -a W
echo "== starting $N claude sessions"
read -r -a IDA <<<"${SMX_IDS:-}"
for i in $(seq 1 "$N"); do
  RES=""; [ -n "${IDA[$((i - 1))]:-}" ] && RES="--resume ${IDA[$((i - 1))]}"
  W[$i]=$(start_agent "s$i" "$BIN" run --dangerously-skip-permissions $RES) || die "s$i: wrapper never registered"
  note "s$i wrapper ${W[$i]}"
  sleep 2
done
for i in $(seq 1 "$N"); do
  wait_for 120 claude_ready "s$i" || { pane "s$i"; die "s$i: prompt never appeared"; }
done
sleep 3
for i in $(seq 1 "$N"); do type_prompt "s$i" "reply with just: ok" claude; done
NOANS=0
for i in $(seq 1 "$N"); do
  wait_for 180 claude_answered "s$i" || { NOANS=$((NOANS + 1)); note "s$i: no answer"; pane "s$i" | tail -6; }
done
check "every session answered its prompt ($NOANS missing)" [ "$NOANS" = 0 ]
sleep 10

total() {  # sum of tree RSS and process counts over all wrappers
  local kb=0 n=0 k c i
  for i in $(seq 1 "$N"); do read -r k c < <(tree_rss "${W[$i]}"); kb=$((kb + k)); n=$((n + c)); done
  echo "$kb $n"
}
read -r AWAKE_KB AWAKE_N < <(total)
SNAP=""
for i in $(seq 1 "$N"); do SNAP="$SNAP $(snapshot_tree "${W[$i]}")"; done
note "awake: $(mb "$AWAKE_KB") MB in $AWAKE_N processes ($(mb $((AWAKE_KB / N))) MB per session)"

echo "== idle threshold -> ${IDLE}s, waiting up to ${SLEEP_WAIT}s for all to sleep"
set_idle_minutes "$(awk -v s="$IDLE" 'BEGIN { print s / 60 }')"
all_asleep() { local i; for i in $(seq 1 "$N"); do is_asleep "${W[$i]}" || return 1; done; }
T0=$(date +%s)
wait_for "$SLEEP_WAIT" all_asleep
NOT=0
for i in $(seq 1 "$N"); do
  if ! is_asleep "${W[$i]}"; then NOT=$((NOT + 1)); note "s$i still awake, held_by: $(st_field "${W[$i]}" held_by)"; pane "s$i" | tail -5; fi
done
note "all asleep after $(( $(date +%s) - T0 ))s"
check "all $N sessions fell asleep ($NOT did not)" [ "$NOT" = 0 ]
sleep 4
read -r ASLEEP_KB ASLEEP_N < <(total)
WR_KB=0; for i in $(seq 1 "$N"); do WR_KB=$((WR_KB + $(rss_of "${W[$i]}"))); done
FREED=0; for i in $(seq 1 "$N"); do FREED=$((FREED + $(st_field "${W[$i]}" freed_kb))); done
note "asleep: $(mb "$ASLEEP_KB") MB in $ASLEEP_N processes; wrappers alone: $(mb "$WR_KB") MB ($(mb $((WR_KB / N))) MB each)"
note "freed (tree difference): $(mb $((AWAKE_KB - ASLEEP_KB))) MB; wrappers' own freed_kb sum: $(mb "$FREED") MB"
check "asleep trees are only the wrappers ($ASLEEP_N processes for $N wrappers)" [ "$ASLEEP_N" = "$N" ]
# Asleep, each wrapper is a fresh re-exec of itself: ~2.6 MB, named like the agent.
MAXW=0; for i in $(seq 1 "$N"); do r=$(rss_of "${W[$i]}"); [ "$r" -gt "$MAXW" ] && MAXW=$r; done
check "every asleep wrapper is light (max $MAXW KB < 4096 KB)" [ "$MAXW" -lt 4096 ]
for i in $(seq 1 "$N"); do
  c="$(cmd_of "${W[$i]}")"
  case "$c" in "claude --dangerously-skip-permissions"*) ;; *) fail "s$i asleep process is named like the agent (ps: $c)";; esac
done
check "no sleep hand-over file left in the runtime dir ($(asleep_files))" [ "$(asleep_files)" = 0 ]
LEFT="$(still_alive "$SNAP" | tr '\n' ' ')"
check "no claude/MCP process of the awake trees survives sleep${LEFT:+: $LEFT}" [ -z "${LEFT// }" ]
for i in $(seq 1 "$N"); do
  check "s$i badge on the frozen screen" pane_has "s$i" 'asleep.*any key wakes'
done
set_idle_minutes 600   # nothing may fall back asleep while we check the wake

echo "== waking each with one key"
for i in $(seq 1 "$N"); do T send-keys -t "s$i:" -l z; done
T0=$(now)
all_awake() { local i; for i in $(seq 1 "$N"); do is_awake "${W[$i]}" && not_waking "s$i" || return 1; done; }
wait_for 120 all_awake
note "all awake after $(awk -v a="$T0" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }')s (sequential check)"
sleep 6
for i in $(seq 1 "$N"); do
  check "s$i woke" is_awake "${W[$i]}"
  check "s$i key z is in the prompt" pane_has "s$i" '❯.{0,4}z *$'
  check "s$i key z not typed twice" eval '! pane_has "s$i" "❯.{0,4}zz"'
  check "s$i earlier answer back on screen" claude_answered "s$i"
done
check "no sleep hand-over file left after waking ($(asleep_files))" [ "$(asleep_files)" = 0 ]
read -r WOKEN_KB WOKEN_N < <(total)
note "woken: $(mb "$WOKEN_KB") MB in $WOKEN_N processes"

echo
echo "| stage | total tree RSS | processes |"
echo "|---|---:|---:|"
echo "| awake ($N sessions) | $(mb "$AWAKE_KB") MB | $AWAKE_N |"
echo "| asleep | $(mb "$ASLEEP_KB") MB | $ASLEEP_N |"
echo "| woken | $(mb "$WOKEN_KB") MB | $WOKEN_N |"
echo "wrappers alone asleep: $(mb "$WR_KB") MB"
[ "$FAILS" = 0 ]
