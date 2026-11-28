//! Codex (https://github.com/openai/codex) support: the same wrapper, with
//! Codex's own session file in place of Claude's hooks and screen rules.
//!
//! Codex writes every session to `$CODEX_HOME/sessions/YYYY/MM/DD/
//! rollout-<time>-<id>.jsonl`. Its first line (`session_meta`) names the
//! session id and working directory; a turn shows as `task_started` and ends
//! with `task_complete` (or `turn_aborted` when interrupted). That is enough
//! to tell busy from idle and what to resume, without hooks: Codex only runs
//! hooks the user has trusted by hash, so the wrapper can't add its own.

use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde_json::Value;

/// `codex <command>` subcommands that never start an interactive session.
/// `resume` is missing on purpose: it does, and is wrapped.
const SUBCOMMANDS: &[&str] = &[
    "agents", "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server", "remote-control",
    "app", "completion", "update", "doctor", "sandbox", "debug", "apply", "a", "queue", "archive", "delete",
    "migrate-rollouts", "migrate-nfs-db", "unarchive", "fork", "cloud", "exec-server", "features", "help",
];
/// Options that take the next argument (from `codex --help`, 0.172).
const VALUE_FLAGS: &[&str] = &[
    "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env", "-i", "--image",
    "-m", "--model", "--local-provider", "-p", "--profile", "-s", "--sandbox", "-C", "--cd", "--add-dir",
    "-a", "--ask-for-approval",
];
/// How much of a session file's end to read for the last turn event.
const TAIL_BYTES: u64 = 1 << 20;

/// Interactive sessions only: no subcommand, no `--help`/`--version`.
pub fn wants_wrapping(args: &[String]) -> bool {
    if args.iter().any(|a| matches!(a.as_str(), "-h" | "--help" | "-V" | "--version")) {
        return false;
    }
    first_positional(args).is_none_or(|a| !SUBCOMMANDS.contains(&a))
}

fn first_positional(args: &[String]) -> Option<&str> {
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--" {
            return args.get(i + 1).map(String::as_str);
        }
        if !a.starts_with('-') {
            return Some(a);
        }
        i += if VALUE_FLAGS.contains(&a) { 2 } else { 1 };
    }
    None
}

/// Options that only make sense when a session starts: a new worktree (on
/// resume it would make another one) and images for the first prompt.
const START_ONLY: &[&str] = &["--worktree", "-i", "--image"];

/// The arguments to resume `id` with: the options as given (model, sandbox,
/// approvals, config), without the prompt, an earlier `resume <id>`, or the
/// start-only options.
pub fn resume_args(args: &[String], id: &str) -> Vec<String> {
    let mut out = vec!["resume".to_string()];
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            break; // only the prompt follows
        }
        if a.starts_with('-') {
            let name = a.split('=').next().unwrap_or(a);
            let keep = !START_ONLY.contains(&name);
            if keep {
                out.push(a.clone());
            }
            if VALUE_FLAGS.contains(&a.as_str()) && !a.contains('=')
                && let Some(v) = args.get(i + 1) {
                    if keep {
                        out.push(v.clone());
                    }
                    i += 1;
                }
        }
        // Positionals are the prompt, or `resume` and its id: both dropped.
        i += 1;
    }
    out.push(id.to_string());
    out
}

/// The id in `codex resume <id>`, if that is how this session was started.
pub fn resumed_id(args: &[String]) -> Option<String> {
    let mut pos = positionals(args);
    (pos.next()? == "resume").then(|| pos.next().map(str::to_string))?
}

/// Where Codex runs: `-C/--cd <dir>` if given, else the wrapper's directory.
pub fn work_dir(args: &[String], cwd: &Path) -> PathBuf {
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let dir = match a.as_str() {
            "-C" | "--cd" => it.next().map(String::as_str),
            _ => a.strip_prefix("--cd="),
        };
        if let Some(d) = dir {
            return cwd.join(d);
        }
    }
    cwd.to_path_buf()
}

fn positionals(args: &[String]) -> impl Iterator<Item = &str> {
    let mut i = 0;
    std::iter::from_fn(move || {
        while i < args.len() {
            let a = args[i].as_str();
            i += if a.starts_with('-') && VALUE_FLAGS.contains(&a) { 2 } else { 1 };
            if !a.starts_with('-') {
                return Some(a);
            }
        }
        None
    })
}

fn codex_home() -> PathBuf {
    std::env::var_os("CODEX_HOME").map(PathBuf::from).unwrap_or_else(|| crate::state::home().join(".codex"))
}

/// The session files that can be this wrapper's Codex conversation, newest
/// first: the one with id `want_id` when resuming a known session (from any
/// directory); else interactive sessions in `cwd`, touched since `since`,
/// whose first user message is one of the prompts on our screen
/// (`screen`: the agent's screen as text). Codex doesn't say which file a
/// process writes, but another Codex's prompt never shows on our screen.
///
/// More than one candidate (two tabs sent the same first prompt) means the
/// wrapper can't tell; the caller then never sleeps the session.
pub fn find_sessions(cwd: &Path, since: SystemTime, want_id: Option<&str>, screen: &str) -> Vec<(PathBuf, String)> {
    let root = codex_home().join("sessions");
    let mut files: Vec<(SystemTime, PathBuf)> = vec![];
    // Day folders are by local start date; a resumed session's can be old,
    // so walk them all but read only files touched since we started.
    for y in fs::read_dir(&root).into_iter().flatten().flatten() {
        for m in fs::read_dir(y.path()).into_iter().flatten().flatten() {
            for d in fs::read_dir(m.path()).into_iter().flatten().flatten() {
                for f in fs::read_dir(d.path()).into_iter().flatten().flatten() {
                    let p = f.path();
                    let Ok(mt) = f.metadata().and_then(|m| m.modified()) else { continue };
                    if p.extension().is_some_and(|e| e == "jsonl") && mt + Duration::from_secs(2) >= since {
                        files.push((mt, p));
                    }
                }
            }
        }
    }
    files.sort_by_key(|f| std::cmp::Reverse(f.0));
    // /tmp and /private/tmp are one directory on macOS.
    let cwd = fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_path_buf());
    files
        .into_iter()
        .filter_map(|(_, p)| {
            let (id, dir, interactive) = session_meta(&p)?;
            let matches = match want_id {
                Some(want) => id == want,
                // Never a `codex exec` run, nor a session created before our
                // user typed anything.
                None => interactive
                    && fs::canonicalize(&dir).unwrap_or_else(|_| dir.into()) == cwd
                    && first_user_message(&p).is_some_and(|m| on_screen(&m, screen)),
            };
            matches.then_some((p, id))
        })
        .collect()
}

/// The first thing the user typed in a session: its first `user` message
/// that isn't Codex's own context (AGENTS.md, `<environment_context>`...).
fn first_user_message(path: &Path) -> Option<String> {
    BufReader::new(File::open(path).ok()?).lines().take(400).map_while(Result::ok).find_map(|l| {
        let v: Value = serde_json::from_str(&l).ok()?;
        let p = &v["payload"];
        if v["type"] != "response_item" || p["type"] != "message" || p["role"] != "user" {
            return None;
        }
        let text = p["content"].as_array()?.iter().find_map(|c| c["text"].as_str())?;
        let t = text.trim_start();
        (!t.starts_with('<') && !t.starts_with("# AGENTS.md")).then(|| text.to_string())
    })
}

/// Whether `message` is the prompt on one of Codex's `› …` lines (the first
/// line of a long prompt is enough; a short draft that merely begins it is not).
fn on_screen(message: &str, screen: &str) -> bool {
    let squash = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let m = squash(message);
    screen.lines().filter_map(|l| l.trim_start().strip_prefix('›')).map(squash).any(|s| {
        !s.is_empty() && m.starts_with(&s) && s.chars().count() >= m.chars().count().min(12)
    })
}

/// id, working directory, and whether it's the interactive TUI (not `codex exec`).
fn session_meta(path: &Path) -> Option<(String, String, bool)> {
    let mut line = String::new();
    BufReader::new(File::open(path).ok()?).read_line(&mut line).ok()?;
    let v: Value = serde_json::from_str(&line).ok()?;
    let p = &v["payload"];
    if v["type"] != "session_meta" {
        return None;
    }
    let interactive = p["originator"].as_str().is_none_or(|o| o == "codex-tui");
    Some((p["id"].as_str()?.to_string(), p["cwd"].as_str()?.to_string(), interactive))
}

/// What the end of a session file says.
#[derive(Debug, Default, PartialEq)]
pub struct Turn {
    /// A turn started and hasn't ended (or no turn event is in reach).
    pub busy: bool,
    /// Time of the last line, seconds since the epoch.
    pub last_event: f64,
    /// When the last turn started or was interrupted: keys after it may be
    /// unsent text (a turn ending doesn't send what was typed during it).
    pub last_prompt: f64,
}

pub fn last_turn(path: &Path) -> Turn {
    let Ok(mut f) = File::open(path) else { return Turn::default() };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = f.seek(SeekFrom::Start(len.saturating_sub(TAIL_BYTES)));
    // Bytes, not a string: the seek can land inside a UTF-8 character, which
    // would fail the whole read; the cut first line just doesn't parse.
    let mut tail = vec![];
    let _ = f.read_to_end(&mut tail);
    parse_tail(&String::from_utf8_lossy(&tail))
}

fn parse_tail(tail: &str) -> Turn {
    let mut busy = None;
    let (mut last_event, mut last_prompt) = (0.0, 0.0);
    for v in tail.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()) {
        let t = v["timestamp"].as_str().and_then(parse_rfc3339);
        if let Some(t) = t {
            last_event = t;
        }
        match v["payload"]["type"].as_str() {
            Some("task_started") => {
                busy = Some(true);
                last_prompt = t.unwrap_or(last_prompt);
            }
            Some("turn_aborted") => {
                busy = Some(false);
                last_prompt = t.unwrap_or(last_prompt);
            }
            Some("task_complete") => busy = Some(false),
            _ => {}
        }
    }
    // No turn event in the last MB: a huge turn still streaming; stay awake.
    Turn { busy: busy.unwrap_or(true), last_event, last_prompt }
}

/// `2026-11-28T05:16:57.946Z` → seconds since the epoch (UTC only).
fn parse_rfc3339(s: &str) -> Option<f64> {
    let (date, time) = s.strip_suffix('Z')?.split_once('T')?;
    let mut d = date.split('-').map(|x| x.parse::<i64>());
    let (y, m, day) = (d.next()?.ok()?, d.next()?.ok()?, d.next()?.ok()?);
    let mut t = time.split(':');
    let (h, min, sec) = (t.next()?.parse::<i64>().ok()?, t.next()?.parse::<i64>().ok()?, t.next()?.parse::<f64>().ok()?);
    // Days since 1970-01-01 (Howard Hinnant's days_from_civil).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some((days * 86_400 + h * 3600 + min * 60) as f64 + sec)
}

/// The name Codex gave the session (`/rename`, or its own summary).
pub fn thread_name(id: &str) -> Option<String> {
    let text = fs::read_to_string(codex_home().join("session_index.jsonl")).ok()?;
    text.lines().rev().filter_map(|l| serde_json::from_str::<Value>(l).ok()).find_map(|v| {
        (v["id"] == id).then(|| v["thread_name"].as_str().map(str::to_string)).flatten()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn wraps_interactive_sessions_only() {
        assert!(wants_wrapping(&s(&[])));
        assert!(wants_wrapping(&s(&["fix the tests"])));
        assert!(wants_wrapping(&s(&["-m", "gpt-6.1", "--dangerously-bypass-approvals-and-sandbox"])));
        assert!(wants_wrapping(&s(&["resume", "01a2"])));
        assert!(!wants_wrapping(&s(&["exec", "run it"])));
        assert!(!wants_wrapping(&s(&["-c", "model=x", "login"])));
        assert!(!wants_wrapping(&s(&["--version"])));
        // A value that looks like a subcommand is a value, not a subcommand.
        assert!(wants_wrapping(&s(&["-m", "review"])));
    }

    #[test]
    fn resumes_with_the_options_and_without_the_prompt() {
        assert_eq!(
            resume_args(&s(&["-m", "gpt", "--search", "fix it", "-c", "a=b"]), "ID"),
            s(&["resume", "-m", "gpt", "--search", "-c", "a=b", "ID"])
        );
        assert_eq!(resume_args(&s(&["resume", "OLD", "-s", "read-only"]), "NEW"), s(&["resume", "-s", "read-only", "NEW"]));
        assert_eq!(resume_args(&s(&["--model=x", "--", "-not a flag"]), "ID"), s(&["resume", "--model=x", "ID"]));
        // A resume must not make a new worktree or resend the first prompt's images.
        assert_eq!(resume_args(&s(&["--worktree", "-i", "a.png", "--image=b.png", "-m", "x", "go"]), "ID"), s(&["resume", "-m", "x", "ID"]));
    }

    #[test]
    fn knows_a_resumed_session_and_its_directory() {
        assert_eq!(resumed_id(&s(&["-m", "x", "resume", "ABC"])).as_deref(), Some("ABC"));
        assert_eq!(resumed_id(&s(&["resume", "--last"])), None);
        assert_eq!(resumed_id(&s(&["-m", "resume"])), None); // a model named resume
        assert_eq!(resumed_id(&s(&["fix it"])), None);
        let cwd = Path::new("/home/u");
        assert_eq!(work_dir(&s(&["-C", "proj"]), cwd), Path::new("/home/u/proj"));
        assert_eq!(work_dir(&s(&["--cd=/abs"]), cwd), Path::new("/abs"));
        assert_eq!(work_dir(&s(&["go"]), cwd), cwd);
    }

    #[test]
    fn reads_turn_state_from_the_tail() {
        let line = |ts: &str, kind: &str| format!(r#"{{"timestamp":"{ts}","type":"event_msg","payload":{{"type":"{kind}"}}}}"#);
        let done = [line("2026-11-28T05:16:57.946Z", "task_started"), line("2026-11-28T05:16:59.507Z", "task_complete")].join("\n");
        let t = parse_tail(&done);
        assert!(!t.busy);
        assert!((t.last_event - 1_795_843_019.507).abs() < 0.001, "{}", t.last_event);
        assert_eq!(t.last_prompt, 1_795_843_017.946);
        let running = format!("{done}\n{}", line("2026-11-28T05:20:00.000Z", "task_started"));
        assert!(parse_tail(&running).busy);
        assert_eq!(parse_tail(&running).last_prompt, 1_795_843_200.0);
        let aborted = format!("{running}\n{}", line("2026-11-28T05:20:01.000Z", "turn_aborted"));
        assert!(!parse_tail(&aborted).busy);
        // A cut first line and no turn event at all: assume busy.
        assert!(parse_tail("{\"truncated").busy);
    }

    #[test]
    fn matches_a_prompt_shown_on_screen() {
        let screen = "› reply with just: ok\n• ok\n\n› Ask Codex to do anything";
        assert!(on_screen("reply with just: ok", screen));
        assert!(!on_screen("reply with just: PAPA", screen)); // another tab's prompt
        // A long prompt wraps: its first screen line is enough.
        let long = "› run the shell command: sleep 90 and then reply with just the word\n  done, nothing else";
        assert!(on_screen("run the shell command: sleep 90 and then reply with just the word done, nothing else", long));
        // A draft that only begins someone else's prompt is not a match.
        assert!(!on_screen("partial thing to do", "› par"));
        assert!(on_screen("ok", "› ok"));
    }

    #[test]
    fn reads_the_first_user_prompt() {
        let dir = std::env::temp_dir().join(format!("smx-codex-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let f = dir.join("r.jsonl");
        let msg = |role: &str, text: &str| serde_json::json!({"type": "response_item", "payload": {"type": "message", "role": role, "content": [{"type": "input_text", "text": text}]}}).to_string();
        fs::write(&f, [msg("developer", "You are Codex"), msg("user", "# AGENTS.md instructions"), msg("user", "<environment_context>x"), msg("user", "reply with just: ok"), msg("user", "second")].join("\n")).unwrap();
        assert_eq!(first_user_message(&f).as_deref(), Some("reply with just: ok"));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn parses_utc_timestamps() {
        assert_eq!(parse_rfc3339("1970-01-01T00:00:00Z"), Some(0.0));
        assert_eq!(parse_rfc3339("2000-03-01T00:00:00Z"), Some(951_868_800.0));
        assert_eq!(parse_rfc3339("2026-11-28T05:16:57.5Z"), Some(1_795_843_017.5));
        assert_eq!(parse_rfc3339("2026-11-28T05:16:57+01:00"), None);
    }
}
