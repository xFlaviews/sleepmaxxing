#!/usr/bin/env bash
# Round 2e: drafts whose on-screen box doesn't look like the text (the wrapper now
# checks the mod's report covers the box's last 10 non-space chars before it
# trusts it). None of them may be lost, and none may hold the session awake forever.
#  a. a typed draft wider than the box (wraps over several rows) -> sleeps, back exact
#  b. CJK / emoji (double-width) draft that wraps -> sleeps, back exact
#  c. a long paste Claude collapses to "[Pasted text #1 …]" -> held awake (can't be
#     put back as text), with a reason that says so, never slept
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=draft-shapes; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
type_slow() { local t=$1 i; for ((i = 0; i < ${#t}; i += 30)); do send_text $S "${t:i:30}"; sleep 0.15; done; sleep 3; }

# a
clear_box $S
a=$(python3 -c "print('reply with just: shA ' + ' '.join('wrap%03d' % i for i in range(40)))")
type_slow "$a"
check "a: box holds the ${#a}-char draft" [ "$(draft_text $S)" = "$a" ]
check "a: wrapped draft sleeps" force_sleep $S
send_text $S "Q"; wait_woken $S
check "a: back exact + key" [ "$(draft_text $S)" = "${a}Q" ]

# b
clear_box $S
b="reply with just: shB $(python3 -c "print('日本語テキスト🦀' * 14)")"
type_slow "$b"
check "b: box holds the wide draft" [ "$(draft_text $S)" = "$b" ]
check "b: wide wrapped draft sleeps" force_sleep $S
send_text $S "Q"; wait_woken $S
check "b: back exact + key" [ "$(draft_text $S)" = "${b}Q" ]

# c
clear_box $S
python3 -c "print('\n'.join('shC pasted line %02d reply with just: x' % i for i in range(40)), end='')" > "$SMX_SCR/A-shC.txt"
T load-buffer -b shc "$SMX_SCR/A-shC.txt"; T paste-buffer -p -b shc -t $S; sleep 4
screen $S | $GREP '^❯' | tail -1 | sed 's/^/   box: /'
SMX sleep "$(wpid $S)" >/dev/null 2>&1; sleep 2
why=$(jq -r '.refused[1] // .held_by // ""' "$RT/sleepmaxxing/$(wpid $S).json")
echo "   c: refused/held: [$why]"
check "c: collapsed paste never slept" [ "$(status_field $S asleep)" = false ]
check "c: the reason names the collapsed paste (not just 'typing')" bash -c "printf '%s' '$why' | grep -qi 'paste'"
sleep $((IDLE + 15))
check "c: still awake past idle" [ "$(status_field $S asleep)" = false ]
check "c: paste still in the box" bash -c "tmux -L smx-A capture-pane -p -t $S | grep -q 'Pasted text'"
check "c: nothing submitted" [ "$(submitted_count $S shC)" = 0 ]
T send-keys -t $S C-c; sleep 1
finish
