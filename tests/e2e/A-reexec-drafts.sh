#!/usr/bin/env bash
# Round 2 (sleep in a fresh process): a sleeping Claude session re-executes
# itself (same pid) and must hand over everything the user typed.
# Every check first waits for the re-exec to finish (wrapper RSS small, comm
# `claude`), so it attacks the new process, not the old one.
#  a. single-line draft survives the re-exec, waking key lands after it
#  b. multi-line unicode draft + keys typed in 3 chunks during the wake
#  c. 2000-char typed draft
#  d. keys typed 0 / 0.2 / 0.5 / 0.9 s after "asleep", while the re-exec runs
#  e. a paste + Enter as the waking input (one line, then multi-line)
#  f-j. the waking display ("keys show in the frozen prompt box"): what is
#     shown while waking must match what lands in Claude's box
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=reexec-drafts; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }
hex() { printf '%s' "$1" | xxd -p | tr -d '\n' | sed 's/../& /g'; }
send_bytes() { T send-keys -t $S -H $(hex "$1"); }
rss() { /bin/ps -o rss= -p "$(wpid $S)" | tr -d ' '; }
comm() { /bin/ps -o comm= -p "$(wpid $S)"; }
# The sleeping process is the fresh one: small and named claude.
light() { local r; r=$(rss); [ -n "$r" ] && [ "$r" -lt 8000 ] && [ "$(basename "$(comm)")" = claude ]; }
sleep_light() { force_sleep $S && wait_until 10 light; }
# The prompt-box row(s) on screen right now (from the last ❯ row to the rule under it).
badge_row() { screen $S | tail -1; }
box_rows() { screen $S | awk '/^❯/{buf=""; on=1} on{ if ($0 ~ /^────/) {on=0; next} buf=buf $0 "\n"} END{printf "%s", buf}'; }

# a
clear_box $S; send_text $S "reply with just: rxA one line"; sleep 3
check "a: sleeps and re-execs (rss=$(rss) KB)" sleep_light
echo "   a: asleep rss=$(rss) KB comm=$(comm)"
send_text $S " +w"; wait_woken $S
check "a: draft back + waking key (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "reply with just: rxA one line +w" ]
check "a: nothing submitted" [ "$(submitted_count $S rxA)" = 0 ]

# b
clear_box $S
send_text $S "reply with just: rxB line one"; T send-keys -t $S Escape Enter; send_text $S "rxB ünïcödé 🦀 日本語"
T send-keys -t $S Escape Enter; send_text $S "rxB third"; sleep 3
before=$(draft_text $S)
check "b: sleeps and re-execs" sleep_light
send_text $S "K1"; sleep 0.3; send_text $S "K2"; sleep 0.3; send_text $S "K3"; wait_woken $S
check "b: multi-line draft + keys typed during the wake (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "${before}K1K2K3" ]
check "b: nothing submitted" [ "$(submitted_count $S rxB)" = 0 ]

# c
clear_box $S
long=$(python3 -c "print('reply with just: rxC ' + ' '.join('w%04d' % i for i in range(330)))")
for ((i = 0; i < ${#long}; i += 40)); do send_text $S "${long:i:40}"; sleep 0.15; done; sleep 3
check "c: box holds ${#long} chars" [ "$(draft_text $S)" = "$long" ]
check "c: sleeps and re-execs" sleep_light
send_text $S "X"; wait_woken $S
check "c: long draft identical + key" [ "$(draft_text $S)" = "${long}X" ]

# d. keys while the re-exec runs: right after the status says asleep
for d in 0 0.2 0.5 0.9; do
  clear_box $S; send_text $S "reply with just: rxD"; sleep 3
  n=$($GREP -c "resume with" "$SMX_SCR/log-A-$S.txt")
  kill -USR1 "$(wpid $S)"
  wait_until 20 bash -c "[ \"\$(jq -r .asleep $RT/sleepmaxxing/$(wpid $S).json)\" = true ]"
  sleep $d; send_text $S "E$d"
  sleep 3; if is_asleep $S; then send_text $S "W"; fi
  wait_woken $S
  box=$(draft_text $S)
  check "d: keys typed ${d}s after asleep kept (box=[$box])" [ "$box" = "reply with just: rxDE$d" ]
  check "d: one resume for it" [ "$($GREP -c "resume with" "$SMX_SCR/log-A-$S.txt")" = $((n + 1)) ]
done

# e. paste + Enter as the waking input
clear_box $S; check "e1: sleeps and re-execs" sleep_light
send_bytes $'\e[200~reply with just: rxE1\e[201~\r'
wait_woken $S; sleep 8
check "e1: paste+Enter submitted once (n=$(submitted_count $S rxE1))" [ "$(submitted_count $S rxE1)" = 1 ]
check "e1: box empty after (box=[$(draft_text $S)])" [ -z "$(draft_text $S)" ]
clear_box $S; check "e2: sleeps and re-execs" sleep_light
send_bytes $'\e[200~reply with just: rxE2\nsecond line rxE2b\e[201~'; sleep 0.2; send_bytes $'\r'
wait_woken $S; sleep 8
check "e2: multi-line paste+Enter submitted once as one message (n=$(submitted_count $S rxE2b))" [ "$(submitted_count $S rxE2b)" = 1 ]
check "e2: box empty after (box=[$(draft_text $S)])" [ -z "$(draft_text $S)" ]

# f. display with a multi-line draft: keys must show where they land (end of the last line)
clear_box $S
send_text $S "reply with just: rxF one"; T send-keys -t $S Escape Enter; send_text $S "rxF two"; sleep 3
check "f: sleeps and re-execs" sleep_light
send_text $S "DISP"; sleep 0.3; shown=$(box_rows)
echo "   f: shown while waking:"; printf '%s\n' "$shown" | sed 's/^/   | /'
wait_woken $S
check "f: lands at the end of the last line (box=[$(draft_text $S)])" [ "$(draft_text $S)" = $'reply with just: rxF one\nrxF twoDISP' ]
check "f: shown at the end of the last line too" bash -c "printf '%s' '$shown' | grep -q 'rxF twoDISP'"

# g. held text longer than the box
clear_box $S; send_text $S "reply with just: rxG"; sleep 3
check "g: sleeps and re-execs" sleep_light
held=$(python3 -c "print(' '.join('h%03d' % i for i in range(40)))")
send_text $S " $held"; sleep 0.3; shown=$(box_rows)
echo "   g: shown while waking:"; printf '%s\n' "$shown" | sed 's/^/   | /'
wait_woken $S
check "g: everything lands" [ "$(draft_text $S)" = "reply with just: rxG $held" ]
check "g: shown ends with the last keys typed" bash -c "printf '%s' '$shown' | grep -q 'h039'"

# h. Backspace past the held keys deletes draft characters
clear_box $S; send_text $S "reply with just: rxHXY"; sleep 3
check "h: sleeps and re-execs" sleep_light
T send-keys -t $S BSpace BSpace; send_text $S "Q"; sleep 0.3; shown=$(box_rows); badge=$(badge_row)
echo "   h: shown while waking: [$shown]"
wait_woken $S
check "h: lands as Claude edits it (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "reply with just: rxHQ" ]
# fixed behavior (bin13): either shown where it lands, or the box untouched and the keys in the corner badge
hok() { printf '%s' "$shown" | $GREP -q 'rxHQ' || { [ "$(printf '%s' "$shown" | head -1 | LC_ALL=C sed $'s/\xc2\xa0/ /g; s/ *$//')" = "❯ reply with just: rxHXY" ] && printf '%s' "$badge" | $GREP -q 'waking… ❯ Q'; }; }
check "h: shown as it lands, or box untouched + badge (shown=[$shown] badge=[$badge])" hok

# i. arrows move the cursor inside the draft
clear_box $S; send_text $S "reply with just: rxIAB"; sleep 3
check "i: sleeps and re-execs" sleep_light
T send-keys -t $S Left Left; send_text $S "Z"; sleep 0.3; shown=$(box_rows); badge=$(badge_row)
echo "   i: shown while waking: [$shown]"
wait_woken $S
check "i: lands as Claude edits it (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "reply with just: rxIZAB" ]
# fixed behavior (bin13): either shown where it lands, or the box untouched and the keys in the corner badge
iok() { printf '%s' "$shown" | $GREP -q 'rxIZAB' || { [ "$(printf '%s' "$shown" | head -1 | LC_ALL=C sed $'s/\xc2\xa0/ /g; s/ *$//')" = "❯ reply with just: rxIAB" ] && printf '%s' "$badge" | $GREP -q 'waking… ❯ Z'; }; }
check "i: shown as it lands, or box untouched + badge (shown=[$shown] badge=[$badge])" iok

# j. empty box: typed keys over the placeholder, nothing of it left visible
clear_box $S; check "j: sleeps and re-execs" sleep_light
send_text $S "hello rxJ"; sleep 0.3; shown=$(box_rows)
echo "   j: shown while waking: [$shown]"
wait_woken $S
check "j: lands (box=[$(draft_text $S)])" [ "$(draft_text $S)" = "hello rxJ" ]
j1=$(printf '%s' "$shown" | head -1 | LC_ALL=C sed $'s/\xc2\xa0/ /g; s/ *$//')
check "j: shown alone on the box line ([$j1])" [ "$j1" = "❯ hello rxJ" ]
finish
