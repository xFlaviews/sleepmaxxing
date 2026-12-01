#!/usr/bin/env bash
# Round 2c: keys typed to wake a Claude whose resume stops at a dialog for longer
# than READY_TIMEOUT (30 s) must not be dropped (round-2 F3): they are replayed
# once the dialog is answered and the prompt box shows up idle.
# The dialog: a project .mcp.json with a server Claude hasn't seen, created while
# the session sleeps, so the resume opens "New MCP server found". It is answered
# "continue without" (no bypass mode: under --dangerously-skip-permissions the resume shows no dialog; Claude records it in .claude/settings.local.json) and the
# .mcp.json is removed at exit. The server command is `true`; nothing runs.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=dialog-hold; NAME="smxA-probe-$$"
trap 'rm -f "$WORK/.mcp.json"; cleanup_sessions $S' EXIT
start_claude $S || { fail "claude start"; finish; exit 1; }
clear_box $S
send_text $S "reply with just: rxDH"; sleep 3
check "sleeps" force_sleep $S; sleep 2
printf '{"mcpServers":{"%s":{"command":"true"}}}\n' "$NAME" > "$WORK/.mcp.json"
send_text $S " K"; sleep 8
screen $S | $GREP -v '^\s*$' | tail -6 | sed 's/^/   | /'
if ! screen_has $S "$NAME"; then echo "SKIP: no MCP dialog on wake"; finish; exit; fi
sleep 30   # past READY_TIMEOUT with the dialog still open
$GREP "not ready\|dropped\|left in\|kept\|Blocked" "$SMX_SCR/log-A-$S.txt" | tail -3 | sed 's/^/   log: /'
# "Continue without using this MCP server" is the last choice
for i in 1 2 3 4; do screen $S | $GREP -q '❯.*[Cc]ontinue without' && break; T send-keys -t $S Down; sleep 0.5; done
T send-keys -t $S Enter; sleep 12
$GREP "ready after\|not ready\|dropped\|again" "$SMX_SCR/log-A-$S.txt" | tail -3 | sed 's/^/   log: /'
box=$(draft_text $S)
check "draft + keys typed to wake land after the dialog (box=[$box])" [ "$box" = "reply with just: rxDH K" ]
check "nothing submitted" [ "$(submitted_count $S rxDH)" = 0 ]
finish
