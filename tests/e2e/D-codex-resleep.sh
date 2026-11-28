#!/usr/bin/env bash
# D: a Codex session woken WITHOUT a key (`sleepmaxxing wake <pid>`, as herdr
# and the CLI do) must be able to fall asleep again.
#
# Found by D-cycle-endurance.sh: after such a wake the wrapper holds the
# session forever with "keys typed since the last prompt". Nobody typed: the
# terminal (here tmux; any real terminal does the same) answers the queries
# Codex sends while starting, e.g. DA "\e[?1;2;4c" and cursor position
# "\e[1;1R", and Session::on_input counts every byte reaching stdin while
# awake as a keystroke (last_input_at), which held_by() compares against the
# last Codex turn event.
#
# Env: SMX_RESLEEP_WAIT (60)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
d_setup codex-resleep
export SLEEPMAXXING_LOG="$SMX_SCR/log-D-codex-resleep.txt"
: > "$SLEEPMAXXING_LOG"
WAIT="${SMX_RESLEEP_WAIT:-60}"

W=$(start_agent s1 "$BIN" codex) || die "wrapper never registered"
wait_for 90 pane_has s1 '›' || { pane s1; die "codex prompt never appeared"; }
sleep 3
type_prompt s1 "reply with just: ok" codex
wait_for 120 codex_answered s1 || { pane s1; die "codex never answered"; }
sleep 5

try_sleep() { "$BIN" sleep "$W" >/dev/null 2>&1; wait_for 10 is_asleep "$W"; }
sleep_within() { local end=$(( $(date +%s) + $1 )); until try_sleep; do [ "$(date +%s)" -lt "$end" ] || return 1; done; }

check "sleeps after a prompt (before any wake)" sleep_within "$WAIT"
"$BIN" wake "$W" >/dev/null 2>&1
check "wakes on \`sleepmaxxing wake\`" wait_for 60 is_awake "$W"
sleep 5   # Codex is up and has drawn; no key is ever sent from here on
if sleep_within "$WAIT"; then
  pass "falls asleep again after a keyless wake"
else
  fail "falls asleep again after a keyless wake (held_by: $(st_field "$W" held_by))"
fi
[ "$FAILS" = 0 ]
