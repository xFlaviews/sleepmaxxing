#!/usr/bin/env bash
# D: sleep/wake ONE session many times and look for leaks.
#
# Per cycle (forced with `sleepmaxxing sleep <pid>` / `wake <pid>`):
#   wrapper RSS asleep, wrapper CPU% asleep over SMX_CPU_SECS, processes of the
#   awake tree still alive after sleep (orphaned claude / MCP servers),
#   processes carrying the wrapper's SLEEPMAXXING_PID env (catches double
#   forks), zombies under the wrapper, wrapper fd count, files in the runtime dir.
# Before the cycles: wrapper CPU% awake-idle and asleep over SMX_IDLE_CPU_SECS.
# Every SMX_PROMPT_EVERY cycles a tiny prompt keeps the session real.
#
# SMX_ID=<claude session id> resumes that conversation instead of starting one.
# Env: SMX_AGENT=claude|codex (default claude)  SMX_CYCLES (40 claude / 15 codex)
#      SMX_CPU_SECS (30)  SMX_IDLE_CPU_SECS (120)  SMX_PROMPT_EVERY (5)
# CI-sized: SMX_CYCLES=3 SMX_CPU_SECS=5 SMX_IDLE_CPU_SECS=10
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"

AGENT="${SMX_AGENT:-claude}"
if [ "$AGENT" = codex ]; then CYCLES="${SMX_CYCLES:-15}"; else CYCLES="${SMX_CYCLES:-40}"; fi
CPU_SECS="${SMX_CPU_SECS:-30}"
IDLE_CPU_SECS="${SMX_IDLE_CPU_SECS:-120}"
EVERY="${SMX_PROMPT_EVERY:-5}"
PROMPT="reply with just: ok"
d_setup "endurance-$AGENT"
export SLEEPMAXXING_LOG="$SMX_SCR/log-D-endurance-$AGENT.txt"
: > "$SLEEPMAXXING_LOG"
CSV="$SMX_SCR/D-endurance-$AGENT.csv"
echo "cycle,prompted,sleep_s,wake_s,wrapper_rss_kb,asleep_tree_kb,awake_tree_kb,awake_procs,cpu_pct_asleep,wrapper_rss_awake_kb,leftover,env_leftover,zombies,fds,rt_files" > "$CSV"

if [ "$AGENT" = codex ]; then
  W=$(start_agent s1 "$BIN" codex) || die "wrapper never registered"
  answered() { codex_answered s1; }
  ready() { pane_has s1 '›|context left|% left'; }
else
  W=$(start_agent s1 "$BIN" run --dangerously-skip-permissions ${SMX_ID:+--resume $SMX_ID}) || die "wrapper never registered"
  answered() { claude_answered s1; }
  ready() { claude_ready s1; }
fi
echo "== $AGENT under wrapper $W, $CYCLES cycles"
wait_for 90 ready || { pane s1; die "$AGENT prompt never appeared"; }
sleep 3

prompt() {
  type_prompt s1 "$PROMPT" "$AGENT"
  # count answers before/after: the pane may already show an old "ok"
  wait_for 120 answered || { note "no answer to the prompt"; return 1; }
  sleep 8
}
prompt || die "first prompt never answered"

# ---- idle CPU, awake and asleep -------------------------------------------
read -r AW_KB AW_N < <(tree_rss "$W")
note "wrapper RSS awake before the first sleep: $(rss_of "$W") KB"
note "awake tree: $(mb "$AW_KB") MB in $AW_N processes"
AWAKE_CPU=$(cpu_pct "$W" "$IDLE_CPU_SECS")
note "wrapper CPU awake-idle over ${IDLE_CPU_SECS}s: ${AWAKE_CPU}%"
check "awake-idle wrapper CPU < 2% (${AWAKE_CPU}%)" awk -v c="$AWAKE_CPU" 'BEGIN { exit !(c < 2) }'

force_sleep() {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    "$BIN" sleep "$W" >/dev/null 2>&1
    wait_for 20 is_asleep "$W" && return 0
    note "not asleep yet (held_by: $(st_field "$W" held_by); refused: $(st_json "$W" | jq -c .refused))"
  done
  return 1
}
force_wake() {
  "$BIN" wake "$W" >/dev/null 2>&1
  wait_for 90 is_awake "$W" || return 1
  sleep 0.3
  wait_for 90 not_waking s1 || return 1
  wait_for 30 ready
}

FIRST_RSS=""; FIRST_FDS=""; FIRST_RT=""
MAX_CPU=0; MAXRSS=0; HANDOVER=0; BADNAME=0; LEAKS=0; ZOMB=0; SLEEP_FAILS=0; WAKE_FAILS=0; PROMPT_FAILS=0
for c in $(seq 1 "$CYCLES"); do
  prompted=0
  if [ "$c" -gt 1 ] && [ $((c % EVERY)) -eq 0 ]; then
    prompted=1
    # A unique token per cycle, so an old answer on screen cannot match.
    type_prompt s1 "reply with just: ok$c" "$AGENT"
    fresh() { pane_has s1 "(⏺|●|•) *[Oo][Kk]$c\\b"; }
    if wait_for 120 fresh; then sleep 8; else PROMPT_FAILS=$((PROMPT_FAILS + 1)); note "cycle $c: no answer"; fi
  fi
  read -r AW_KB AW_N < <(tree_rss "$W")
  SNAP="$(snapshot_tree "$W")"
  t0=$(now)
  if ! force_sleep; then
    SLEEP_FAILS=$((SLEEP_FAILS + 1)); fail "cycle $c: did not fall asleep (held_by: $(st_field "$W" held_by))"
    pane s1 | tail -8; break
  fi
  t1=$(now)
  sleep 3   # let stopped processes be reaped
  LEFT="$(still_alive "$SNAP" | tr '\n' ' ')"
  ENVLEFT="$(env_pids "$W" | tr '\n' ' ')"
  Z=$(zombies_under "$W")
  RSS=$(rss_of "$W"); read -r AS_KB _ < <(tree_rss "$W")
  FDS=$(fd_count "$W"); RTF=$(rt_files); AJ=$(asleep_files)
  [ "$AJ" != 0 ] && { HANDOVER=$((HANDOVER + 1)); note "cycle $c: $AJ *.asleep.json in the runtime dir"; }
  case "$(cmd_of "$W")" in "$AGENT"*) ;; *) BADNAME=$((BADNAME + 1)); note "cycle $c: asleep process is '$(cmd_of "$W")'";; esac
  [ "$RSS" -gt "$MAXRSS" ] && MAXRSS=$RSS
  CPU=$(cpu_pct "$W" "$CPU_SECS")
  [ -z "$FIRST_RSS" ] && { FIRST_RSS=$RSS; FIRST_FDS=$FDS; FIRST_RT=$RTF; }
  if [ "$c" = 1 ] && [ "$IDLE_CPU_SECS" -gt "$CPU_SECS" ]; then
    LONG=$(cpu_pct "$W" "$IDLE_CPU_SECS")
    note "wrapper CPU asleep over ${IDLE_CPU_SECS}s: ${LONG}%"
    check "asleep wrapper CPU over ${IDLE_CPU_SECS}s < 0.5% (${LONG}%)" awk -v c="$LONG" 'BEGIN { exit !(c < 0.5) }'
  fi
  [ -n "${LEFT// }" ] && { LEAKS=$((LEAKS + 1)); note "cycle $c leftover from awake tree: $LEFT"; }
  [ -n "${ENVLEFT// }" ] && { LEAKS=$((LEAKS + 1)); note "cycle $c processes with SLEEPMAXXING_PID=$W: $ENVLEFT"; for p in $ENVLEFT; do note "   $("$PS" -o pid=,ppid=,stat=,command= -p "$p" | cut -c1-150)"; done; }
  [ "$Z" -gt 0 ] && ZOMB=$((ZOMB + 1))
  MAX_CPU=$(awk -v a="$MAX_CPU" -v b="$CPU" 'BEGIN { print (b > a) ? b : a }')
  t2=$(now)
  if ! force_wake; then
    WAKE_FAILS=$((WAKE_FAILS + 1)); fail "cycle $c: did not wake"; pane s1 | tail -8; break
  fi
  t3=$(now)
  sleep 2; RSS_AW=$(rss_of "$W")   # the wrapper itself, awake again
  sl=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
  wk=$(awk -v a="$t2" -v b="$t3" 'BEGIN { printf "%.1f", b - a }')
  echo "$c,$prompted,$sl,$wk,$RSS,$AS_KB,$AW_KB,$AW_N,$CPU,$RSS_AW,\"$LEFT\",\"$ENVLEFT\",$Z,$FDS,$RTF" >> "$CSV"
  printf '  cycle %2d%s sleep %5ss wake %5ss | wrapper %6s KB | awake tree %5s MB/%2s procs | cpu %5s%% | fds %3s | rt files %2s | left %s\n' \
    "$c" "$([ $prompted = 1 ] && echo '*' || echo ' ')" "$sl" "$wk" "$RSS/$RSS_AW" "$(mb "$AW_KB")" "$AW_N" "$CPU" "$FDS" "$RTF" "${LEFT:-0}${ENVLEFT:+ env:$ENVLEFT}"
  sleep 2
done

LAST=$(tail -1 "$CSV")
LAST_RSS=$(echo "$LAST" | awk -F, '{print $5}')
LAST_FDS=$(echo "$LAST" | awk -F, '{print $(NF-1)}')
LAST_RT=$(echo "$LAST" | awk -F, '{print $NF}')
DONE=$(( $(wc -l < "$CSV") - 1 ))
echo "== summary ($DONE/$CYCLES cycles; csv: $CSV)"
check "all $CYCLES cycles slept and woke ($DONE done)" [ "$DONE" = "$CYCLES" ]
check "no sleep failures ($SLEEP_FAILS)" [ "$SLEEP_FAILS" = 0 ]
check "no wake failures ($WAKE_FAILS)" [ "$WAKE_FAILS" = 0 ]
check "every periodic prompt answered ($PROMPT_FAILS missed)" [ "$PROMPT_FAILS" = 0 ]
check "no agent/MCP process outlives a sleep (cycles with leftovers: $LEAKS)" [ "$LEAKS" = 0 ]
check "no zombies under the wrapper (cycles with zombies: $ZOMB)" [ "$ZOMB" = 0 ]
check "wrapper RSS asleep does not grow: first ${FIRST_RSS} KB, last ${LAST_RSS} KB (allow +2 MB)" \
  [ "$(( ${LAST_RSS:-0} - ${FIRST_RSS:-0} ))" -le 2048 ]
# Since the sleep re-exec, an asleep wrapper is a fresh process (~2.6 MB).
check "wrapper RSS asleep stays light in every cycle (max ${MAXRSS} KB < 4096 KB)" [ "$MAXRSS" -lt 4096 ]
check "no sleep hand-over file left behind (cycles with one: $HANDOVER)" [ "$HANDOVER" = 0 ]
check "asleep process keeps the agent's name (cycles misnamed: $BADNAME)" [ "$BADNAME" = 0 ]
check "wrapper fds asleep do not grow: first $FIRST_FDS, last $LAST_FDS" [ "${LAST_FDS:-0}" -le "$(( ${FIRST_FDS:-0} + 1 ))" ]
check "runtime dir files do not accumulate: first $FIRST_RT, last $LAST_RT" [ "${LAST_RT:-0}" -le "${FIRST_RT:-0}" ]
check "asleep wrapper CPU per 30 s window max ${MAX_CPU}% < 0.5%" awk -v c="$MAX_CPU" 'BEGIN { exit !(c < 0.5) }'
note "runtime dir now: $(ls "$RTDIR" | tr '\n' ' ')"
[ "$FAILS" = 0 ]
