#!/usr/bin/env bash
# Tester C: an agent that does not exit on SIGTERM (hung, or slow to clean
# up). The wrapper waits KILL_GRACE (15 s) and then SIGKILLs. It must kill the
# AGENT (and so free its memory), not only the PTY leader in front of it.
# Uses a fake `codex` (no tokens): a bash script that ignores SIGTERM, writes
# a Codex-style session file under a private CODEX_HOME and holds a child
# process standing in for an MCP server. Also checks keys typed during the
# grace window (see C-rapid.sh for keys typed meanwhile) and the wrapper's own exit while the agent hangs.
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
FAKE=$SCR/cfg-C/fake
CFGF=$FAKE/xdg
mkdir -p "$FAKE/codex-home/sessions/2026/11/27" "$CFGF/sleepmaxxing"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
# fake codex: ignores SIGTERM; `resume <id>` reuses the id.
trap '' TERM HUP  # a hung agent with its own handlers: neither signal ends it
id=fake-$$; [ "$1" = resume ] && id=${@: -1}
f=$CODEX_HOME/sessions/2026/11/27/rollout-2026-11-27T00-00-00-$id.jsonl
ts() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }
sleep 100000 &   # stands in for an MCP server
echo "FAKE CODEX $id ready"
printf '› '
# Like Codex: the session file is created on the first prompt (after the first key).
while read -r line; do
  sleep 1.2  # event timestamps have 1 s resolution: keep them after the key
  if [ ! -f "$f" ]; then
    printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"%s","cwd":"%s","timestamp":"%s","originator":"codex-tui"}}\n' "$(ts)" "$id" "$PWD" "$(ts)" > "$f"
  fi
  # The prompt as Codex records it; the wrapper matches it against the `› …` line on screen.
  printf '{"timestamp":"%s","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"%s"}]}}\n' "$(ts)" "$line" >> "$f"
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_started"}}\n' "$(ts)" >> "$f"
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_complete"}}\n' "$(ts)" >> "$f"
  printf 'got: %s\n› ' "$line"
done
EOF
chmod +x "$FAKE/codex"
printf 'sleep_with_remote_control = true\nreal_codex = "%s"\n' "$FAKE/codex" > "$CFGF/sleepmaxxing/config.toml"
FENV="XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFGF CODEX_HOME=$FAKE/codex-home SLEEPMAXXING_LOG=$LOG SLEEPMAXXING_IDLE_SECS=600"
fsmx() { env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFGF" "$BIN" "$@"; }
fakes() { /bin/ps -axo pid=,args= | /usr/bin/grep -F "$FAKE/codex" | /usr/bin/grep -v -e grep -e __pty-leader | /usr/bin/awk '{print $1}'; }
cleanup() {
  T kill-server 2>/dev/null
  for p in $(fakes); do pkill -9 -P "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null; done
  for k in ${KID:-} ${KID2:-}; do kill -9 "$k" 2>/dev/null; done  # the stand-ins ignore TERM like their parent
}
KID=""; KID2=""
trap cleanup EXIT

T new-session -d -s g1 -x 100 -y 30 "env PS1='SH\$ ' bash --norc --noprofile"; sleep 0.5
T send-keys -t g1 "cd $WORK && env $FENV $BIN codex" Enter
sleep 4
W=$(/usr/bin/pgrep -P "$(pane_pid g1)" -f "$BIN" | head -1)
check "fake codex runs under the wrapper" sh -c "tmux -L smx-C capture-pane -p -t g1 | grep -q 'FAKE CODEX'"
T send-keys -t g1 "hi"; sleep 1; T send-keys -t g1 Enter; sleep 4
AGENT=$(fakes | head -1); KID=$(/usr/bin/pgrep -P "$AGENT" sleep | head -1)
check "found the agent and its child" [ -n "$AGENT" ] && [ -n "$KID" ]
note "wrapper $W agent $AGENT child $KID session=$(XDG_CONFIG_HOME=$CFGF st "$W" session_id)"
fsmx sleep "$W"
sleep 1
sleep 17
note "after 18 s: asleep=$(XDG_CONFIG_HOME=$CFGF st "$W" asleep) freed_kb=$(XDG_CONFIG_HOME=$CFGF st "$W" freed_kb)"
screen g1 | /usr/bin/grep -v '^ *$' | tail -2 | sed 's/^/  screen: /'
check "stuck agent: wrapper reports asleep" [ "$(XDG_CONFIG_HOME=$CFGF st "$W" asleep)" = True ]
check "stuck agent: the agent itself was killed after the grace period" sh -c "! kill -0 $AGENT 2>/dev/null"
check "stuck agent: its child (MCP stand-in) is gone" sh -c "! kill -0 ${KID:-999999} 2>/dev/null"
note "agent ppid now: $(/bin/ps -o ppid= -p "$AGENT" 2>/dev/null)"
# wrapper exit while an agent hangs on SIGTERM: must not hang forever
T send-keys -t g1 "x"; sleep 4
A2=$(fakes | /usr/bin/grep -v "^$AGENT\$" | head -1)
KID2=$(/usr/bin/pgrep -P "${A2:-0}" sleep | head -1)
note "resumed agent $A2 child $KID2"
kill -TERM "$W"
if wait_gone 20 "$W"; then pass "wrapper exits within 20 s with a hung agent"; else fail "wrapper exits within 20 s with a hung agent"; fi
check "hung agent killed when the wrapper exits" sh -c "! kill -0 ${A2:-0} 2>/dev/null"
sleep 1
check "hung agent's child killed when the wrapper exits" sh -c "! kill -0 ${KID2:-999999} 2>/dev/null"
summary
