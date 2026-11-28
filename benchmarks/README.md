# Benchmark

`run.sh` measures how much memory sleepmaxxing gives back when a real Claude
Code session falls asleep, and how fast one key brings it back.

It runs one session end to end inside a detached tmux server of its own
(`tmux -L smx-bench`). It never touches your tmux sessions, keyboard or screen.

1. Starts `sleepmaxxing run` (real Claude Code) in `$SMX_WORKDIR`.
2. Sends one tiny prompt, `reply with just: ok`, and waits for the answer.
3. **awake**: records the RSS and process count of the whole tree under the
   wrapper pid (wrapper + Claude + every MCP server and helper it spawned).
4. Waits up to 180 s for `sleepmaxxing status --json` to report it asleep.
   **asleep**: records the same tree again.
5. Sends one key (`z`) and times how long the `waking…` badge stays on the
   pane. A few seconds later, **woken**: records the tree a third time.
6. Checks that the key landed in Claude's prompt and that the earlier answer
   is back on screen, i.e. the conversation was resumed, not restarted.
7. Prints a markdown table and saves it to `results/<date>-<host>.md`.

## Running it

```sh
cargo build --release            # from wrapper/
benchmarks/run.sh
```

Needs `tmux`, `jq`, `perl` and `claude` on `PATH`. Works on macOS and Linux.

| variable        | default                                  | meaning |
|-----------------|------------------------------------------|---------|
| `SMX_BIN`       | `../target/release/sleepmaxxing`          | wrapper binary to test |
| `SMX_WORKDIR`   | the repo root                            | where Claude runs. **Must be a folder Claude already trusts**: in an untrusted folder Claude shows the trust dialog, which holds the session awake and the run times out. The same goes for Claude's "New MCP server found" dialog when a `.mcp.json` in that folder or above has servers you haven't approved: open `claude` there once and answer it. The script stops with a clear message if it sees either. |
| `SMX_TMUX`      | `smx-bench`                              | tmux socket and session name |
| `SMX_IDLE_SECS` | `45`                                     | idle threshold (sets `SLEEPMAXXING_IDLE_SECS`) |

The script points `XDG_CONFIG_HOME` at a temp dir holding
`sleep_with_remote_control = true`, so it never reads or edits your
sleepmaxxing config, and a machine with Claude Code's
`remoteControlAtStartup: true` still falls asleep. Claude itself still uses
your normal `~/.claude` (login, settings, MCP servers, hooks).

It exits non-zero if any check fails. On exit (including Ctrl+C) it kills its
tmux server and any process left from the measured tree.

**Cost:** one tiny Claude request (a few tokens out, plus the usual system
prompt in).

## What the numbers mean

- **tree RSS / processes, awake**: what an idle Claude Code session costs
  right after one turn. Sum of resident memory over the wrapper's whole
  process tree, from `ps -eo pid=,ppid=,rss=`.
- **asleep**: what remains while it sleeps; normally just the wrapper.
- **woken**: the same tree after `claude --resume`. Close to awake; the
  difference is noise from caches and MCP servers starting up.
- **Freed by sleep**: awake minus asleep, the memory you get back per
  sleeping tab.
- **wrapper's own figure**: `freed_kb` from `status --json`, the number on the
  "💤 asleep · freed N MB" badge: the agent's whole process tree (MCP servers
  included), sampled once just before it stops. Close to the tree difference,
  but a single sample, so it varies more from run to run.
- **Fell asleep after**: seconds from the awake measurement to `asleep`. The
  idle clock starts at the last screen output, which happens a few seconds
  before the measurement, plus the wrapper's polling tick.
- **Wake**: seconds from the key to the `waking…` badge leaving the pane.

## Caveats

- **MCP servers dominate the awake number.** Every MCP server configured on
  the machine (user, project or plugin) is a child process that counts here.
  Compare results only between runs with the same Claude setup.
- RSS counts shared pages once per process, so the tree sum overstates the
  truly private memory a bit. All of it goes away when the processes exit.
- Claude Code updates change the numbers; the results file records the
  version.
- Hooks and plugins in your `~/.claude` run as usual and can add processes or
  delay the answer.
- One run, one session: no averaging. Run it a few times if you need a range.
