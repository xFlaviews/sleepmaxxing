#!/usr/bin/env bash
# Tester C: signals to the wrapper (SIGHUP, SIGTERM, SIGINT, SIGQUIT, tab
# close) while awake, asleep, waking and while the agent is being stopped
# for sleep. Each case checks: the wrapper exits, no claude / MCP process it
# started survives, the shell prompt comes back and the terminal is sane.
#
# Cost: one new Claude session (or none with SMX_C_SID=<existing session id>
# whose transcript lives under e2e-work/C); every case after is a --resume.
# Usage: C-signals.sh [case...]   cases: SIG:STATE, e.g. TERM:awake INT:asleep
set -u
cd "$(dirname "$0")" && source ./C-lib.sh
trap cleanup_all EXIT

CASES=("$@")
[ ${#CASES[@]} -eq 0 ] && CASES=(HUP:awake TERM:awake INT:awake QUIT:awake
  HUP:asleep TERM:asleep INT:asleep TERM:waking HUP:waking TERM:stopping
  KILLWIN:awake KILLWIN:asleep KILLWIN:waking
  KILL:asleep KILL:waking KILL:awake INT:waking QUIT:asleep TSTP:waking TSTP:awake
  TSTP:asleep TSTP:stopping TSTP5:awake)

# A session to resume in every case.
SID=${SMX_C_SID:-}
if [ -z "$SID" ]; then
  new_shell base
  W=$(start_wrapper base run --dangerously-skip-permissions)
  wait_prompt base 60 || fail "base session drew its prompt"
  T send-keys -t base "reply with just: ok"; sleep 1; T send-keys -t base Enter
  wait_sid "$W" 40
  sleep 12
  SID=$(st "$W" session_id)
  T send-keys -t base C-c; sleep 0.5; T send-keys -t base C-c
  wait_gone 20 "$W"
  T kill-session -t base
fi
note "session $SID"

n=0
for c in "${CASES[@]}"; do
  sig=${c%%:*} state=${c##*:}
  n=$((n + 1)); s="c$n"
  echo "== case $c"
  new_shell "$s"
  W=$(start_wrapper "$s" run --dangerously-skip-permissions --resume "$SID")
  wait_prompt "$s" 60 || { fail "$c: resumed session drew its prompt"; continue; }
  wait_sid "$W" 30
  case $state in
    asleep|waking|stopping)
      smx sleep "$W" >/dev/null &
      if [ "$state" = stopping ]; then sleep 0.4; else wait_asleep "$W" 30 || fail "$c: went to sleep"; fi
      ;;
  esac
  if [ "$state" = waking ]; then
    T send-keys -t "$s" "z"
    sleep 0.6
  fi
  before=$(descendants "$W" | tr '\n' ' ')
  note "wrapper $W, descendants before: ${before:-none}"
  case $sig in
    KILLWIN) T kill-window -t "$s" ;;
    TSTP|TSTP5)
      # Stop from outside, come back with fg (5 times for TSTP5), check it is
      # usable and repainted, then end it with TERM.
      rounds=1; [ "$sig" = TSTP5 ] && rounds=5; fails0=$FAILS
      alt0=$(T display -p -t "$s" '#{alternate_on}')
      for r in $(seq 1 $rounds); do
        kill -TSTP "$W"; sleep 2
        check "$c#$r: wrapper stopped" [ "$(/bin/ps -o stat= -p "$W" | cut -c1)" = T ]
        check "$c#$r: shell prompt while stopped" wait_shell "$s" 5
        check "$c#$r: modes off while stopped" [ "$(T display -p -t "$s" '#{mouse_any_flag}#{alternate_on}#{cursor_flag}')" = 001 ]
        T send-keys -t "$s" fg Enter; sleep 3
        check "$c#$r: tty raw again after fg" sh -c "stty -a -f \$(tmux -L smx-C display -p -t $s '#{pane_tty}') | grep -q -- '-icanon'"
      done
      case $state in
        stopping) wait_asleep "$W" 30; check "$c: asleep after fg" [ "$(st "$W" asleep)" = True ] ;;
        asleep) check "$c: still asleep after fg" [ "$(st "$W" asleep)" = True ] ;;
        *) wait_awake_child "$W" 30; sleep 2 ;;
      esac
      txt=$(screen "$s")
      if [ "$(st "$W" asleep)" = True ]; then
        check "$c: badge redrawn after fg" sh -c "echo \"\$1\" | grep -v '^ *\$' | tail -1 | grep -q '💤'" _ "$txt"
        check "$c: no shell text over the frozen frame" sh -c "! echo \"\$1\" | grep -q 'SLEEPMAXXING_LOG='" _ "$txt"
        T send-keys -t "$s" k; wait_awake_child "$W" 30; sleep 4
        check "$c: wakes with a key after fg" sh -c "tmux -L smx-C capture-pane -p -t $s | grep -q '❯[^a-zA-Z]*k'"
        T send-keys -t "$s" BSpace; sleep 1
      else
        check "$c: Claude repainted after fg (no shell text left)" sh -c "! echo \"\$1\" | grep -q 'SLEEPMAXXING_LOG='" _ "$txt"
        check "$c: prompt box drawn after fg" sh -c "echo \"\$1\" | grep -q '^─\{100,\}'" _ "$txt"
        # (waking: the stop came while the frozen frame was up, so alt0 says nothing about Claude)
        [ "$state" = awake ] && check "$c: alt screen as before the stop ($alt0)" [ "$(T display -p -t "$s" '#{alternate_on}')" = "$alt0" ]
        T send-keys -t "$s" j; sleep 2
        check "$c: keys reach Claude after fg" sh -c "tmux -L smx-C capture-pane -p -t $s | grep -q '❯.*j'"
        T send-keys -t "$s" BSpace; sleep 1
      fi
      [ "$FAILS" -gt "$fails0" ] && screen "$s" | /usr/bin/grep -v '^ *$' | tail -4 | sed 's/^/  screen: /'
      before=$(descendants "$W" | tr '\n' ' ')
      kill -TERM "$W" ;;
    *) kill -"$sig" "$W" ;;
  esac
  if wait_gone 25 "$W"; then pass "$c: wrapper exited"; else fail "$c: wrapper still running 25 s after SIG$sig"; fi
  # shellcheck disable=SC2086
  if wait_gone 20 $before; then pass "$c: no child left behind"; else
    fail "$c: children left behind: $(for p in $(alive_of $before); do /bin/ps -o pid=,ppid=,comm= -p "$p"; done | tr '\n' ';')"
  fi
  left=$(our_claudes | tr '\n' ' ')
  check "$c: no claude of ours running" [ -z "$left" ]
  [ -n "$left" ] && note "stray: $left" && kill -9 $left 2>/dev/null
  if [ "$sig" = KILL ]; then
    # Accepted (BRIEF2 item 8): kill -9 can't reset the terminal's modes.
    note "after kill -9 (modes may stay, accepted): $(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag} #{cursor_flag}')"
    T kill-session -t "$s" 2>/dev/null
  elif [ "$sig" != KILLWIN ]; then
    sleep 2
    txt=$(screen "$s")
    if [ "$state" = awake ] || [ "$sig" = TSTP5 ]; then
      if wait_shell "$s" 10; then pass "$c: shell prompt back"; else fail "$c: shell prompt back"; echo "$txt" | /usr/bin/grep -v "^ *$" | tail -6 | sed "s/^/  screen: /"; fi
    else
      # Changed on purpose in round 2: the frozen frame lives on the alternate
      # screen; leaving it gives the shell back its own (main) screen, cursor
      # where it was, instead of moving the cursor to the bottom row.
      check "$c: shell prompt shown" sh -c "echo \"\$1\" | grep -q 'SH\\$'" _ "$txt"
      check "$c: frozen frame / badge gone (shell screen restored)" sh -c "! echo \"\$1\" | grep -q -e '💤' -e 'waking…'" _ "$txt"
      [ "$FAILS" -gt 0 ] && echo "$txt" | /usr/bin/grep -v "^ *$" | tail -6 | sed "s/^/  screen: /"
    fi
    check "$c: alt screen off, mouse off, cursor visible" [ "$(T display -p -t "$s" '#{alternate_on} #{mouse_any_flag} #{mouse_standard_flag} #{cursor_flag}')" = "0 0 0 1" ]
    check_terminal_sane "$s" "$c"
    T kill-session -t "$s" 2>/dev/null
  fi
done
summary
