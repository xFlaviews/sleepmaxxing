#!/usr/bin/env bash
# D: N sleeping Claude sessions woken by one key each, all at the same moment
# (N re-exec'd wrappers resuming claude together, the machine loaded). Every
# key must land in its prompt. Cheap: it RESUMES existing conversations of the
# work dir (SMX_IDS, or the N newest transcripts there) instead of starting
# new ones, and sends no prompt. Also follows the process count of the woken
# trees for SMX_SETTLE seconds (does it settle back to the awake count?).
#
# SMX_LOAD=k runs k busy loops while they wake (a loaded machine: slow wakes).
# Env: SMX_LOAD (0)  SMX_N (8)  SMX_IDS ("id id ...")  SMX_SETTLE (60)  SMX_ROUNDS (1)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
LOAD="${SMX_LOAD:-0}"; N="${SMX_N:-8}"; SETTLE="${SMX_SETTLE:-60}"; ROUNDS="${SMX_ROUNDS:-1}"
d_setup storm
export SLEEPMAXXING_LOG="$SMX_SCR/log-D-storm.txt"
: > "$SLEEPMAXXING_LOG"
SHOTS="$SMX_SCR/storm-shots"; rm -rf "$SHOTS"; mkdir -p "$SHOTS"
PROJ="$HOME/.claude/projects/$(cd "$WORKDIR" && pwd -P | sed 's#[^A-Za-z0-9]#-#g')"
IDS="${SMX_IDS:-$(ls -t "$PROJ"/*.jsonl | head -"$N" | xargs -n1 basename | sed 's/\.jsonl$//' | tr '\n' ' ')}"
declare -a W; i=0
for id in $IDS; do
  i=$((i + 1)); [ "$i" -gt "$N" ] && break
  W[$i]=$(start_agent "s$i" "$BIN" run --dangerously-skip-permissions --resume "$id") || die "s$i never registered"
  note "s$i wrapper ${W[$i]} resumes $id"
done
N=$i
for i in $(seq 1 "$N"); do wait_for 120 claude_ready "s$i" || { pane "s$i" | tail; die "s$i no prompt"; }; done
sleep 8
total() { local kb=0 n=0 k c i; for i in $(seq 1 "$N"); do read -r k c < <(tree_rss "${W[$i]}"); kb=$((kb + k)); n=$((n + c)); done; echo "$kb $n"; }
read -r AKB AN < <(total); note "awake: $(mb "$AKB") MB / $AN procs"
for r in $(seq 1 "$ROUNDS"); do
  echo "== round $r: sleep all"
  for i in $(seq 1 "$N"); do "$BIN" sleep "${W[$i]}" >/dev/null 2>&1; done
  all_asleep() { local i; for i in $(seq 1 "$N"); do is_asleep "${W[$i]}" || return 1; done; }
  wait_for 60 all_asleep || for i in $(seq 1 "$N"); do is_asleep "${W[$i]}" || { "$BIN" sleep "${W[$i]}" >/dev/null 2>&1; }; done
  wait_for 60 all_asleep
  check "round $r: all $N asleep" all_asleep
  sleep 3
  key=$(printf "\\x$(printf %x $((96 + r)))")   # a, b, c ... per round
  echo "== round $r: one key '$key' each, all at once"
  HOGS=""; for h in $(seq 1 "$LOAD"); do perl -e 'while(1){}' & HOGS="$HOGS $!"; done
  for i in $(seq 1 "$N"); do T send-keys -t "s$i:" -l "$key"; done
  for t in $(seq 1 60); do
    for i in $(seq 1 "$N"); do { echo "--- t=$t $(now)"; pane "s$i"; } >> "$SHOTS/r$r-s$i.txt"; done
    sleep 0.5
  done
  all_awake() { local i; for i in $(seq 1 "$N"); do is_awake "${W[$i]}" && not_waking "s$i" || return 1; done; }
  wait_for 120 all_awake
  [ -n "$HOGS" ] && kill $HOGS 2>/dev/null
  sleep 5
  LOST=""
  for i in $(seq 1 "$N"); do pane_has "s$i" "❯.{0,4}$key *\$" || LOST="$LOST s$i"; done
  check "round $r: every key landed in its prompt (lost:${LOST:- none})" [ -z "$LOST" ]
  # The wrapper retypes held keys it can't see in the box: a misfire doubles them.
  DOUBLED=""
  for i in $(seq 1 "$N"); do pane_has "s$i" "❯.{0,4}$key$key" && DOUBLED="$DOUBLED s$i"; done
  check "round $r: no key typed twice (doubled:${DOUBLED:- none})" [ -z "$DOUBLED" ]
  for s in $LOST; do note "$s screen:"; pane "$s" | /usr/bin/grep -v '^ *$' | tail -12 | sed 's/^/        /'; done
  for t in 0 15 30 45 60; do
    [ "$t" -le "$SETTLE" ] || break
    read -r K C < <(total); note "t+${t}s after wake: $(mb "$K") MB / $C procs (awake was $AN)"
    sleep 15
  done
  for i in $(seq 1 "$N"); do T send-keys -t "s$i:" C-u; done
done
[ "$FAILS" = 0 ]
