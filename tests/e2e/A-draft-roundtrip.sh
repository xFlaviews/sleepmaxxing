#!/usr/bin/env bash
# Attack: unsent Claude drafts (single line via the idle timer, multi-line with
# newlines + unicode + tab, ~2000 typed chars) must come back exactly after a
# sleep, with the waking keys after them, and nothing submitted.
set -u
cd "$(dirname "$0")" && source ./A-lib.sh
S=draft-rt; trap 'cleanup_sessions $S' EXIT
start_claude $S --dangerously-skip-permissions || { fail "claude start"; finish; exit 1; }

# 1. single line, idle sleep, wake by typing
send_text $S "reply with just: rtA single line draft"; sleep 2
check "single: sleeps by idle timer with a draft" wait_asleep $S
check "single: frozen screen shows the draft" screen_has $S "reply with just: rtA single line draft"
send_text $S " +wake"; wait_woken $S
check "single: draft back with waking keys after it" [ "$(draft_text $S)" = "reply with just: rtA single line draft +wake" ]
check "single: nothing submitted" [ "$(submitted_count $S rtA)" = 0 ]

# 2. multi-line: Esc+Enter newline, bracketed paste with unicode and a tab
clear_box $S
send_text $S "reply with just: rtB line one"; T send-keys -t $S Escape Enter; send_text $S "rtB line two"
printf 'rtB pasted A\nrtB ünïcödé 🦀 日本語\n\ttabbed' > "$SMX_SCR/A-rt-paste.txt"
T load-buffer -b rt "$SMX_SCR/A-rt-paste.txt"; T send-keys -t $S Escape Enter; T paste-buffer -p -b rt -t $S; sleep 3
before=$(draft_text $S)
check "multi: box holds 5 lines before sleep" [ "$(printf '%s\n' "$before" | wc -l | tr -d ' ')" = 5 ]
check "multi: sleeps" force_sleep $S
send_text $S " W"; wait_woken $S
after=$(draft_text $S)
check "multi: draft identical (+ waking key)" [ "$after" = "$before W" ]
[ "$after" = "$before W" ] || diff <(echo "$before W") <(echo "$after")
check "multi: nothing submitted" [ "$(submitted_count $S rtB)" = 0 ]

# 3. long typed draft (typed in chunks so Claude does not collapse it as a paste)
clear_box $S
long=$(python3 -c "print('reply with just: rtC ' + ' '.join('w%04d' % i for i in range(330)))")
for ((i = 0; i < ${#long}; i += 40)); do send_text $S "${long:i:40}"; sleep 0.15; done; sleep 3
check "long: box holds all ${#long} chars" [ "$(draft_text $S)" = "$long" ]
check "long: sleeps" force_sleep $S
send_text $S "X"; wait_woken $S
check "long: draft identical (+ waking key)" [ "$(draft_text $S)" = "${long}X" ]
check "long: nothing submitted" [ "$(submitted_count $S rtC)" = 0 ]
finish
