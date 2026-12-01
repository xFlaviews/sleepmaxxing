#!/usr/bin/env bash
# Round 2: the permission mode and /add-dir directories must survive
# sleep -> re-exec (fresh process) -> wake.
#  a. started with --permission-mode plan: wakes in plan mode
#  b. switched with shift+tab (no prompt sent after): wakes in the new mode
#  c. /add-dir <dir>: the resumed claude gets it back (--add-dir in its argv)
#  d. a second sleep/wake cycle keeps both
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=reexec-perm; trap 'cleanup_sessions $S' EXIT
# An existing folder outside the session's cwd (one inside it is not "added"); nothing is created.
EXTRA=${SMX_ADD_DIR:-$(cd "$(dirname "$0")" && pwd)}
rss() { /bin/ps -o rss= -p "$(wpid $S)" | tr -d ' '; }
light() { local r; r=$(rss); [ -n "$r" ] && [ "$r" -lt 8000 ] && [ "$(basename "$(/bin/ps -o comm= -p "$(wpid $S)")")" = claude ]; }
sleep_light() { force_sleep $S && wait_until 10 light; }
mode_line() { screen $S | $GREP -o 'plan mode on\|accept edits on\|auto mode on\|manual mode on\|bypass permissions on' | tail -1; }
last_resume() { $GREP "resume with" "$SMX_SCR/log-A-$S.txt" | tail -1; }

start_agent $S run --permission-mode plan
wait_until 40 claude_ready $S || { fail "claude start"; screen $S; finish; exit 1; }; sleep 2
send_prompt $S "reply with just: ok"
wait_until 60 bash -c "tmux -L smx-A capture-pane -p -t $S | $GREP -q '⏺ ok\|⏺ Ok\|⏺ OK'" || { fail "no reply"; screen $S; }
sleep 2
check "start: plan mode on (mode=[$(mode_line)])" [ "$(mode_line)" = "plan mode on" ]

# a
check "a: sleeps and re-execs" sleep_light
T send-keys -t $S Escape; wait_woken $S
echo "   a: $(last_resume)"
check "a: wakes in plan mode (mode=[$(mode_line)])" [ "$(mode_line)" = "plan mode on" ]

# b. shift+tab to accept edits, no prompt after
for i in 1 2 3 4 5; do [ "$(mode_line)" = "accept edits on" ] && break; T send-keys -t $S BTab; sleep 1.2; done
check "b: switched to accept edits" [ "$(mode_line)" = "accept edits on" ]
sleep 2
check "b: sleeps and re-execs" sleep_light
T send-keys -t $S Escape; wait_woken $S
echo "   b: $(last_resume)"
check "b: wakes in accept edits (mode=[$(mode_line)])" [ "$(mode_line)" = "accept edits on" ]

# c. /add-dir: two dialogs (trust the folder: default "No"; then "Yes, for this session")
send_text $S "/add-dir $EXTRA"; sleep 1.5; T send-keys -t $S Enter; sleep 4
if screen_has $S "Yes, add it"; then T send-keys -t $S Down; sleep 1; T send-keys -t $S Enter; sleep 4; fi
if screen_has $S "Yes, for this session"; then T send-keys -t $S Enter; sleep 4; fi
check "c: hook saw the directory ($(jq -c .added_dirs $RT/sleepmaxxing/$(wpid $S).hooks.json 2>/dev/null))" \
  bash -c "jq -r '.added_dirs[]?' $RT/sleepmaxxing/$(wpid $S).hooks.json | grep -qF '$EXTRA'"
send_prompt $S "reply with just: ok2"; sleep 12; clear_box $S
check "c: sleeps and re-execs" sleep_light
# wake by typing (what a user does): the keys must reach the prompt box
send_text $S "reply with just: rxPC"; sleep 8
echo "   c: 8 s after the wake:"; screen $S | $GREP -v '^\s*$' | tail -8 | sed 's/^/   | /'
$GREP "revealed\|resume with" "$SMX_SCR/log-A-$S.txt" | tail -2 | sed 's/^/   log: /'
check "c: no dialog stops the resume" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep -q 'Enter to confirm'"
# answer the folder-trust dialog the resume shows (never Esc: it quits Claude)
if screen_has $S "Yes, add it"; then T send-keys -t $S Down; sleep 1; T send-keys -t $S Enter; fi
wait_until 40 wake_done $S; sleep 3
$GREP "ready after\|not ready\|dropped" "$SMX_SCR/log-A-$S.txt" | tail -2 | sed 's/^/   log: /'
check "c: keys typed to wake are in the box (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "reply with just: rxPC" ]
echo "   c: $(last_resume)"
# A dir trusted only for that session can't come back without Claude's "No, exit" dialog (round-2 F4):
# the wrapper restores it only if Claude trusts it for good, else logs that it didn't.
# Claude trusts per git repository: a trusted project covers the dir only at or below its git root.
root=$(git -C "$EXTRA" rev-parse --show-toplevel 2>/dev/null || echo /)
if jq -e --arg d "$EXTRA" --arg r "$root" '[.projects // {} | to_entries[] | select(.value.hasTrustDialogAccepted == true) | .key as $k | select(($d == $k or ($d | startswith($k + "/"))) and ($k == $r or ($k | startswith($r + "/")) or $r == "/"))] | length > 0' ~/.claude.json >/dev/null 2>&1; then
  check "c: resume argv has --add-dir $EXTRA (trusted for good)" bash -c "grep 'resume with' $SMX_SCR/log-A-$S.txt | tail -1 | grep -qF '$EXTRA'"
else
  check "c: untrusted dir left out of the resume argv" bash -c "! grep 'resume with' $SMX_SCR/log-A-$S.txt | tail -1 | grep -qF '$EXTRA'"
  check "c: log says it wasn't restored" bash -c "grep -qF '/add-dir $EXTRA not restored' $SMX_SCR/log-A-$S.txt"
fi
check "c: still accept edits (mode=[$(mode_line)])" [ "$(mode_line)" = "accept edits on" ]
clear_box $S

# d. again, no changes
check "d: sleeps and re-execs" sleep_light
T send-keys -t $S x; sleep 8
if screen_has $S "Yes, add it"; then T send-keys -t $S Down; sleep 1; T send-keys -t $S Enter; fi
wait_woken $S
echo "   d: $(last_resume)"
check "d: no dialog on the second wake either" bash -c "! tmux -L smx-A capture-pane -p -t $S | grep -q 'Enter to confirm'"
check "d: mode kept (mode=[$(mode_line)])" [ "$(mode_line)" = "accept edits on" ]
finish
