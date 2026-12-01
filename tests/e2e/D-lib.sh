# shellcheck shell=bash
# Shared helpers for tester D's stress / leak scripts. Source it; do not run it.
#
# Isolation (see the adversarial brief): own tmux server, own runtime and
# config dirs per script, own working dir. Never touches the user's tmux,
# config or sessions.
#
# Env a script may override:
#   SMX_BIN      wrapper binary          (default: the frozen copy)
#   SMX_SCR      scratch root            (default: $TMPDIR/smx-e2e)
#   SMX_WORKDIR  trusted folder for agents (default: e2e-work/D)
#   SMX_TMUX     tmux socket             (default: smx-D-<slug>)

SMX_SCR="${SMX_SCR:-${TMPDIR:-/tmp}/smx-e2e}"
BIN="${SMX_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/target/release/sleepmaxxing}"
WORKDIR="${SMX_WORKDIR:-${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/D}"
PS=/bin/ps
GREP=/usr/bin/grep
[ -x "$GREP" ] || GREP=/bin/grep

FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
note() { echo "      $*"; }
die() { echo "FAIL  $*" >&2; exit 2; }

# d_setup <slug>: per-script runtime/config dirs and tmux socket.
d_setup() {
  SLUG=$1
  RT="$SMX_SCR/rt-D/$SLUG"
  CFG="$SMX_SCR/cfg-D/$SLUG"
  TS="${SMX_TMUX:-smx-D-$SLUG}"
  tmux -L "$TS" ls >/dev/null 2>&1 && die "tmux server $TS is already running: another run of this script?"
  rm -rf "$RT"
  mkdir -p "$RT" "$CFG/sleepmaxxing" "$WORKDIR"
  export XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFG"
  # The env threshold would override the config file; the scripts steer the
  # threshold through the config, which the wrapper rereads every tick.
  unset SLEEPMAXXING_IDLE_SECS
  set_idle_minutes 600
  RTDIR="$RT/sleepmaxxing"
  [ -x "$BIN" ] || die "no wrapper binary at $BIN"
  command -v tmux >/dev/null || die "tmux not found"
  command -v jq >/dev/null || die "jq not found"
  WRAPPERS=""
  SEEN_PIDS=""
  # A signal must end the script: a trap that only cleans up lets bash carry
  # on, and a zombie run would then drive the next run's tmux server.
  trap d_cleanup EXIT
  trap 'exit 130' INT TERM HUP
}

set_idle_minutes() {
  printf 'sleep_with_remote_control = true\nidle_minutes = %s\n' "$1" > "$CFG/sleepmaxxing/config.toml"
}

T() { tmux -L "$TS" "$@"; }

d_cleanup() {
  T kill-server 2>/dev/null || true
  sleep 1
  # Every process this script started carries our private XDG_RUNTIME_DIR in
  # its environment (wrappers, leaders, agents, MCP servers), including ones
  # orphaned by a wrapper that died. Snapshots taken in $(...) subshells never
  # reach this shell, so look them up here instead.
  local pids p
  pids="$(mine)"
  [ -n "$pids" ] && kill $pids 2>/dev/null
  sleep 2
  pids="$(mine)"
  [ -n "$pids" ] && kill -9 $pids 2>/dev/null
  return 0
}
mine() {
  "$PS" -axwwE -o pid=,command= 2>/dev/null | LC_ALL=C "$GREP" -a "XDG_RUNTIME_DIR=$RT " \
    | awk -v me=$$ '$1 != me { print $1 }' | while read -r p; do
      [ "$p" = "$BASHPID" ] && continue
      c="$("$PS" -o command= -p "$p" 2>/dev/null)"
      case "$c" in *D-*.sh*|*grep*|"") ;; *) echo "$p" ;; esac
    done | tr '\n' ' '
}

now() { perl -MTime::HiRes=time -e 'printf "%.2f\n", time'; }

wait_for() {
  local limit=$1; shift
  local end=$(( $(date +%s) + limit ))
  until "$@"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 0.5
  done
}

# "name:" so tmux reads the target as a session, never a window name.
pane() { T capture-pane -p -t "$1:" 2>/dev/null || true; }
pane_has() { local s; s="$(pane "$1")"; LC_ALL=C "$GREP" -Eq "$2" <<<"$s"; }

tree_pids() {
  "$PS" -axo pid=,ppid= | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END { q[1] = root; n = 1; i = 1
          while (i <= n) { p = q[i++]; print p; m = split(kids[p], c, " ")
                           for (j = 1; j <= m; j++) q[++n] = c[j] } }'
}
# "<rss_kb> <nprocs>" for the tree under $1.
tree_rss() {
  local pids; pids="$(tree_pids "$1" | tr '\n' ' ')"
  "$PS" -axo pid=,rss= | awk -v pids="$pids" '
    BEGIN { split(pids, a, " "); for (i in a) want[a[i]] = 1 }
    ($1 in want) { kb += $2; n++ } END { printf "%d %d\n", kb, n }'
}
rss_of() { "$PS" -o rss= -p "$1" 2>/dev/null | tr -d ' '; }
mb() { awk -v kb="$1" 'BEGIN { printf "%.1f", kb / 1024 }'; }

# "pid:comm" for every descendant of $1 except itself; remembered for cleanup.
snapshot_tree() {
  local p c out=""
  for p in $(tree_pids "$1"); do
    [ "$p" = "$1" ] && continue
    c="$("$PS" -o comm= -p "$p" 2>/dev/null | awk -F/ '{print $NF}' | tr -d ' ')"
    # Gone already (a transient hook run): an empty name would match any dead pid later.
    [ -n "$c" ] && out="$out $p:$c"
  done
  SEEN_PIDS="$SEEN_PIDS$out"
  echo "$out"
}
# Of a snapshot, the entries still alive with the same command (pid reuse guard).
still_alive() {
  local e p c
  for e in $1; do
    p=${e%%:*}; c=${e#*:}
    [ "$("$PS" -o comm= -p "$p" 2>/dev/null | awk -F/ '{print $NF}' | tr -d ' ')" = "$c" ] && \
      echo "$p:$c(ppid $("$PS" -o ppid= -p "$p" | tr -d ' '))"
  done
}
# Every process other than the wrapper that carries SLEEPMAXXING_PID=<wrapper>
# in its environment: claude, the leader and whatever they started, even if
# it double-forked out of the tree.
env_pids() {
  "$PS" -axwwE -o pid=,command= 2>/dev/null | LC_ALL=C "$GREP" -a "SLEEPMAXXING_PID=$1\b" \
    | awk -v w="$1" '$1 != w { print $1 }' | while read -r p; do
      # skip the transient `sleepmaxxing hook` runs and this grep
      c="$("$PS" -o command= -p "$p" 2>/dev/null)"
      case "$c" in *" hook "*|*" hook"|*grep*|"") ;; *) echo "$p" ;; esac
    done
}
zombies_under() {
  local pids; pids="$(tree_pids "$1" | tr '\n' ' ')"
  "$PS" -axo pid=,ppid=,stat= | awk -v pids="$pids" '
    BEGIN { split(pids, a, " "); for (i in a) want[a[i]] = 1 }
    ($2 in want) && $3 ~ /^Z/ { n++ } END { print n + 0 }'
}
fd_count() { lsof -p "$1" 2>/dev/null | awk 'NR > 1' | wc -l | tr -d ' '; }
# Cumulative CPU seconds of one process.
cpu_secs() {
  "$PS" -o time= -p "$1" 2>/dev/null | awk '{
    n = split($1, a, ":"); s = 0; for (i = 1; i <= n; i++) s = s * 60 + a[i]; printf "%.2f\n", s }'
}
# cpu_pct <pid> <seconds>: average CPU% of the process over the window.
cpu_pct() {
  local a b; a=$(cpu_secs "$1"); sleep "$2"; b=$(cpu_secs "$1")
  awk -v a="$a" -v b="$b" -v t="$2" 'BEGIN { printf "%.2f\n", (b - a) * 100 / t }'
}
rt_files() { ls -1 "$RTDIR" 2>/dev/null | wc -l | tr -d ' '; }
# Sleep hand-over files (<pid>.asleep.json): the fresh process deletes its own
# on start, so any left over is a leak (or a re-exec that never came up).
asleep_files() { ls -1 "$RTDIR" 2>/dev/null | LC_ALL=C "$GREP" -c 'asleep\.json$' | tr -d ' '; }
# The command line ps shows for a pid ("claude <args>" once re-executed).
cmd_of() { "$PS" -o command= -p "$1" 2>/dev/null; }

st_json() { "$BIN" status --json 2>/dev/null | jq -c --argjson pid "$1" '.[] | select(.pid == $pid)'; }
# Not `// ""`: jq's alternative operator also replaces `false`.
st_field() { st_json "$1" | jq -r ".$2 | if . == null then \"\" else tostring end"; }
is_asleep() { [ "$(st_field "$1" asleep)" = true ]; }
is_awake() { [ "$(st_field "$1" asleep)" = false ]; }

# start_agent <tmux session> <agent cmd...>: prints the wrapper pid.
start_agent() {
  local s=$1; shift
  if T has-session 2>/dev/null; then
    T new-session -d -s "$s" -x 120 -y 32 -c "$WORKDIR" "$*"
  else
    T new-session -d -s "$s" -x 120 -y 32 -c "$WORKDIR" "$*"
  fi
  local pp; pp="$(T display-message -p -t "$s:" '#{pane_pid}')"
  local w="" i
  for i in $(seq 1 60); do
    for p in $(tree_pids "$pp"); do
      [ -f "$RTDIR/$p.json" ] && { w=$p; break; }
    done
    [ -n "$w" ] && break
    sleep 0.5
  done
  [ -n "$w" ] || return 1
  WRAPPERS="$WRAPPERS $w"
  echo "$w"
}

# type_prompt <tmux session> <text> <claude|codex>: types until the text shows
# in the prompt (Claude drops keys while starting), then Enter on its own.
type_prompt() {
  local s=$1 text=$2 agent=${3:-claude} i
  for i in $(seq 1 30); do
    T send-keys -t "$s:" C-u
    T send-keys -t "$s:" -l "$text"
    sleep 1.5
    pane_has "$s" "$text" && break
  done
  sleep 1
  T send-keys -t "$s:" Enter
}
claude_answered() { pane_has "$1" '(⏺|●) *[Oo][Kk]'; }
codex_answered() { pane_has "$1" '^• *[Oo][Kk]'; }
claude_ready() { pane_has "$1" '❯'; }
not_waking() { ! pane_has "$1" 'waking|any key wakes'; }
