#!/usr/bin/env bash
# B regression round 2 (Claude): a session whose cwd is $HOME never sleeps
# (Claude would ask to trust the home folder again on every wake), with the
# reason in status. Variants that must still count as home:
#   real      cwd = $HOME
#   homelink  HOME is a symlink to the real home, cwd = the real home
#   cwdlink   cwd reached through a symlink to $HOME
#   slash     HOME has a trailing slash
# and a forced `sleepmaxxing sleep` must be refused with the same reason.
# PROMPT=1 also accepts the trust dialog in the real case, runs a turn, and
# checks it still never sleeps. A subfolder of $HOME sleeping normally is
# covered by every other B script (the work dir lives under $HOME).
set -u
WORK=${SMX_E2E_WORKDIR:-$HOME/smx-e2e-work}/B/home
. "$(dirname "$0")/B-lib.sh"
IDLE=${IDLE:-10}
REALHOME=$(cd "$HOME" && pwd -P)
ln -sfn "$REALHOME" "$WORK/homelink"
CASES=${CASES:-real homelink cwdlink slash}

for c in $CASES; do
    S=b-home-$c; dir=$REALHOME; envx=""
    case $c in
    homelink) envx="HOME=$WORK/homelink";;
    cwdlink)  dir=$WORK/homelink;;
    slash)    envx="HOME=$REALHOME/";;
    esac
    B_SESSIONS+=("$S")
    t new-session -d -s "$S" -x 120 -y 32 -c "$dir" \
        "env $envx XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFG SLEEPMAXXING_IDLE_SECS=$IDLE SLEEPMAXXING_LOG=$LOGDIR/$S.log $BIN run; sleep 600"
    wait_screen "$S" 'trust|❯' 40 || say "$c: nothing drawn"
    if [ "$c" = real ] && [ "${PROMPT:-0}" = 1 ]; then
        screen "$S" | /usr/bin/grep -qi 'trust' && { t send-keys -t "$S" Enter; sleep 6; }
        wait_screen "$S" '❯' 30
        send "$S" "reply with just: HOMEOK"
        wait_screen "$S" 'HOMEOK' 60 || say "$c: no reply"
    fi
    if stays_awake "$S" $((IDLE + 20)); then pass "$c: never slept in $((IDLE + 20)) s"; else fail "$c: slept in the home folder"; fi
    h=$(st "$S" '.held_by // "-"'); say "$c held_by: $h (cwd in status: $(st "$S" .cwd))"
    case "$h" in "home folder"*) pass "$c: status says why ($h)";; *) fail "$c: held_by is '$h', expected 'home folder: ...'";; esac
    smx sleep "$(wrapper "$S")" >/dev/null 2>&1; sleep 4
    asleep "$S" && fail "$c: a forced sleep put a home session to sleep" || pass "$c: forced sleep refused ($(st "$S" '.refused[1] // "-"'))"
    p=$(wpid "$S"); [ -n "$p" ] && kill -TERM "$(wrapper "$S")" 2>/dev/null; t kill-session -t "$S"; sleep 1
done
rm -f "$WORK/homelink"
finish
