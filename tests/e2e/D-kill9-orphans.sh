#!/usr/bin/env bash
# D: `kill -9 <wrapper>` must not leave claude, the PTY leader or MCP servers
# running. Nothing can clean up after SIGKILL, so this relies on the PTY: once
# the wrapper is gone the master side must close, so the agent gets SIGHUP.
# If a child inherited the master fd (no close-on-exec), the PTY stays open
# and the whole tree is orphaned under launchd/init.
#
# Env: SMX_AGENT=claude|codex (claude)  SMX_ORPHAN_WAIT (20 s)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/D-lib.sh"
AGENT="${SMX_AGENT:-claude}"
WAIT="${SMX_ORPHAN_WAIT:-20}"
d_setup "kill9-$AGENT"

if [ "$AGENT" = codex ]; then
  W=$(start_agent s1 "$BIN" codex) || die "wrapper never registered"
  wait_for 90 pane_has s1 '›' || { pane s1; die "codex prompt never appeared"; }
else
  W=$(start_agent s1 "$BIN" run --dangerously-skip-permissions) || die "wrapper never registered"
  wait_for 90 claude_ready s1 || { pane s1; die "claude prompt never appeared"; }
fi
sleep 8   # let MCP servers start
SNAP="$(snapshot_tree "$W")"
read -r KB N < <(tree_rss "$W")
note "tree under wrapper $W: $N processes, $(mb "$KB") MB:$SNAP"
check "the agent tree has children to orphan ($((N - 1)))" [ "$N" -gt 1 ]

kill -9 "$W"
gone() { [ -z "$(still_alive "$SNAP")" ]; }
wait_for "$WAIT" gone
LEFT="$(still_alive "$SNAP" | tr '\n' ' ')"
check "nothing of the tree survives kill -9 of the wrapper within ${WAIT}s${LEFT:+ (left: $LEFT)}" [ -z "${LEFT// }" ]
ENVLEFT="$(env_pids "$W" | tr '\n' ' ')"
check "no process carries SLEEPMAXXING_PID=$W any more${ENVLEFT:+ ($ENVLEFT)}" [ -z "${ENVLEFT// }" ]
for p in $(still_alive "$SNAP" | cut -d: -f1); do note "  $("$PS" -o pid=,ppid=,stat=,command= -p "$p" | cut -c1-150)"; done
[ "$FAILS" = 0 ]
