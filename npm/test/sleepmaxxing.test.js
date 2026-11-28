// Run with `node --test npm/test/sleepmaxxing.test.js`.
"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const { packageFor, confirmMode, rcFile, PACKAGES } = require("../bin/sleepmaxxing.js");

const BIN = path.join(__dirname, "..", "bin", "sleepmaxxing.js");
const PLATFORMS = path.join(__dirname, "..", "platforms");

test("maps each supported OS/CPU to its platform package", () => {
  assert.equal(packageFor("darwin", "arm64"), "@sleepmaxxing/darwin-arm64");
  assert.equal(packageFor("darwin", "x64"), "@sleepmaxxing/darwin-x64");
  assert.equal(packageFor("linux", "x64"), "@sleepmaxxing/linux-x64");
  assert.equal(packageFor("linux", "arm64"), "@sleepmaxxing/linux-arm64");
});

test("has no package for unsupported platforms", () => {
  assert.equal(packageFor("win32", "x64"), undefined);
  assert.equal(packageFor("linux", "ia32"), undefined);
  assert.equal(packageFor("freebsd", "x64"), undefined);
});

test("every mapped package exists, matches its os/cpu, and is an optional dependency", () => {
  const main = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "package.json"), "utf8"));
  for (const [key, name] of Object.entries(PACKAGES)) {
    const [platform, arch] = key.split(" ");
    const pkg = JSON.parse(fs.readFileSync(path.join(PLATFORMS, name.split("/")[1], "package.json"), "utf8"));
    assert.equal(pkg.name, name);
    assert.deepEqual(pkg.os, [platform]);
    assert.deepEqual(pkg.cpu, [arch]);
    assert.equal(pkg.version, main.version);
    assert.equal(main.optionalDependencies[name], main.version);
  }
});

test("--yes skips the prompt; a terminal asks; no terminal and no --yes refuses", () => {
  assert.equal(confirmMode(true, true), "go");
  assert.equal(confirmMode(true, false), "go");
  assert.equal(confirmMode(false, true), "ask");
  assert.equal(confirmMode(false, false), "refuse");
});

test("rc file follows the shell like the Rust install does", () => {
  assert.equal(rcFile("/bin/zsh", "/h"), "/h/.zshrc");
  assert.equal(rcFile("/usr/bin/bash", "/h"), "/h/.bashrc");
  assert.equal(rcFile("/usr/bin/fish", "/h"), null);
  assert.equal(rcFile("", "/h"), "/h/.profile");
});

// End to end with a fake binary: piped stdin is not a TTY.
function setupRun(args) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "sleepmaxxing-npm-"));
  const fake = path.join(home, "fake-bin");
  fs.writeFileSync(fake, `#!/bin/sh\necho "fake $*" > "${home}/ran"\n`, { mode: 0o755 });
  const r = spawnSync(process.execPath, [BIN, ...args], {
    input: "",
    encoding: "utf8",
    env: { PATH: process.env.PATH, HOME: home, SHELL: "/bin/zsh", SLEEPMAXXING_BINARY: fake },
  });
  return { home, r };
}

test("without a TTY and without --yes, setup refuses and changes nothing", () => {
  const { home, r } = setupRun([]);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /--yes/);
  assert.ok(!fs.existsSync(path.join(home, ".local")));
  assert.ok(!fs.existsSync(path.join(home, "ran")));
});

test("with --yes, setup copies the binary and runs install --write-rc", () => {
  const { home, r } = setupRun(["--yes"]);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /\.zshrc/);
  assert.match(r.stdout, /uninstall/);
  assert.ok(fs.existsSync(path.join(home, ".local", "bin", "sleepmaxxing")));
  assert.equal(fs.readFileSync(path.join(home, "ran"), "utf8"), "fake install --write-rc\n");
});

test("arguments pass straight through to the binary", () => {
  const { home, r } = setupRun(["status", "--json"]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(fs.readFileSync(path.join(home, "ran"), "utf8"), "fake status --json\n");
  assert.ok(!fs.existsSync(path.join(home, ".local")));
});
