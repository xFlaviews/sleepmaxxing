#!/usr/bin/env bash
# D: kill -9 a wrapper around the sleep re-exec (while it stops claude, at the
# exec, after it). Nothing may be left running, `status` must not list the
# dead pid, and no <pid>.asleep.json may pile up in the runtime dir.
# RESUMES an existing conversation of the work dir (no new session cost).
#
# Env: SMX_ID (session id; default: newest transcript)  SMX_DELAYS ("0.3 0.8 1.2 1.6 2.5 5")
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
d_setup kill9-asleep
DELAYS="${SMX_DELAYS:-0.3 0.8 1.2 1.6 2.5 5}"
PROJ="$HOME/.claude/projects/$(cd "$WORKDIR" && pwd -P | sed 's#[^A-Za-z0-9]#-#g')"
ID="${SMX_ID:-$(ls -t "$PROJ"/*.jsonl | head -1 | xargs basename | sed 's/\.jsonl$//')}"
k=0
for d in $DELAYS; do
  k=$((k + 1))
  W=$(start_agent "k$k" "$BIN" run --dangerously-skip-permissions --resume "$ID") || die "never registered"
  wait_for 90 claude_ready "k$k" || die "no prompt"
  sleep 6
  SNAP="$(snapshot_tree "$W")"
  "$BIN" sleep "$W" >/dev/null 2>&1
  sleep "$d"
  state="$(st_field "$W" asleep) files=$(ls "$RTDIR" | tr '\n' ' ')"
  kill -9 "$W"
  sleep 4
  gone() { [ -z "$(still_alive "$SNAP")" ]; }
  wait_for 20 gone
  LEFT="$(still_alive "$SNAP" | tr '\n' ' ')"
  check "kill -9 ${d}s after sleep (was: $state): nothing survives${LEFT:+ ($LEFT)}" [ -z "${LEFT// }" ]
  check "kill -9 ${d}s after sleep: status no longer lists $W" [ -z "$(st_json "$W")" ]
  note "runtime dir: $(ls "$RTDIR" | tr '\n' ' ')"
  T kill-session -t "k$k:" 2>/dev/null
done
N=$(asleep_files)
check "no *.asleep.json piled up after $k kills ($N)" [ "$N" = 0 ]
[ "$FAILS" = 0 ]
