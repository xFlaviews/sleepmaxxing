# End-to-end attacks

Scripts that drive real Claude Code and Codex sessions under sleepmaxxing,
each written to break one promise the wrapper makes. They came out of four
adversarial test passes and are kept as regression tests: every bug they
found is fixed, and each script exits non-zero on any FAIL.

| prefix | attacks |
|---|---|
| `A-` | losing your work: unsent drafts, pastes and keys around sleep and wake, Enter / Ctrl-C / Esc as the waking key, keys typed while it falls asleep, `!` shell drafts, Codex drafts and Codex's Enter after a resume |
| `B-` | sleeping when it must not (long tool calls, background shells, `exec`'d jobs, subagents, `/loop`, Monitor, long answers, Codex turns and background terminals, two Codex sessions in one folder) and not sleeping when it should |
| `C-` | crashing it: signals in every state, `kill -9`, a hung agent, Ctrl-Z / `fg`, resize storms, a deleted transcript, rapid sleep/wake, passthrough of `claude -p` and friends |
| `D-` | stress and leaks: 8 sessions at once, 40 sleep/wake cycles (wrapper RSS, fds, runtime files, zombies, orphans), `kill -9` orphans, benchmark spread |

## Running

```sh
cargo build --release                       # the scripts use target/release/sleepmaxxing (or $SMX_BIN)
export SMX_E2E_WORKDIR=~/some/trusted/dir   # where the agents run; see below
tests/e2e/D-many-sessions.sh                # any one script
```

- **They start real sessions and cost tokens**: each new Claude session is a ~100k-token cache write, and the prompts are tiny (`reply with just: ok`). Counts are parameterized (`SMX_N`, `SMX_CYCLES`, `ROUNDS`...) so small runs are cheap.
- **`SMX_E2E_WORKDIR` must be a folder Claude and Codex already trust**, with no pending "New MCP server found" dialog: a startup dialog swallows the typed prompt. Open `claude` there once and answer it.
- Each script runs its own tmux server (`tmux -L smx-<letter>`) and its own `XDG_RUNTIME_DIR` / `XDG_CONFIG_HOME` under `$TMPDIR/smx-e2e`, with `sleep_with_remote_control = true`. Nothing touches your tmux sessions, keyboard, shell rc or real config.
- They need `tmux`, `jq`, `perl`; `B-codex-*` and `A-*codex*` need Codex installed.
