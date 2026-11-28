#!/usr/bin/env bash
# B round 3 (Codex): attack on "skip rollouts whose originator isn't
# codex-tui". A conversation started by `codex exec` (originator codex_exec)
# and then continued interactively with `sleepmaxxing codex resume <id>`
# is a normal workflow. The wrapper must still find that session file
# (it is resuming by id) and the session must sleep once idle.
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/cx-rexec
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-20}
S=b-cxR
REAL=$(command -v codex)
(cd "$WORK" && "$REAL" exec --dangerously-bypass-approvals-and-sandbox "reply with just: EXECSEED" </dev/null >/dev/null 2>&1)
f=$(for x in $(ls -t ~/.codex/sessions/*/*/*/*.jsonl | head -10); do head -1 "$x" | /usr/bin/grep -q "\"cwd\":\"$WORK\"" && { echo "$x"; break; }; done)
id=$(head -1 "$f" | jq -r .payload.id); say "exec conversation $id originator $(head -1 "$f" | jq -r .payload.originator)"
start "$S" codex "$IDLE" resume --dangerously-bypass-approvals-and-sandbox "$id"
wait_screen "$S" 'EXECSEED' 40 || { fail "resume didn't show the exec conversation"; screen "$S" | tail -5; finish; }
sleep 3
send "$S" "reply with just: RESUMED"
wait_screen "$S" 'RESUMED$|• RESUMED' 90
sleep 3
s=$(st "$S" '.session_id // ""'); say "wrapper tracks '$s'"
[ "$s" = "$id" ] && pass "wrapper tracks the resumed exec conversation" || fail "wrapper tracks '$s' instead of $id"
if wait_asleep "$S" $((IDLE + 40)); then pass "resumed exec conversation sleeps when idle"
else fail "never slept; held_by=$(st "$S" '.held_by // "-"')"; fi
finish
