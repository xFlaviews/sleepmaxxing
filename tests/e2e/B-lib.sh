# shellcheck shell=bash
# Shared helpers for tester B's adversarial e2e scripts (sourced, not run).
# Isolation per the adversarial brief: own tmux server, own runtime/config dirs.

SCR=${SCR:-${TMPDIR:-/tmp}/smx-e2e}
BIN=${SMX_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/target/release/sleepmaxxing}
SOCK=smx-B
RT=$SCR/rt-B
CFG=$SCR/cfg-B
WORK=${WORK:-${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B}
LOGDIR=$SCR/logs-B
FAILS=0

mkdir -p "$RT" "$CFG/sleepmaxxing" "$WORK" "$LOGDIR"
grep -q sleep_with_remote_control "$CFG/sleepmaxxing/config.toml" 2>/dev/null ||
    printf 'sleep_with_remote_control = true\n' >> "$CFG/sleepmaxxing/config.toml"

t() { tmux -L "$SOCK" "$@"; }
smx() { env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFG" "$BIN" "$@"; }
ts() { date +%H:%M:%S; }
say() { echo "[$(ts)] $*"; }
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# Kill only the sessions this script started (other B scripts may share the server).
B_SESSIONS=()
cleanup() {
    for s in "${B_SESSIONS[@]}"; do
        local p; p=$(t display -p -t "$s" '#{pane_pid}' 2>/dev/null)
        [ -n "$p" ] && kill -TERM "$p" 2>/dev/null
        t kill-session -t "$s" 2>/dev/null
    done
    t list-sessions >/dev/null 2>&1 || t kill-server 2>/dev/null
}
trap cleanup EXIT

# start <session> <agent: run|codex> <idle_secs> [args...]
start() {
    local s=$1 sub=$2 idle=$3; shift 3
    local q=""; for a in "$@"; do q+=" $(printf %q "$a")"; done
    B_SESSIONS+=("$s")
    t new-session -d -s "$s" -x ${W:-120} -y 32 -c "$WORK" \
        "env XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFG SLEEPMAXXING_IDLE_SECS=$idle SLEEPMAXXING_LOG=$LOGDIR/$s.log $BIN $sub$q; sleep 600"
}

wpid() { t display -p -t "$1" '#{pane_pid}'; }  # shell; the wrapper is its child
# The wrapper pid: the process under the pane shell that isn't the trailing
# `sleep 600`. Not matched by name: asleep (and after a wake) the wrapper
# re-execs as `claude <args>` / `codex <args>` with the same pid.
wrapper() {
    local sh; sh=$(wpid "$1")
    /bin/ps -axo pid=,ppid=,command= | awk -v p="$sh" '$2==p && $2!="" && $3!="sleep" {print $1; exit}'
}
screen() { t capture-pane -p -t "$1"; }
send() { t send-keys -t "$1" -l "$2"; sleep 1; t send-keys -t "$1" Enter; }

# st <session> <jq expr on that wrapper's status object>
st() {
    local w; w=$(wrapper "$1")
    smx status --json 2>/dev/null | jq -r --argjson p "${w:-0}" ".[] | select(.pid==\$p) | $2"
}
asleep() { [ "$(st "$1" .asleep)" = true ]; }

# wait_screen <session> <regex> <timeout_s>
wait_screen() {
    local end=$((SECONDS + $3))
    while [ $SECONDS -lt $end ]; do
        screen "$1" | /usr/bin/grep -Eq "$2" && return 0
        sleep 2
    done
    return 1
}
# wait_asleep <session> <timeout_s>: 0 once asleep
wait_asleep() {
    local end=$((SECONDS + $2))
    while [ $SECONDS -lt $end ]; do asleep "$1" && return 0; sleep 2; done
    return 1
}

# Sum RSS (KB) of a pid and all its descendants.
tree_rss() {
    /bin/ps -axo pid=,ppid=,rss= | awk -v r="$1" '
        {pp[$1]=$2; rs[$1]=$3}
        END {n=1; q[1]=r; t=0; for (i=1;i<=n;i++){t+=rs[q[i]]; for (p in pp) if (pp[p]==q[i]) q[++n]=p} print t}'
}

# Poll every 3 s for <secs>; record whether the session ever slept and log
# held_by. Returns 0 if it stayed awake the whole time.
stays_awake() {
    local s=$1 secs=$2 end=$((SECONDS + $2)) last=""
    while [ $SECONDS -lt $end ]; do
        if asleep "$s"; then say "$s went to sleep"; return 1; fi
        local h; h=$(st "$s" '.held_by // "-"')
        [ "$h" != "$last" ] && say "$s held_by: $h" && last=$h
        sleep 3
    done
    return 0
}

finish() {
    if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
    echo "RESULT: all checks passed"; exit 0
}

# trace_idle <session> <secs> <outdir>: every 2 s log the wrapper's idle clock
# (now - status.since) and keep a screen snapshot whenever the clock resets,
# so a reset can be traced to the screen region that changed.
trace_idle() {
    local s=$1 end=$((SECONDS + $2)) dir=$3 prev=0 n=0
    mkdir -p "$dir"
    while [ $SECONDS -lt $end ]; do
        local since a idle
        since=$(st "$s" .since); a=$(st "$s" .asleep)
        idle=$(python3 -c "import time;print(int(time.time()-${since:-0}))")
        echo "[$(ts)] idle=${idle}s asleep=$a held=$(st "$s" '.held_by // "-"')"
        [ "$a" = true ] && return 0
        t capture-pane -e -p -t "$s" > "$dir/cur.txt"
        if [ "$idle" -lt "$prev" ]; then
            n=$((n+1)); echo "  idle clock reset #$n; screen diff (ANSI kept):"
            diff "$dir/last.txt" "$dir/cur.txt" | cat -v | sed 's/^/    /' | head -20
        fi
        mv "$dir/cur.txt" "$dir/last.txt"
        prev=$idle; sleep 2
    done
}
