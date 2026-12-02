//! sleepmaxxing: free the memory of idle Claude Code (and pi) sessions.
//!
//! Invoked through a `claude` or `pi` symlink it is the shim: interactive
//! sessions run under the hibernating wrapper, everything else execs the real
//! program.
//! Invoked as `sleepmaxxing` it is the management CLI.

mod args;
mod codex;
mod detect;
mod draft;
mod cli;
mod compact;
mod herdr;
mod hook;
mod leader;
mod migrate;
mod pi;
mod retry;
mod session;
mod state;
mod stats;

use std::os::unix::process::CommandExt;
use std::path::Path;

const USAGE: &str = "\
sleepmaxxing: free the memory of idle Claude Code, Codex and pi sessions

usage:
  claude [args...]                   via the shim: run Claude, hibernate when idle
  sleepmaxxing run [args...]     same, without the shim
  pi [args...]                       via the `pi` shim: the same for pi sessions
  sleepmaxxing pi [args...]      same, without the shim
  codex [args...]                    via the `codex` shim: the same for Codex sessions
  sleepmaxxing codex [args...]   same, without the shim
  sleepmaxxing status [--json|--watch]  wrapped sessions, their state and memory
  sleepmaxxing sleep <pid|id|pane|--current|all>  hibernate now (if nothing holds it awake)
  sleepmaxxing wake <pid|id|pane|--current|all>   resume a hibernated session
  sleepmaxxing migrate [--dry-run|--confirm] [--only PANE...] [--exclude PANE...]
                                     move claude agents already running in herdr panes under the wrapper
  sleepmaxxing install [--write-rc]  put the `claude` (and `pi`) shims on PATH
  sleepmaxxing uninstall
  sleepmaxxing config            show the effective config
  sleepmaxxing stats             how much memory naps have freed (kept on this machine only)
";

fn shim(args: Vec<String>) -> anyhow::Result<i32> {
    let cfg = state::Config::load();
    let real = args::find_real_claude(cfg.real_claude.as_deref(), args::Wait::ForUpdate)
        .ok_or_else(|| anyhow::anyhow!("sleepmaxxing: real `claude` not found (set real_claude in {})", state::config_path().display()))?;
    if !args::wants_wrapping(&args) {
        let err = retry::exec(std::process::Command::new(&real).arg0("claude").args(&args));
        anyhow::bail!("exec {}: {err}", real.display());
    }
    session::Session::new(session::Agent::Claude, real, args)?.run()
}

fn pi_shim(args: Vec<String>) -> anyhow::Result<i32> {
    let cfg = state::Config::load();
    let real = args::find_real_pi(cfg.real_pi.as_deref(), args::Wait::ForUpdate)
        .ok_or_else(|| anyhow::anyhow!("sleepmaxxing: real `pi` not found (set real_pi in {})", state::config_path().display()))?;
    if !pi::wants_wrapping(&args) {
        let err = retry::exec(std::process::Command::new(&real).arg0("pi").args(&args));
        anyhow::bail!("exec {}: {err}", real.display());
    }
    session::Session::new(session::Agent::Pi, real, args)?.run()
}

fn codex_shim(args: Vec<String>) -> anyhow::Result<i32> {
    let cfg = state::Config::load();
    let real = args::find_real_codex(cfg.real_codex.as_deref(), args::Wait::ForUpdate)
        .ok_or_else(|| anyhow::anyhow!("sleepmaxxing: real `codex` not found (set real_codex in {})", state::config_path().display()))?;
    let tty = unsafe { libc::isatty(0) == 1 && libc::isatty(1) == 1 };
    if !tty || !codex::wants_wrapping(&args) {
        let err = retry::exec(std::process::Command::new(&real).arg0("codex").args(&args));
        anyhow::bail!("exec {}: {err}", real.display());
    }
    session::Session::new(session::Agent::Codex, real, args)?.run()
}

fn main() {
    let mut argv = std::env::args();
    let argv0 = argv.next().unwrap_or_default();
    let rest: Vec<String> = argv.collect();
    let invoked_as = Path::new(&argv0).file_name().and_then(|n| n.to_str()).unwrap_or("");

    // A sleeping session that re-executed itself (session.rs sleep_light),
    // under its own name and arguments so the terminal tab keeps its name.
    let result = if let Some(state) = std::env::var_os(session::ASLEEP_ENV) {
        session::Session::resume_asleep(Path::new(&state))
    } else if invoked_as == "claude" {
        shim(rest)
    } else if invoked_as == "pi" {
        pi_shim(rest)
    } else if invoked_as == "codex" {
        codex_shim(rest)
    } else {
        let (cmd, tail) = rest.split_first().map(|(c, t)| (c.as_str(), t.to_vec())).unwrap_or(("", vec![]));
        match cmd {
            "run" => shim(tail),
            "pi" => pi_shim(tail),
            "codex" => codex_shim(tail),
            "__pty-leader" if !tail.is_empty() => Ok(leader::run(&tail[0], &tail[1..])),
            // The hand-over of sleeping sessions from older versions (before
            // SLEEPMAXXING_ASLEEP). A sleeping session re-executes whatever
            // binary is installed now, so every hand-over form ever shipped
            // must keep working, or an upgrade kills those sessions.
            "__asleep" if tail.len() == 1 => session::Session::resume_asleep(Path::new(&tail[0])),
            "__migrate-later" if tail.len() == 1 => Ok(migrate::run_later(&tail[0])),
            "__detect" => {
                // Debug: classify a screen read from stdin; optional window title arg.
                let mut screen = String::new();
                std::io::Read::read_to_string(&mut std::io::stdin(), &mut screen).ok();
                let d = detect::claude().detect(&screen, tail.first().map(String::as_str).unwrap_or(""));
                println!("{:?} {}", d.state, d.rule.unwrap_or_default());
                Ok(0)
            }
            "hook" if tail.len() == 1 => hook::run(Path::new(&tail[0])).map(|_| 0),
            "status" => cli::status(&tail).map(|_| 0),
            "migrate" => migrate::run(&tail),
            "sleep" => cli::signal(&tail, false).map(|_| 0),
            "wake" => cli::signal(&tail, true).map(|_| 0),
            "install" => cli::install(tail.iter().any(|a| a == "--write-rc")).map(|_| 0),
            "uninstall" => cli::uninstall().map(|_| 0),
            "config" => cli::show_config().map(|_| 0),
            "stats" => {
                stats::show();
                Ok(0)
            }
            "-V" | "--version" | "version" => {
                println!("sleepmaxxing {}", env!("CARGO_PKG_VERSION"));
                Ok(0)
            }
            _ => {
                print!("{USAGE}");
                Ok(if cmd.is_empty() || cmd == "help" || cmd == "-h" || cmd == "--help" { 0 } else { 2 })
            }
        }
    };
    match result {
        Ok(code) => std::process::exit(code),
        Err(e) => {
            eprintln!("sleepmaxxing: {e:#}");
            std::process::exit(1);
        }
    }
}
