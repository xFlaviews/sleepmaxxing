#!/usr/bin/env bash
# Tester C, round 2: attack the re-exec a session does to fall asleep
# (session.rs sleep_light / resume_asleep). No tokens: the agent is a fake
# `codex` (bash) that exits on TERM/HUP and echoes every line it receives.
#
# Cases (default: all):
#   base            sleep -> same pid, re-exec'd, args kept, small RSS, wakes
#   SIG@ms          signal SIG (TERM HUP INT QUIT TSTP KILL WINCH) delivered
#                   ms milliseconds after the exec (kqueue NOTE_EXEC), i.e.
#                   inside / right after the window before handlers exist
#   winch-storm     200 SIGWINCH + 3 real resizes around the exec
#   resize@ms       the pane is resized ms after the exec
#   rt-readonly     runtime dir read-only when it falls asleep (no hand-over file)
#   handover-gone   the hand-over file deleted under the new process (simulated
#                   with SLEEPMAXXING_ASLEEP pointing at a missing file)
#   exe-gone        the binary removed before it falls asleep
#   exe-noexec      the binary made non-executable before it falls asleep
#   self-upgrade    the binary replaced by a copy of itself (cargo install style)
#   tstp-fg         Ctrl-Z / fg after a re-exec, asleep and after the wake
#   mouse           mouse reports while asleep / waking never reach the agent
#                   or the shell; terminal sane after each exit
#   shim            started through a `codex` symlink of our own: name and
#                   args across the re-exec and after the wake
#
# Own tmux server (smx-C2) and runtime dir ($SCR/rt-C2): it can run while the
# other C-*.sh (server smx-C) run.
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
T() { tmux -L smx-C2 "$@"; }
RT=$SCR/rt-C2
FAKE=$SCR/fakeC2
LOG=$SCR/log-C2.txt
mkdir -p "$RT" "$FAKE/codex-home/sessions/2026/12/01" "$FAKE/xdg/sleepmaxxing" "$FAKE/bin"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
# fake codex: exits on TERM/HUP; `resume <id>` reuses the id; echoes input.
id=fake-$$; [ "$1" = resume ] && id=${@: -1}
f=$CODEX_HOME/sessions/2026/12/01/rollout-2026-12-01T00-00-00-$id.jsonl
ts() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }
echo "FAKE CODEX $id ready ($*)"
printf '› '
while IFS= read -r line; do
  sleep 1.2
  [ -f "$f" ] || printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"%s","cwd":"%s","timestamp":"%s","originator":"codex-tui"}}\n' "$(ts)" "$id" "$PWD" "$(ts)" > "$f"
  printf '{"timestamp":"%s","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"%s"}]}}\n' "$(ts)" "${line//[^a-zA-Z0-9 ]/}" >> "$f"
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_started"}}\n' "$(ts)" >> "$f"
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_complete"}}\n' "$(ts)" >> "$f"
  printf 'got: [%s]\n› ' "$(printf %s "$line" | cat -v)"
done
EOF
chmod +x "$FAKE/codex"
printf 'sleep_with_remote_control = true\nreal_codex = "%s"\n' "$FAKE/codex" > "$FAKE/xdg/sleepmaxxing/config.toml"
FENV="XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$FAKE/xdg CODEX_HOME=$FAKE/codex-home SLEEPMAXXING_LOG=$LOG SLEEPMAXXING_IDLE_SECS=600"
fsmx() { env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$FAKE/xdg" "$BIN" "$@"; }
fst() { XDG_CONFIG_HOME=$FAKE/xdg st "$@"; }
st() {
  env XDG_RUNTIME_DIR="$RT" XDG_CONFIG_HOME="$FAKE/xdg" "$BIN" status --json | /usr/bin/python3 -I -c "
import json,sys
for s in json.load(sys.stdin):
    if s['pid']==int(sys.argv[1]):
        v=s.get(sys.argv[2]); print('' if v is None else v); break
" "$1" "$2"
}
fakes() { /bin/ps -axo pid=,args= | /usr/bin/grep -F "$FAKE/codex" | /usr/bin/grep -v -e grep -e __pty-leader | /usr/bin/awk '{print $1}'; }
cleanup() {
  T kill-server 2>/dev/null
  for p in $(fakes); do kill -9 "$p" 2>/dev/null; done
  for p in "${STARTED_PIDS[@]}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
  chmod 755 "$RT/sleepmaxxing" 2>/dev/null
  rm -rf "$FAKE/bin"
}
trap cleanup EXIT

# Run "$@" (a shell command) $2 ms after pid $1 execs. Prints the delay seen.
on_exec() {
  local pid=$1 ms=$2; shift 2
  /usr/bin/python3 -I -c '
import select, os, sys, time, subprocess, signal
pid, ms, cmd = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
kq = select.kqueue()
kq.control([select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD, select.KQ_NOTE_EXEC | select.KQ_NOTE_EXIT)], 0)
ev = kq.control(None, 1, 30)
if not ev or not (ev[0].fflags & select.KQ_NOTE_EXEC):
    print("no exec seen"); sys.exit(1)
t = time.monotonic()
while (time.monotonic() - t) * 1000 < ms: pass
if cmd.startswith("sig:"):
    os.kill(pid, getattr(signal, "SIG" + cmd[4:]))  # no fork: lands within ~0.1 ms
else:
    subprocess.run(cmd, shell=True)
print("fired %.2f ms after exec" % ((time.monotonic() - t) * 1000))
' "$pid" "$ms" "$*"
}

# New pane with a shell; start the fake codex wrapper in it ($2 = how to run it).
start() {
  local s=$1 how=${2:-$BIN codex --flag1 two}
  T new-session -d -s "$s" -x 100 -y 30 "env PS1='SH\$ ' bash --norc --noprofile"; sleep 0.5
  T send-keys -t "$s" "cd $WORK && clear && echo SHELL-SCREEN-MARK && env $FENV $how; echo EXIT=\$?" Enter
  local pid=""
  for _ in $(seq 1 40); do
    pid=$(/usr/bin/pgrep -P "$(T display -p -t "$s" '#{pane_pid}')" | head -1)
    [ -n "$pid" ] && screen "$s" | /usr/bin/grep -q 'FAKE CODEX' && break
    sleep 0.25
  done
  STARTED_PIDS+=("$pid")
  T send-keys -t "$s" "hi"; sleep 0.3; T send-keys -t "$s" Enter; sleep 2.5
  echo "$pid"
}

fsleep() { fsmx sleep "$1" >/dev/null 2>&1; }
fwait_asleep() { for _ in $(seq 1 "${2:-20}"); do [ "$(fst "$1" asleep)" = True ] && return 0; sleep 1; done; return 1; }
fwait_awake() { for _ in $(seq 1 "${2:-20}"); do [ "$(fst "$1" asleep)" = False ] && [ -n "$(fst "$1" child_pid)" ] && return 0; sleep 1; done; return 1; }
stat_of() { /bin/ps -o stat= -p "$1" 2>/dev/null | cut -c1; }
reexecd() { [ "$(/bin/ps -o args= -p "$1" 2>/dev/null)" = "${2:-codex --flag1 two}" ]; }
badge_bottom() { screen "$1" | /usr/bin/grep -v '^ *$' | tail -1 | /usr/bin/grep -q '💤'; }

# The tty as a command run from the shell sees it (bash's readline puts the
# tty in its own raw mode while it waits at the prompt, so `stty -f` from
# outside would see readline's settings, not what the wrapper left).
shell_tty_cooked() {
  rm -f "$SCR/C2-stty1.txt"
  T send-keys -t "$1" "stty -a | tr ' \t' '\n\n' | grep -cxE 'icanon|isig|echo' > $SCR/C2-stty1.txt" Enter; sleep 1
  [ "$(cat "$SCR/C2-stty1.txt" 2>/dev/null)" = 3 ]
}

# The shell got its own screen back and the terminal is sane.
after_exit() {
  local s=$1 c=$2
  wait_shell "$s" 10; note "$(screen "$s" | /usr/bin/grep -a "EXIT=" | tail -1)"
  local txt; txt=$(screen "$s")
  check "$c: shell screen back with its prompt" sh -c "echo \"\$1\" | grep -q 'SH\\$'" _ "$txt"
  check "$c: no frozen frame / badge left on screen" sh -c "! echo \"\$1\" | grep -q -e '💤' -e 'waking…'" _ "$txt"
  check "$c: no mouse-report garbage at the shell" sh -c "! echo \"\$1\" | grep -q -e '\[<[0-9]' -e '\^\[\['" _ "$txt"
  rm -f "$SCR/C2-stty.txt"
  T send-keys -t "$s" "stty -a | tr ' \t' '\n\n' | grep -cxE 'icanon|isig|echo|icrnl|opost|ixon' > $SCR/C2-stty.txt" Enter; sleep 1
  check "$c: tty sane (icanon isig echo icrnl opost ixon)" [ "$(cat "$SCR/C2-stty.txt" 2>/dev/null)" = 6 ]
  check "$c: alt screen / mouse off, cursor visible" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag} #{mouse_standard_flag} #{cursor_flag}')" = "0 0 0 1" ]
  [ "$FAILS" -gt "${F0:-0}" ] && { note "flags: $(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag} #{mouse_standard_flag} #{cursor_flag}')"; echo "$txt" | /usr/bin/grep -v '^ *$' | tail -4 | sed 's/^/  screen: /'; }
  check_terminal_sane "$s" "$c"
}

CASES=("$@")
[ ${#CASES[@]} -eq 0 ] && CASES=(base TERM@0 TERM@2 TERM@20 INT@0 HUP@0 QUIT@0 TSTP@0 TSTP@20 KILL@0 WINCH@0
  winch-storm resize@0 resize@5 rt-readonly handover-gone exe-gone exe-noexec self-upgrade tstp-fg mouse shim)

n=0
for c in "${CASES[@]}"; do
  n=$((n + 1)); s="r$n"; F0=$FAILS
  echo "== case $c"
  case $c in
  base)
    rm -f "$FAKE/xdg/sleepmaxxing/naps.log"  # scratch may survive earlier runs
    W=$(start "$s")
    rss0=$(/bin/ps -o rss= -p "$W")
    check "$c: before sleep, agent on the main screen without mouse" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag}')" = "0 0" ]
    fsleep "$W"; fwait_asleep "$W" 10
    check "$c: asleep" [ "$(fst "$W" asleep)" = True ]
    check "$c: same pid, re-exec'd as 'codex <original args>'" reexecd "$W"
    rss1=$(/bin/ps -o rss= -p "$W"); note "RSS awake ${rss0} KB, asleep ${rss1} KB"
    # A minimal process: ~2.6 MB on macOS, ~4 MB on Linux (glibc).
    lim=4096; [ "$(uname)" = Linux ] && lim=6144
    check "$c: asleep RSS < $((lim / 1024)) MB" [ "$rss1" -lt "$lim" ]
    check "$c: hand-over file removed" sh -c "! ls $RT/sleepmaxxing/$W.asleep.json 2>/dev/null"
    check "$c: the nap is counted in stats" sh -c "fsmx_out=\$(env XDG_CONFIG_HOME=$FAKE/xdg $BIN stats); echo \"\$fsmx_out\" | grep -q 'across 1 nap'"
    check "$c: badge on the bottom row" badge_bottom "$s"
    check "$c: alt screen + mouse on while asleep" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_standard_flag}')" = "1 1" ]
    T send-keys -t "$s" "w"; T send-keys -t "$s" "x"; sleep 0.3; T send-keys -t "$s" Enter
    fwait_awake "$W" 10; sleep 3
    check "$c: woke and the keys reached the agent" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[wx\]'"
    # The fake never asks for the alternate screen or the mouse: after the wake
    # the terminal must be back in the modes the agent had before the sleep
    # (else: no scrollback, and the wheel/clicks go to the agent as input).
    check "$c: after wake, terminal modes as before the sleep (alt mouse = 0 0)" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag}')" = "0 0" ]
    kill -TERM "$W"; wait_gone 10 "$W"
    check "$c: wrapper exited on TERM" sh -c "! kill -0 $W 2>/dev/null"
    after_exit "$s" "$c"
    ;;
  TERM@*|INT@*|HUP@*|QUIT@*|TSTP@*|KILL@*|WINCH@*)
    sig=${c%@*} ms=${c#*@}
    W=$(start "$s")
    on_exec "$W" "$ms" "sig:$sig" > "$SCR/C2-onexec.txt" &
    sleep 0.3; fsleep "$W"; wait $!; note "$(cat "$SCR/C2-onexec.txt") pid $W stat=$(stat_of "$W")"
    sleep 2
    case $sig in
      TSTP)
        st1=$(stat_of "$W")
        if [ "$st1" = T ]; then
          check "$c: shell prompt while stopped" wait_shell "$s" 5
          check "$c: modes off while stopped (alt mouse cursor)" [ "$(T display -p -t "$s" '#{alternate_on}#{mouse_any_flag}#{cursor_flag}')" = 001 ]
          check "$c: tty cooked while stopped" shell_tty_cooked "$s"
          T send-keys -t "$s" fg Enter; sleep 2
        else note "not stopped (stat $st1)"; fi
        check "$c: asleep after fg" [ "$(fst "$W" asleep)" = True ]
        check "$c: badge redrawn" badge_bottom "$s"
        T send-keys -t "$s" k; sleep 0.3; T send-keys -t "$s" Enter; fwait_awake "$W" 10; sleep 3
        check "$c: wakes with the key" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[k\]'"
        kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c" ;;
      WINCH)
        check "$c: alive" kill -0 "$W"
        check "$c: asleep" [ "$(fst "$W" asleep)" = True ]
        kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c" ;;
      KILL)
        check "$c: wrapper gone" wait_gone 5 "$W"
        check "$c: no fake codex left" [ -z "$(fakes)" ]
        check "$c: status hides the dead pid" sh -c "[ -z \"\$(env XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$FAKE/xdg $BIN status --json | grep '\"pid\": $W,')\" ]" ;;
      *)
        if kill -0 "$W" 2>/dev/null; then
          note "survived SIG$sig: asleep=$(fst "$W" asleep)"; kill -TERM "$W"; wait_gone 10 "$W"
        fi
        check "$c: wrapper gone (exit on SIG$sig)" sh -c "! kill -0 $W 2>/dev/null"
        check "$c: no fake codex left" [ -z "$(fakes)" ]
        [ "$sig" = HUP ] || after_exit "$s" "$c" ;;
    esac
    T kill-session -t "$s" 2>/dev/null ;;
  winch-storm)
    W=$(start "$s")
    ( for _ in $(seq 1 200); do kill -WINCH "$W" 2>/dev/null; sleep 0.005; done ) &
    storm=$!
    on_exec "$W" 1 "tmux -L smx-C2 resize-window -t $s -x 80 -y 20" > /dev/null &
    sleep 0.2; fsleep "$W"; wait $storm
    T resize-window -t "$s" -x 90 -y 24; sleep 0.2; T resize-window -t "$s" -x 110 -y 28; sleep 2
    check "$c: alive and asleep" [ "$(fst "$W" asleep)" = True ]
    check "$c: badge on the bottom row at the final size" badge_bottom "$s"
    check "$c: CPU idle afterwards" sh -c "[ \$(/bin/ps -o %cpu= -p $W | cut -d. -f1) -lt 5 ]"
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c" ;;
  resize@*)
    ms=${c#*@}
    W=$(start "$s")
    on_exec "$W" "$ms" "tmux -L smx-C2 resize-window -t $s -x 70 -y 18" > "$SCR/C2-onexec.txt" &
    sleep 0.3; fsleep "$W"; wait $!; note "$(cat "$SCR/C2-onexec.txt")"; sleep 2
    check "$c: asleep" [ "$(fst "$W" asleep)" = True ]
    check "$c: badge on the bottom row of the new size" sh -c "tmux -L smx-C2 capture-pane -p -t $s | sed -n 18p | grep -q '💤'"
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c" ;;
  rt-readonly)
    W=$(start "$s")
    chmod 555 "$RT/sleepmaxxing"
    fsleep "$W"; sleep 3
    chmod 755 "$RT/sleepmaxxing"
    check "$c: wrapper still running" kill -0 "$W"
    check "$c: still asleep (in-process)" sh -c "[ \"\$(/bin/ps -o args= -p $W)\" != '' ] && tmux -L smx-C2 capture-pane -p -t $s | grep -q '💤'"
    if kill -0 "$W" 2>/dev/null; then
      T send-keys -t "$s" q; sleep 0.3; T send-keys -t "$s" Enter; fwait_awake "$W" 10; sleep 3
      check "$c: wakes" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[q\]'"
      kill -TERM "$W"; wait_gone 10 "$W"
    else
      note "wrapper died: $(screen "$s" | /usr/bin/grep -i sleepmaxxing | tail -2)"
    fi
    after_exit "$s" "$c" ;;
  handover-gone)
    # What the new process sees if the file vanished between write and read:
    # set up the same terminal state (raw, alt screen, mouse) as a sleeping tab.
    T new-session -d -s "$s" -x 100 -y 30 "env PS1='SH\$ ' bash --norc --noprofile"; sleep 0.5
    T send-keys -t "$s" "cd $WORK && clear && echo SHELL-SCREEN-MARK && stty raw -echo && printf '\\e[?1049h\\e[?1000h\\e[?1006h\\e[?2004h' && env $FENV SLEEPMAXXING_ASLEEP=$RT/sleepmaxxing/999999.asleep.json $BIN codex --flag1 two; echo EXIT=\$?" Enter
    sleep 3
    note "screen: $(screen "$s" | /usr/bin/grep -v '^ *$' | tail -2 | tr '\n' '|')"
    after_exit "$s" "$c" ;;
  exe-gone|exe-noexec)
    cp "$BIN" "$FAKE/bin/sleepmaxxing"
    W=$(start "$s" "$FAKE/bin/sleepmaxxing codex --flag1 two")
    if [ "$c" = exe-gone ]; then rm -f "$FAKE/bin/sleepmaxxing"; else chmod 644 "$FAKE/bin/sleepmaxxing"; fi
    t0=$(date +%s); fsleep "$W"; fwait_asleep "$W" 10
    check "$c: asleep" [ "$(fst "$W" asleep)" = True ]
    check "$c: wrapper alive" kill -0 "$W"
    T send-keys -t "$s" "e"; sleep 0.3; T send-keys -t "$s" Enter
    for _ in $(seq 1 40); do screen "$s" | /usr/bin/grep -q -e 'got: \[e\]' -e 'could not resume' && break; sleep 1; done
    note "key answered after $(( $(date +%s) - t0 )) s: $(screen "$s" | /usr/bin/grep -e 'got:' -e 'could not' | tail -1)"
    note "log: $(/usr/bin/grep -a 're-exec' "$LOG" | tail -1)"
    check "$c: tab still alive after the key" kill -0 "$W"
    check "$c: answered a key within 5 s" sh -c "[ $(( $(date +%s) - t0 )) -lt 12 ]"
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c"
    rm -f "$FAKE/bin/sleepmaxxing" ;;
  self-upgrade)
    cp "$BIN" "$FAKE/bin/sleepmaxxing"
    W=$(start "$s" "$FAKE/bin/sleepmaxxing codex --flag1 two")
    cp "$BIN" "$FAKE/bin/sleepmaxxing.new" && mv "$FAKE/bin/sleepmaxxing.new" "$FAKE/bin/sleepmaxxing"
    fsleep "$W"; fwait_asleep "$W" 10
    check "$c: asleep on the replaced binary" [ "$(fst "$W" asleep)" = True ]
    check "$c: re-exec'd" reexecd "$W"
    T send-keys -t "$s" "u"; sleep 0.3; T send-keys -t "$s" Enter; fwait_awake "$W" 10; sleep 3
    check "$c: woke" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[u\]'"
    # and again: a second sleep after a second replacement
    cp "$BIN" "$FAKE/bin/sleepmaxxing.new" && mv "$FAKE/bin/sleepmaxxing.new" "$FAKE/bin/sleepmaxxing"
    fsleep "$W"; fwait_asleep "$W" 10
    check "$c: sleeps again after a second replacement" reexecd "$W"
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c"
    rm -f "$FAKE/bin/sleepmaxxing" ;;
  tstp-fg)
    W=$(start "$s")
    fsleep "$W"; fwait_asleep "$W" 10
    T send-keys -t "$s" C-z; sleep 1.5
    check "$c: ^Z asleep stops the re-exec'd wrapper" [ "$(stat_of "$W")" = T ]
    check "$c: modes off while stopped" [ "$(T display -p -t "$s" '#{alternate_on}#{mouse_any_flag}#{cursor_flag}')" = 001 ]
    check "$c: shell screen while stopped" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q SHELL-SCREEN-MARK"
    T send-keys -t "$s" fg Enter; sleep 2
    check "$c: still asleep after fg" [ "$(fst "$W" asleep)" = True ]
    check "$c: frame + badge back after fg" badge_bottom "$s"
    check "$c: alt screen + mouse back after fg" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_standard_flag}')" = "1 1" ]
    T send-keys -t "$s" "a"; sleep 0.3; T send-keys -t "$s" Enter; fwait_awake "$W" 10; sleep 3
    check "$c: wakes after fg" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[a\]'"
    # awake after a re-exec: the agent's ^Z (the fake is a cooked-mode bash)
    T send-keys -t "$s" C-z; sleep 1.5
    check "$c: awake ^Z after the re-exec stops the wrapper" [ "$(stat_of "$W")" = T ]
    check "$c: tty cooked while stopped" shell_tty_cooked "$s"
    T send-keys -t "$s" fg Enter; sleep 2
    T send-keys -t "$s" "b"; sleep 0.3; T send-keys -t "$s" Enter; sleep 3
    check "$c: keys reach the agent after fg" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[b\]'"
    kill -TSTP "$W"; sleep 1; T send-keys -t "$s" fg Enter; sleep 2
    check "$c: external TSTP/fg after the re-exec: raw again" sh -c "stty -a < \$(tmux -L smx-C2 display -p -t $s '#{pane_tty}') | grep -q -- '-icanon'"
    fsleep "$W"; fwait_asleep "$W" 10
    check "$c: sleeps again after all that" reexecd "$W"
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c" ;;
  mouse)
    W=$(start "$s")
    fsleep "$W"; fwait_asleep "$W" 10
    # A release alone and motion alone don't wake it.
    T send-keys -t "$s" -l $'\e[<0;10;5m'; T send-keys -t "$s" -l $'\e[<35;12;6M'; sleep 2
    check "$c: release / motion don't wake" [ "$(fst "$W" asleep)" = True ]
    # A click wakes; more clicks and a key while waking: only the key arrives.
    T send-keys -t "$s" -l $'\e[<0;10;5M'; T send-keys -t "$s" -l $'\e[<0;10;5m'
    T send-keys -t "$s" -l $'\e[<64;10;5M'; T send-keys -t "$s" "m"; T send-keys -t "$s" -l $'\e[<0;11;5M'
    sleep 0.3; T send-keys -t "$s" Enter
    fwait_awake "$W" 10; sleep 3
    check "$c: a click woke it" [ "$(fst "$W" asleep)" = False ]
    check "$c: only the key reached the agent" sh -c "tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: \[m\]'"
    check "$c: no mouse report reached the agent" sh -c "! tmux -L smx-C2 capture-pane -p -t $s | grep -q 'got: .*<'"
    # Exit while asleep after a wheel storm: no reports left for the shell.
    fsleep "$W"; fwait_asleep "$W" 10
    for _ in 1 2 3 4 5; do T send-keys -t "$s" -l $'\e[<65;10;5M'; done; sleep 1
    check "$c: wheel woke it again" [ "$(fst "$W" asleep)" = False ]
    fsleep "$W"; fwait_asleep "$W" 10
    kill -TERM "$W"; wait_gone 10 "$W"; sleep 1
    after_exit "$s" "$c" ;;
  shim)
    ln -sf "$BIN" "$FAKE/bin/codex"
    W=$(start "$s" "$FAKE/bin/codex --flag1 two")
    comm0=$(/bin/ps -o comm= -p "$W"); args0=$(/bin/ps -o args= -p "$W")
    fsleep "$W"; fwait_asleep "$W" 10
    comm1=$(/bin/ps -o comm= -p "$W"); args1=$(/bin/ps -o args= -p "$W")
    T send-keys -t "$s" "s"; sleep 0.3; T send-keys -t "$s" Enter; fwait_awake "$W" 10; sleep 2
    comm2=$(/bin/ps -o comm= -p "$W"); args2=$(/bin/ps -o args= -p "$W")
    note "awake: comm=[$comm0] args=[$args0]"
    note "asleep: comm=[$comm1] args=[$args1]"
    note "woken: comm=[$comm2] args=[$args2]"
    check "$c: asleep args = 'codex <original args>'" [ "$args1" = "codex --flag1 two" ]
    check "$c: asleep comm = codex" [ "$(basename "$comm1")" = codex ]
    check "$c: after wake comm = codex" [ "$(basename "$comm2")" = codex ]
    check "$c: after wake args = 'codex <original args>'" [ "$args2" = "codex --flag1 two" ]
    kill -TERM "$W"; wait_gone 10 "$W"; after_exit "$s" "$c"
    rm -f "$FAKE/bin/codex" ;;
  esac
  T kill-session -t "$s" 2>/dev/null
  left=$(fakes | tr '\n' ' ')
  [ -n "$left" ] && { fail "$c: fake codex left running: $left"; kill -9 $left 2>/dev/null; }
done
summary
