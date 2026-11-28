# Contributing

sleepmaxxing runs on macOS and Linux. You need a stable Rust toolchain
(1.89+) and, for the JavaScript tests, Node 24.

## Build

```sh
cargo build --release        # target/release/sleepmaxxing
```

## Test

What CI runs:

```sh
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
node --test pi/sleepmaxxing.test.ts          # pi extension (Node 23.6+)
node --test npm/test/sleepmaxxing.test.js    # npm launcher
shellcheck install.sh
```

## Run a session under your build

You don't need to install the shim. Run the wrapper directly and shorten the
idle timeout so a session falls asleep after a minute instead of 30:

```sh
SLEEPMAXXING_IDLE_SECS=60 target/release/sleepmaxxing run     # Claude Code
SLEEPMAXXING_IDLE_SECS=60 target/release/sleepmaxxing pi      # pi
```

Leave it idle for a minute, then check from another terminal:

```sh
target/release/sleepmaxxing status --watch
```

Press any key in the sleeping session to resume it.

To try the npm setup flow without touching your real shell config, point it at
your build and a throwaway home:

```sh
HOME=$(mktemp -d) SLEEPMAXXING_BINARY=$PWD/target/release/sleepmaxxing node npm/bin/sleepmaxxing.js
```

## Pull requests

Keep changes focused, and add a test when you fix a detection bug (a screen
that was classified wrong). For bugs, include `sleepmaxxing --version`, your
OS, terminal, and the output of `sleepmaxxing status`.
