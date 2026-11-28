#!/usr/bin/env bash
# D: run benchmarks/run.sh SMX_RUNS times and report min/median/max of awake
# RSS, asleep RSS and wake time.
#
# run.sh writes results/<date>-<host>.md next to itself, which would overwrite
# the committed results file. So this runs a COPY of run.sh from an output
# dir (SMX_OUT, default $SMX_SCR/bench-D) and keeps each run's file as run-N.md.
# Isolation: run.sh has no runtime-dir knob, but the wrapper and its
# `status` calls inherit XDG_RUNTIME_DIR from here; XDG_CONFIG_HOME is set by
# run.sh itself to a temp dir.
#
# Env: SMX_RUNS (3; CI: 1)  SMX_OUT  SMX_BIN  SMX_WORKDIR  SMX_IDLE_SECS (run.sh's 45)
# Note: the work dir must be trusted AND have every project MCP server
# (.mcp.json up the tree, e.g. ~/.mcp.json) approved or rejected, or Claude's
# MCP approval dialog swallows the typed prompt and run.sh fails.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
RUNS="${SMX_RUNS:-3}"
OUT="${SMX_OUT:-$SMX_SCR/bench-D}"
mkdir -p "$OUT" "$SMX_SCR/rt-D/bench"
cp "$HERE/../../benchmarks/run.sh" "$OUT/run.sh"
export SMX_BIN="$BIN" SMX_WORKDIR="$WORKDIR" SMX_TMUX="${SMX_TMUX:-smx-D-bench}" XDG_RUNTIME_DIR="$SMX_SCR/rt-D/bench"

for i in $(seq 1 "$RUNS"); do
  echo "== run $i"
  (cd "$OUT" && ./run.sh > "run-$i.log" 2>&1); rc=$?
  mv "$OUT"/results/*.md "$OUT/run-$i.md" 2>/dev/null
  check "benchmark run $i exits 0" [ "$rc" = 0 ]
  [ "$rc" = 0 ] || tail -15 "$OUT/run-$i.log"
done

stat3() {  # min median max of numbers on stdin
  sort -n | awk '{ a[NR] = $1 } END { if (!NR) { print "n/a"; exit }
    m = (NR % 2) ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2
    printf "min %s / median %s / max %s (n=%d)\n", a[1], m, a[NR], NR }'
}
field() { for f in "$OUT"/run-*.md; do awk -v k="$1" -F'|' '$2 ~ "^ *"k" *$" { gsub(/[^0-9.]/, "", $3); print $3 }' "$f"; done; }
procs() { for f in "$OUT"/run-*.md; do awk -v k="$1" -F'|' '$2 ~ "^ *"k" *$" { gsub(/[^0-9]/, "", $4); print $4 }' "$f"; done; }
echo
echo "awake  MB:   $(field awake | stat3)   procs: $(procs awake | tr '\n' ' ')"
echo "asleep MB:   $(field asleep | stat3)   procs: $(procs asleep | tr '\n' ' ')"
echo "woken  MB:   $(field woken | stat3)"
echo "wake s:      $(for f in "$OUT"/run-*.md; do sed -n 's/.*Wake: \([0-9.]*\) s.*/\1/p' "$f"; done | stat3)"
echo "badge freed: $(for f in "$OUT"/run-*.md; do sed -n 's/.*badge "freed N MB"): \([0-9]*\) MB.*/\1/p' "$f"; done | stat3)"
echo "asleep after:$(for f in "$OUT"/run-*.md; do sed -n 's/.*Fell asleep \([0-9]*\) s.*/\1/p' "$f"; done | stat3)"
[ "$FAILS" = 0 ]
