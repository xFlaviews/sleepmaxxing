#!/usr/bin/env node
// `npx sleepmaxxing`: copy the prebuilt binary somewhere stable, show what
// setup will change, wait for Enter, then run `sleepmaxxing install --write-rc`.
// `npx sleepmaxxing <args>` passes the args straight to the binary.
//
// The binary comes from the per-platform optional dependency
// (@sleepmaxxing/<os>-<arch>), the same pattern esbuild uses.
"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const REPO = "xFlaviews/sleepmaxxing";

const PACKAGES = {
  "darwin arm64": "@sleepmaxxing/darwin-arm64",
  "darwin x64": "@sleepmaxxing/darwin-x64",
  "linux x64": "@sleepmaxxing/linux-x64",
  "linux arm64": "@sleepmaxxing/linux-arm64",
};

/** The platform package for this OS/CPU, or undefined where there is none. */
function packageFor(platform, arch) {
  return PACKAGES[`${platform} ${arch}`];
}

/**
 * Whether setup may go ahead: "go" with --yes, "ask" on a terminal, and
 * "refuse" otherwise, since nobody is there to read the plan and press Enter.
 */
function confirmMode(yes, isTTY) {
  if (yes) return "go";
  return isTTY ? "ask" : "refuse";
}

/** The rc file `sleepmaxxing install --write-rc` appends to (mirrors rc_file in src/cli.rs). */
function rcFile(shell, home) {
  if (shell.endsWith("zsh")) return path.join(home, ".zshrc");
  if (shell.endsWith("bash")) return path.join(home, ".bashrc");
  if (shell.endsWith("fish")) return null;
  return path.join(home, ".profile");
}

function findBinary() {
  // Escape hatch for testing a locally built binary.
  if (process.env.SLEEPMAXXING_BINARY) return process.env.SLEEPMAXXING_BINARY;
  const pkg = packageFor(process.platform, process.arch);
  if (!pkg) {
    fail(`no prebuilt binary for ${process.platform} ${process.arch}; sleepmaxxing runs on macOS and Linux (arm64, x64).`);
  }
  try {
    return path.join(path.dirname(require.resolve(`${pkg}/package.json`)), "bin", "sleepmaxxing");
  } catch {
    fail(`${pkg} is not installed (optional dependencies skipped?). Reinstall without --no-optional, or use install.sh from https://github.com/${REPO}.`);
  }
}

function fail(msg) {
  console.error(`sleepmaxxing: ${msg}`);
  process.exit(1);
}

function run(bin, args) {
  const r = spawnSync(bin, args, { stdio: "inherit" });
  if (r.error) fail(`could not run ${bin}: ${r.error.message}`);
  return r.status ?? 1;
}

async function setup(yes) {
  const home = os.homedir();
  const bin = findBinary();
  const dir = process.env.SLEEPMAXXING_INSTALL_DIR || path.join(home, ".local", "bin");
  const dest = path.join(dir, "sleepmaxxing");
  const shimDir = path.join(home, ".local", "share", "sleepmaxxing", "bin");
  const rc = rcFile(process.env.SHELL || "", home);
  const pathLine = `export PATH="${shimDir.replace(home, "$HOME")}:$PATH"`;

  // The shims are symlinks to the binary, so it must not stay in the npx cache.
  console.log(`sleepmaxxing setup will:

  1. copy the binary to   ${dest}
  2. create the shims     ${shimDir}/ for claude, codex, pi (those installed)
                          -> ${dest}
  3. write a config       ${path.join(process.env.XDG_CONFIG_HOME || path.join(home, ".config"), "sleepmaxxing", "config.toml")} (if missing)
  4. ${rc ? `append to ${rc}:` : "print the PATH line to add yourself (fish):"}
         # sleepmaxxing
         ${pathLine}
`);

  const mode = confirmMode(yes, Boolean(process.stdin.isTTY));
  if (mode === "refuse") fail("not a terminal: rerun with --yes to accept the changes above.");
  if (mode === "ask") {
    const rl = require("node:readline").createInterface({ input: process.stdin, output: process.stdout });
    const ok = await new Promise((resolve) => {
      rl.on("close", () => resolve(false)); // Ctrl-C / Ctrl-D
      rl.question("Press Enter to continue, Ctrl-C to cancel. ", () => resolve(true));
    });
    rl.close();
    if (!ok) fail("cancelled, nothing changed.");
  }

  fs.mkdirSync(dir, { recursive: true });
  // Copy to a temp name and rename, so a running sleepmaxxing keeps its inode.
  fs.copyFileSync(bin, `${dest}.tmp`);
  fs.chmodSync(`${dest}.tmp`, 0o755);
  fs.renameSync(`${dest}.tmp`, dest);
  const code = run(dest, rc ? ["install", "--write-rc"] : ["install"]);
  if (code !== 0) process.exit(code);

  const onPath = (process.env.PATH || "").split(path.delimiter).includes(dir);
  const cli = onPath ? "sleepmaxxing" : dest;
  console.log(`
To undo: ${cli} uninstall${rc ? `, then delete the sleepmaxxing PATH line from ${rc}` : ""},
and remove ${dest}.`);
}

async function main(argv) {
  const yes = argv.includes("--yes") || argv.includes("-y");
  const rest = argv.filter((a) => a !== "--yes" && a !== "-y");
  if (rest.length === 0) return setup(yes);
  const bin = findBinary();
  try {
    fs.chmodSync(bin, 0o755); // in case the package manager dropped the mode
  } catch {}
  process.exit(run(bin, rest));
}

module.exports = { packageFor, confirmMode, rcFile, PACKAGES };

if (require.main === module) main(process.argv.slice(2));
