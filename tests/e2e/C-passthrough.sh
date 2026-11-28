#!/usr/bin/env bash
# Tester C: invocations that must NOT be wrapped behave exactly like the real
# binary: same stdout, same exit code, and no PTY leader / wrapper process.
# TTY cases run under `script` so stdin and stdout are a terminal.
# Cost: two `claude -p` calls and one `codex exec` (set SMX_C_CHEAP=1 to skip them).
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap 'rm -f "$OUTF"' EXIT
cd "$WORK"

REAL_CLAUDE=$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null || command -v claude)
REAL_CODEX=$(command -v codex)
E=(env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$CFG")

# Run "$@" and watch for a PTY leader of ours while it runs; prints
# "<exit>|<wrapped 0/1>" and leaves stdout in $OUTF.
OUTF=$SCR/C-pass.out
watch_run() {
  "$@" > "$OUTF" 2>&1 &
  local pid=$! wrapped=0
  while kill -0 $pid 2>/dev/null; do
    for d in $(descendants $pid); do
      /bin/ps -o args= -p "$d" 2>/dev/null | /usr/bin/grep -q -- "__pty-leader" && wrapped=1
    done
    sleep 0.1
  done
  wait $pid; echo "$?|$wrapped"
}
# Strip the CR/LF noise `script` adds.
clean() { tr -d '\r\b' < "$OUTF" | sed 's/^\^D//'; }

same() { # name, real-cmd..., ---, wrapped-cmd...
  local name=$1; shift
  local real=() wrapd=() a; local seen=0
  for a in "$@"; do if [ "$a" = --- ]; then seen=1; elif [ $seen = 0 ]; then real+=("$a"); else wrapd+=("$a"); fi; done
  local r w ro wo
  r=$(watch_run "${real[@]}"); ro=$(clean)
  w=$(watch_run "${wrapd[@]}"); wo=$(clean)
  check "$name: not wrapped" [ "${w#*|}" = 0 ]
  check "$name: exit code ${r%|*} == ${w%|*}" [ "${r%|*}" = "${w%|*}" ]
  check "$name: same output" [ "$ro" = "$wo" ]
  [ "$ro" != "$wo" ] && { note "real:    $(echo "$ro" | head -3)"; note "wrapper: $(echo "$wo" | head -3)"; }
}

same "claude --version (no tty)" "$REAL_CLAUDE" --version --- "${E[@]}" "$BIN" run --version
same "claude --version (tty)" script -q /dev/null "$REAL_CLAUDE" --version --- script -q /dev/null "${E[@]}" "$BIN" run --version
same "claude -v (tty)" script -q /dev/null "$REAL_CLAUDE" -v --- script -q /dev/null "${E[@]}" "$BIN" run -v
same "claude --help (tty)" script -q /dev/null "$REAL_CLAUDE" --help --- script -q /dev/null "${E[@]}" "$BIN" run --help
same "claude bad flag (no tty)" "$REAL_CLAUDE" --no-such-flag-xyz --- "${E[@]}" "$BIN" run --no-such-flag-xyz
same "codex --version (tty)" script -q /dev/null "$REAL_CODEX" --version --- script -q /dev/null "${E[@]}" "$BIN" codex --version
same "codex exec --help (tty)" script -q /dev/null "$REAL_CODEX" exec --help --- script -q /dev/null "${E[@]}" "$BIN" codex exec --help
# stdin not a TTY: claude reads the prompt from the pipe in print mode.
same "echo | claude -p --version" sh -c "echo hi | '$REAL_CLAUDE' -p --version" --- sh -c "echo hi | ${E[*]} '$BIN' run -p --version"
# stdin not a TTY, no -p: real codex refuses or reads stdin; the shim must do the same thing.
same "echo | codex (stdin not a tty)" sh -c "echo hi | '$REAL_CODEX' --no-alt-screen 2>&1 | head -3" --- sh -c "echo hi | ${E[*]} '$BIN' codex --no-alt-screen 2>&1 | head -3"

if [ -z "${SMX_C_CHEAP:-}" ]; then
  r=$(watch_run script -q /dev/null "${E[@]}" "$BIN" run -p "reply with just: ok"); o=$(clean)
  check "claude -p under a TTY: not wrapped" [ "${r#*|}" = 0 ]
  check "claude -p under a TTY: exit 0 and says ok" sh -c '[ "$1" = 0 ] && echo "$2" | grep -qi ok' _ "${r%|*}" "$o"
  r=$(watch_run sh -c "echo 'reply with just: ok' | ${E[*]} '$BIN' run -p"); o=$(clean)
  check "echo prompt | claude -p: not wrapped, exit 0, says ok" sh -c '[ "$1" = "0|0" ] && echo "$2" | grep -qi ok' _ "$r" "$o"
  note "piped -p output: $(echo "$o" | head -2)"
  r=$(watch_run script -q /dev/null "${E[@]}" "$BIN" codex exec --skip-git-repo-check "reply with just: ok"); o=$(clean)
  check "codex exec under a TTY: not wrapped" [ "${r#*|}" = 0 ]
  check "codex exec under a TTY: exit 0 and says ok" sh -c '[ "$1" = 0 ] && echo "$2" | tail -5 | grep -qi ok' _ "${r%|*}" "$o"
fi
summary
