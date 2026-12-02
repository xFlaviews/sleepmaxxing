# Security

## What sleepmaxxing touches

- **Network:** nothing. No telemetry, no update checks, no accounts.
- **Reads:** your agents' own files on your machine (Claude Code transcripts and
  `~/.claude.json` for one setting, Codex session files, pi session files) to
  know when a session is idle and how to resume it.
- **Writes:** state files in your runtime dir (`$XDG_RUNTIME_DIR/sleepmaxxing`,
  else `$TMPDIR/sleepmaxxing-<uid>`), `~/.config/sleepmaxxing/` (config and the
  local `naps.log` behind `sleepmaxxing stats`), and the shims in
  `~/.local/share/sleepmaxxing/bin`.
- **Processes:** it only signals the agent process tree it started itself.

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting:
[Report a vulnerability](https://github.com/xFlaviews/sleepmaxxing/security/advisories/new).
Don't open a public issue for it. You'll get an answer within a few days.
