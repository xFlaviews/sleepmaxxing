<div align="center">

# 💤 sleepmaxxing

### Your idle coding agents sleep. Their RAM comes back. Their screen stays.

Claude Code · Codex · pi — macOS and Linux

[![ci](https://github.com/xFlaviews/sleepmaxxing/actions/workflows/ci.yml/badge.svg)](https://github.com/xFlaviews/sleepmaxxing/actions/workflows/ci.yml)
[![npm](https://img.shields.io/npm/v/sleepmaxxing?color=cb3837)](https://www.npmjs.com/package/sleepmaxxing)
[![stars](https://img.shields.io/github/stars/xFlaviews/sleepmaxxing?style=flat&color=yellow)](https://github.com/xFlaviews/sleepmaxxing/stargazers)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/xFlaviews/sleepmaxxing/blob/main/LICENSE)
![agents](https://img.shields.io/badge/works_with-Claude_Code_·_Codex_·_pi-orange)

<img src="https://raw.githubusercontent.com/xFlaviews/sleepmaxxing/main/docs/demo.gif" width="760" alt="A Claude Code tab falls asleep: the screen stays as it was, with a small badge, 'asleep · freed 871 MB · any key wakes'. Typing wakes it: the keys show in the prompt box, and Claude is back with the same conversation and the keys in its prompt.">

</div>

<table>
<tr>
<td align="center" width="25%"><h3>957 → 3 MB</h3>one idle Claude Code session, MCP servers included<br><sub><a href="benchmarks/results/2026-12-01-macos-arm64.md">benchmark</a>, macOS, Claude Code 2.1.332</sub></td>
<td align="center" width="25%"><h3>1.3 s</h3>from your key to Claude back<br><sub>same conversation, your key already in the prompt</sub></td>
<td align="center" width="25%"><h3>0</h3>extra tokens per wake<br><sub>prompt grew +85 tokens per message, with or without a sleep in between</sub></td>
<td align="center" width="25%"><h3>100 → 9 MB</h3>one idle Codex session<br><sub>Codex 0.172, same machine</sub></td>
</tr>
</table>

Every open Claude Code tab holds hundreds of MB, plus one process per MCP
server, even when you haven't touched it in hours. Claude Code's memory also
grows in sessions left open, and only ending the process gives it back. Ten
tabs you meant to come back to can cost several GB.

sleepmaxxing ends that process while you aren't looking, and starts it again
the moment you are. You never see it happen: the tab keeps showing the last
screen exactly as it was, with a small badge in the corner. Press any key and
the same conversation is back about a second later, with what you typed
already in the prompt.

## Install

```sh
npx sleepmaxxing
```

It shows what it will change and waits for Enter: a `claude` (and `codex`,
`pi`, where installed) first on your `PATH` that is really sleepmaxxing, and
one line in your shell's rc file. Open a new terminal and use `claude` as
always. Undo with `sleepmaxxing uninstall`.

<details><summary>Without Node</summary>

```sh
curl -fsSL https://raw.githubusercontent.com/xFlaviews/sleepmaxxing/main/install.sh | sh
```

or build it: `cargo install --git https://github.com/xFlaviews/sleepmaxxing && sleepmaxxing install --write-rc`
</details>

Sessions already open keep running without it; `claude --resume` them once.

## What you see

| | the tab shows |
|---|---|
| **awake** | Claude, untouched. Every key and every byte pass straight through |
| **asleep** | Claude's last screen, plus `💤 asleep · freed 1006 MB · any key wakes` bottom right |
| **waking** | the same screen, with what you type already in the prompt box and `✻ waking…` in the corner |
| **back** | Claude again, same conversation, your keys in the prompt |

## Safe by default

A session only sleeps when nothing can be lost. It stays awake while:

- you've used it in the last 30 minutes
- Claude is working, a permission prompt or dialog is open, or you're mid-keystroke
- a background shell, Monitor, subagent, `/loop` or cron job is running
- the conversation isn't saved yet (the first seconds of a new session)
- it runs in your home folder: Claude never remembers trusting `~`, so every
  wake would stop at its trust dialog. Start Claude in a project folder

Waking resumes with your original flags, plus what a plain `--resume` would
lose: the permission mode you switched to with shift+tab and directories added
with `/add-dir`. Text you typed but didn't send sleeps with the session and
comes back in the prompt.

**Remote Control.** A sleeping session shows as offline on claude.ai and your
phone until a key wakes it; it reconnects on wake. So by default a session
with Remote Control on never sleeps. If you keep `remoteControlAtStartup` on
everywhere, nothing would ever sleep: set `sleep_with_remote_control = true`.

## Commands

```
sleepmaxxing status [--watch]        sessions, awake or asleep and why, memory held or freed
sleepmaxxing sleep <pid|id|all>      put to sleep now (if nothing holds it awake)
sleepmaxxing wake  <pid|id|all>      wake without switching tabs
sleepmaxxing config                  the settings in effect
sleepmaxxing stats                   total memory freed so far (counted on your machine, never sent)
sleepmaxxing uninstall
```

Example:

```
$ sleepmaxxing status
     PID  AGENT  STATE    FOR    MEMORY  HELD BY                 TITLE
   48636  claude asleep  2h14m     2 MB                          Fix flaky auth test
   94607  codex  asleep    41m     5 MB                          Reply OK
   57100  claude held      12m   318 MB  cron e3946f1b           Nightly report loop
```

```
$ sleepmaxxing stats
💤 sleepmaxxing freed 48.2 GB of RAM across 61 naps in 3 days
```

Post yours. The tally lives in `~/.config/sleepmaxxing/naps.log` (time and
KB per nap) and never leaves your machine: sleepmaxxing has no telemetry.

## Configure

`~/.config/sleepmaxxing/config.toml`, read again on every check:

```toml
idle_minutes = 30
exclude_dirs = ["~/work/always-on"]   # sessions under these never sleep
sleep_with_draft = true               # false: unsent text keeps a session awake
sleep_with_remote_control = false     # true: sleep even with Remote Control on
frozen_screen = true                  # false: a plain "hibernated" card instead
compact_while_asleep = true           # see below
```

**Compacting while asleep.** Where Claude has idle compaction on, it compacts
a big idle conversation just before its one-hour prompt cache expires, so the
next message doesn't reprocess everything. A sleeping session has no Claude
running to do that, so sleepmaxxing runs `claude -p --resume <id> /compact` at
the same moment and under Claude's own conditions (200K tokens and ~54 minutes
by default, read from Claude's settings on your machine). It replaces the
compaction the open session would have done; when Claude wouldn't compact,
neither does sleepmaxxing.

## Codex and pi

**Codex.** Same wrapper, `codex` shim. Codex only runs hooks you've trusted, so
sleepmaxxing reads Codex's own session file instead: a turn is running from
`task_started` until `task_complete`, and a background terminal shown in
Codex's footer keeps it awake too. It wakes with `codex resume <id>` and your
original flags. Codex can't tell it what's in the prompt box, so any key typed
since your last message keeps a Codex session awake. Two Codex tabs in the
same folder can't be told apart, so neither sleeps (unless started with
`codex resume <id>`). Codex runs turns in a shared background service; sleeping
frees the Codex tab itself (about 90 MB), not that service.

**pi.** (Tested with pi 0.73.1.) Same wrapper, `pi` shim, plus a small pi extension loaded with `-e`
(nothing added to your pi settings) that reports busy, queued messages, open
dialogs and the prompt draft. It wakes with `pi --session <file>`.

## How it works

`claude` on your `PATH` is sleepmaxxing. It starts the real Claude Code on a
terminal it owns, passes everything through, and keeps a copy of the screen.
Claude Code's own hooks tell it when Claude is busy or has background work.
When the session has been idle long enough and nothing holds it, it stops
Claude (the conversation is already saved on disk) and draws the copy back
with the badge. Claude's MCP servers stop with it. The wrapper then restarts
itself as a fresh process (same pid, same terminal) holding only the screen
and what to resume: about 2.6 MB on macOS, 4 MB on Linux. Your first key runs
`claude --resume <id>` underneath.

Ctrl+Z, `fg`, resizing, tmux, SSH and `claude -p` all work as usual.

## Proof

[`benchmarks/run.sh`](https://github.com/xFlaviews/sleepmaxxing/tree/main/benchmarks) runs one real session end to end in a
detached tmux: one tiny prompt, sleep, one key, wake. It measures the whole
process tree at each step and checks that the key and the earlier answer are
on screen after waking. It costs one tiny Claude request.

```
| stage  | tree RSS | processes |
|--------|---------:|----------:|
| awake  |  957 MB  | 10        |
| asleep |    3 MB  | 1         |
| woken  | 1002 MB  | 9         |
```

Eight sessions at once: 8.2 GB awake, 80 MB asleep. Forty sleep/wake cycles
in a row: no growth in the wrapper's memory or open files, no leftover
processes. Your awake number depends on which MCP servers you have configured.

[`tests/e2e/`](https://github.com/xFlaviews/sleepmaxxing/tree/main/tests/e2e) holds the attacks that hardened it: scripts that
try to lose your draft, sleep a session mid-work, crash the wrapper or leak
processes, with real Claude Code and Codex sessions. Every bug they found is
fixed.

## FAQ

**Why not just pause the process?** `SIGSTOP` keeps the screen but frees
nothing: the memory stays allocated, and at best the OS moves it to swap.
Only ending the process gives it back.

**Does waking cost tokens?** No. Measured: the prompt grew by the same 85
tokens per message whether or not the session slept in between, and woken
within the hour the prompt cache is still warm.

**Messages from other sessions?** A sleeping session can't receive them;
they wait until you wake it.

**What wakes it?** Any key, scrolling the mouse wheel (the conversation can
only be scrolled by the agent itself), or a click or tap inside the tab.
Switching to the tab doesn't, so you can look through your tabs. Enter, Esc or Ctrl-C only wake it
(they would send or clear your draft otherwise); other keys wake it and land
in the prompt. A paste lands as one paste. Ctrl-Z takes you back to the shell
and leaves it asleep.

**Windows?** Not yet.

## Privacy

sleepmaxxing sends nothing, ever: no telemetry, no update checks, no account.
It reads your agents' session files on your machine and writes its state to
your runtime dir and `~/.config/sleepmaxxing`. `sleepmaxxing stats` counts from
a local file. See [SECURITY.md](https://github.com/xFlaviews/sleepmaxxing/blob/main/SECURITY.md).

## Credits

Built on [claude-hibernate](https://github.com/novarii/claude-hibernate) by
novarii (MIT). Claude Code screen detection rules from
[herdr](https://herdr.dev) (Apache-2.0). See [NOTICE](https://github.com/xFlaviews/sleepmaxxing/blob/main/NOTICE).

## License

MIT

## Star history

<a href="https://www.star-history.com/#xFlaviews/sleepmaxxing&Date">
  <img src="https://api.star-history.com/svg?repos=xFlaviews/sleepmaxxing&type=Date" width="600" alt="Star history of sleepmaxxing">
</a>

<div align="center">

💤 Your agents sleep. Your RAM wakes up. A star costs 0 MB.

</div>
