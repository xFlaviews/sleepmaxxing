#!/usr/bin/env bash
# D: a real-size conversation under the wrapper. Copies one transcript over
# SMX_BIG_MB (50) from ~/.claude/projects into the work dir's project under a
# new session id, resumes it under the wrapper (no prompt is sent: nothing is
# billed), then measures: tree RSS awake, time to fall asleep after
# `sleepmaxxing sleep`, wrapper RSS and CPU asleep (after the re-exec), wake
# time to a ready prompt, and scrolling to the top of the pane's history after
# the wake. The copy is deleted on exit.
#
# Env: SMX_BIG_TRANSCRIPT (path; default: the smallest *.jsonl over SMX_BIG_MB)
#      SMX_BIG_MB (50)  SMX_CPU_SECS (60)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
BIG_MB="${SMX_BIG_MB:-50}"
CPU_SECS="${SMX_CPU_SECS:-60}"
d_setup long
printf 'sleep_with_remote_control = true\nidle_minutes = 600\ncompact_while_asleep = false\n' > "$CFG/sleepmaxxing/config.toml"
export SLEEPMAXXING_LOG="$SMX_SCR/log-D-long.txt"
: > "$SLEEPMAXXING_LOG"

SRC="${SMX_BIG_TRANSCRIPT:-$(find "$HOME/.claude/projects" -name '*.jsonl' -not -path '*/subagents/*' -size +"${BIG_MB}"M -exec ls -l {} \; 2>/dev/null | sort -k5 -n | head -1 | awk '{print $NF}')}"
[ -f "$SRC" ] || die "no transcript over ${BIG_MB} MB"
OLD="$(basename "$SRC" .jsonl)"
NEW="$(uuidgen | tr 'A-Z' 'a-z')"
PROJ="$HOME/.claude/projects/$(cd "$WORKDIR" && pwd -P | sed 's#[^A-Za-z0-9]#-#g')"
mkdir -p "$PROJ"
COPY="$PROJ/$NEW.jsonl"
trap 'rm -f "$COPY"; d_cleanup' EXIT
sed "s/$OLD/$NEW/g" "$SRC" > "$COPY"
SIZE_MB=$(( $(wc -c < "$COPY") / 1048576 ))
note "transcript: $SIZE_MB MB, $(wc -l < "$COPY" | tr -d ' ') lines, copy of $OLD as $NEW"

t0=$(now)
W=$(start_agent s1 "$BIN" run --dangerously-skip-permissions --resume "$NEW") || die "wrapper never registered"
ready() { pane_has s1 '❯' && ! pane_has s1 'Resuming|Loading'; }
# A big session may first ask how to resume (summary or full): take the full one.
for i in $(seq 1 240); do
  ready && break
  if pane_has s1 '[Ff]ull session|[Rr]esume full'; then pane s1 | tail -12; T send-keys -t s1: Down; sleep 0.3; T send-keys -t s1: Enter; fi
  sleep 0.5
done
wait_for 120 ready || { pane s1 | tail -20; die "resumed session never showed a prompt"; }
note "resume to prompt (cold start under the wrapper): $(awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }') s"
sleep 10
read -r AW_KB AW_N < <(tree_rss "$W")
note "awake tree: $(mb "$AW_KB") MB in $AW_N processes; wrapper $(rss_of "$W") KB"
SNAP="$(snapshot_tree "$W")"

t0=$(now)
for i in 1 2 3 4 5 6; do "$BIN" sleep "$W" >/dev/null 2>&1; wait_for 20 is_asleep "$W" && break; note "held_by: $(st_field "$W" held_by)"; done
check "falls asleep on \`sleepmaxxing sleep\`" is_asleep "$W"
SL=$(awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }')
sleep 3
RSS=$(rss_of "$W"); read -r AS_KB AS_N < <(tree_rss "$W")
note "sleep took ${SL}s; asleep wrapper $RSS KB, tree $(mb "$AS_KB") MB / $AS_N procs; freed $(mb $((AW_KB - AS_KB))) MB (badge: $(st_field "$W" freed_kb) KB)"
check "asleep wrapper is light ($RSS KB < 4096)" [ "$RSS" -lt 4096 ]
check "asleep tree is the wrapper alone ($AS_N)" [ "$AS_N" = 1 ]
LEFT="$(still_alive "$SNAP" | tr '\n' ' ')"
check "nothing of the awake tree survives${LEFT:+: $LEFT}" [ -z "${LEFT// }" ]
check "no hand-over file left ($(asleep_files))" [ "$(asleep_files)" = 0 ]
check "badge on the frozen screen" pane_has s1 'asleep.*any key wakes'
CPU=$(cpu_pct "$W" "$CPU_SECS")
check "asleep CPU over ${CPU_SECS}s < 0.5% (${CPU}%)" awk -v c="$CPU" 'BEGIN { exit !(c < 0.5) }'

t0=$(now)
T send-keys -t s1: -l z
wait_for 180 is_awake "$W"; wait_for 180 not_waking s1; wait_for 60 ready
WK=$(awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }')
check "wakes (${WK}s)" is_awake "$W"
sleep 3
check "key z in the prompt after the wake" pane_has s1 '❯.{0,4}z *$'
read -r WO_KB WO_N < <(tree_rss "$W")
note "woken tree: $(mb "$WO_KB") MB / $WO_N procs; wrapper $(rss_of "$W") KB"

# Scroll to the top: tmux history of the pane, and the time copy-mode takes.
HIST=$(T display-message -p -t s1: '#{history_size}')
t0=$(now); T copy-mode -t s1:; T send-keys -t s1: -X history-top
TOP="$(T capture-pane -p -t s1:)"; ST=$(awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }')
T send-keys -t s1: -X cancel
note "pane history after wake: $HIST lines; copy-mode history-top in ${ST}s; top lines:"
echo "$TOP" | head -4 | sed 's/^/        /'
check "the resumed conversation is in the pane history ($HIST lines)" [ "$HIST" -gt 20 ]
echo "| transcript | sleep | asleep wrapper | asleep CPU | wake | awake tree | woken tree | history |"
echo "|---|---|---|---|---|---|---|---|"
echo "| $SIZE_MB MB | ${SL}s | $RSS KB | ${CPU}% | ${WK}s | $(mb "$AW_KB") MB/$AW_N | $(mb "$WO_KB") MB/$WO_N | $HIST |"
[ "$FAILS" = 0 ]
