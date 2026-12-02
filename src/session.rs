//! The wrapper: runs claude on a PTY we own, proxies the terminal, and swaps
//! claude for a ~2 MB sleep screen when the session has been idle long enough.
//!
//!   awake ──idle + guards pass──▶ SIGTERM claude ──exit──▶ asleep
//!     ▲                                                     │
//!     └── ready (SessionStart + quiet) ◀── waking ◀── input or SIGUSR2
//!
//! Input that wakes the session is held and written to claude once it is
//! ready, so nothing typed during the resume is lost.
//!
//! pi runs under the same wrapper. Its state comes from the extension in
//! pi.rs instead of Claude's hooks and screen rules, and it resumes with
//! `pi --session <file>`.

use std::hash::{Hash, Hasher};
use std::num::NonZeroU16;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result};
use nix::errno::Errno;
use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::pty::{Winsize, openpty};
use nix::sys::signal::{Signal, kill};
use nix::sys::termios::{self, SetArg, Termios};
use nix::sys::wait::{WaitPidFlag, WaitStatus, waitpid};
use nix::unistd::Pid;

use crate::state::{Config, HookState, Status, now};
use crate::pi::{self, PiState};
use crate::{args, compact, detect, draft, herdr, hook};

nix::ioctl_read_bad!(get_winsize, libc::TIOCGWINSZ, Winsize);
nix::ioctl_write_ptr_bad!(set_winsize, libc::TIOCSWINSZ, Winsize);

const TICK: Duration = Duration::from_millis(1000);
/// How often to check whether a resuming claude is ready.
const WAKE_POLL: Duration = Duration::from_millis(50);
/// Output must be quiet this long after SessionStart before replaying input.
const READY_QUIET: Duration = Duration::from_millis(300);
/// Show claude even though it isn't ready yet, in case it is waiting on a
/// dialog the detection rules don't know.
const REVEAL_AFTER: Duration = Duration::from_secs(8);
/// Give up on replaying held input if claude isn't ready by then.
const READY_TIMEOUT: Duration = Duration::from_secs(30);
/// Quiet needed before replaying keys into a wake that was slow (revealed).
const LATE_READY_QUIET: Duration = Duration::from_secs(1);
/// How long typed keys wait behind a dialog the resumed agent opened.
const HOLD_BEHIND_DIALOG: Duration = Duration::from_secs(600);
/// Screen changes closer together than this are one burst of activity.
const BURST_GAP: Duration = Duration::from_secs(5);
const KILL_GRACE: Duration = Duration::from_secs(15);
/// How long a resumed agent has to put the draft back before it is pasted.
const DRAFT_WAIT: Duration = Duration::from_secs(8);
/// How often an awake session samples its tree's RSS, and how long a sample
/// counts toward the "freed N MB" figure.
const RSS_SAMPLE_EVERY: Duration = Duration::from_secs(30);
const RSS_PEAK_KEEP: Duration = Duration::from_secs(120);
/// A replayed Enter for a resumed Codex: not before this long after the text...
const CODEX_ENTER_MIN: Duration = Duration::from_secs(2);
/// ...and this long after it last looked busy or still resuming...
const CODEX_ENTER_QUIET: Duration = Duration::from_millis(700);
/// ...and at the latest after this.
const CODEX_ENTER_MAX: Duration = Duration::from_secs(20);

/// Keys from a replayed Enter on, held until a resumed Codex can take them.
struct CodexEnter {
    rest: Vec<u8>,
    since: Instant,
    busy_seen: Instant,
}
/// Turn off the terminal modes claude may have left on: kitty keyboard,
/// bracketed paste, mouse and focus reporting, alternate screen; show the cursor.
const RESET_MODES: &str = "\x1b[<u\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1004l\x1b[?1049l\x1b[?25h\x1b[0m";
/// RESET_MODES without leaving the alternate screen: when the main screen is
/// showing, `?1049l` would still restore a stale saved cursor.
const RESET_INPUT_MODES: &str = "\x1b[<u\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1004l\x1b[?25h\x1b[0m";
/// The modes while asleep: plain keys, but pastes stay bracketed (a
/// multi-line paste is one paste, its newlines don't each submit). The frame
/// sits on the alternate screen, as the agent's own UI did, so the shell's
/// screen and scrollback stay untouched; mouse reports (SGR) are on so a
/// scroll of the wheel can wake it.
// Mouse modes exclude each other: turning 1002/1003 off after 1000 turns it off too.
const SLEEP_MODES: &str = "\x1b[<u\x1b[?1049h\x1b[?2004h\x1b[?1002l\x1b[?1003l\x1b[?1004l\x1b[?1000h\x1b[?1006h\x1b[?25h\x1b[0m";
const PASTE_START: &[u8] = b"\x1b[200~";
const PASTE_END: &[u8] = b"\x1b[201~";

/// Keys that only wake a sleeping session: replayed, Enter would send the
/// draft that comes back, Ctrl-C would clear it, Esc does nothing useful.
fn only_wakes(keys: &[u8]) -> bool {
    matches!(keys, b"\r" | b"\n" | b"\x03" | b"\x1b")
}

/// Cursor position reports (`ESC [ row ; col R`), the terminal's answer to a
/// query the agent sent; with the other reports, not something typed.
fn without_cursor_reports(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    let mut i = 0;
    while i < data.len() {
        let rest = &data[i..];
        if rest.starts_with(b"\x1b[") {
            let body = rest[2..].iter().take_while(|b| b.is_ascii_digit() || **b == b';').count();
            if body > 0 && rest.get(2 + body) == Some(&b'R') && rest[2..2 + body].contains(&b';') {
                i += 3 + body;
                continue;
            }
        }
        out.push(data[i]);
        i += 1;
    }
    out
}

/// Input without mouse reports (SGR `ESC [ < b ; x ; y M/m`, or X10
/// `ESC [ M b x y`), and whether any of them should wake a sleeping session:
/// the scroll wheel or a button press (a click or tap), not a release.
fn split_mouse(data: &[u8]) -> (Vec<u8>, bool) {
    let (mut out, mut wheel) = (Vec::with_capacity(data.len()), false);
    let mut i = 0;
    while i < data.len() {
        let rest = &data[i..];
        if rest.starts_with(b"\x1b[<") {
            let end = rest.iter().position(|b| *b == b'M' || *b == b'm');
            if let Some(e) = end
                && rest[3..e].iter().all(|b| b.is_ascii_digit() || *b == b';')
            {
                let button: u32 = std::str::from_utf8(&rest[3..e]).ok().and_then(|s| s.split(';').next()?.parse().ok()).unwrap_or(0);
                let press = rest[e] == b'M' && button & 32 == 0; // not a release, not motion
                wheel |= button & 64 != 0 || press;
                i += e + 1;
                continue;
            }
        } else if rest.starts_with(b"\x1b[M") && rest.len() >= 6 {
            let b = rest[3].wrapping_sub(32);
            wheel |= b & 64 != 0 || (b & 3 != 3 && b & 32 == 0); // wheel, or a press (3 = release)
            i += 6;
            continue;
        }
        out.push(data[i]);
        i += 1;
    }
    (out, wheel)
}

/// Whether input holds text that could sit unsent in a prompt: printable
/// characters outside escape sequences (not Esc, arrows, Ctrl-C, Enter).
fn has_text(data: &[u8]) -> bool {
    let data = without_cursor_reports(&without_terminal_reports(data));
    let mut i = 0;
    while i < data.len() {
        match data[i] {
            0x1b => {
                // CSI `ESC [ … final` or SS3 `ESC O x`; a lone Esc is a key.
                let rest = &data[i + 1..];
                i += match rest.first() {
                    Some(b'[') => 2 + rest[1..].iter().position(|b| (0x40..=0x7e).contains(b)).map_or(rest.len() - 1, |p| p + 1),
                    Some(b'O') => 3,
                    _ => 1,
                };
            }
            b if b >= 0x20 && b != 0x7f => return true,
            _ => i += 1,
        }
    }
    false
}

/// Whether input is something the user typed, not only terminal replies.
fn is_typed(data: &[u8]) -> bool {
    !without_cursor_reports(&without_terminal_reports(data)).is_empty()
}

/// Input the terminal generates on its own: focus in and out. It must not
/// count as a keystroke (or the session wakes when its pane is focused).
fn without_terminal_reports(data: &[u8]) -> Vec<u8> {
    // Replies the terminal sends on its own are not keypresses: focus in/out,
    // light/dark reports (CSI ? 997 ; n n), other CSI ? / CSI > replies
    // (DSR, DA, DECRQM, kitty keyboard flags), and OSC/DCS/APC strings
    // (color queries, XTVERSION). A theme change must not wake every session.
    let mut out = Vec::with_capacity(data.len());
    let mut i = 0;
    while i < data.len() {
        let rest = &data[i..];
        if rest.starts_with(b"\x1b[I") || rest.starts_with(b"\x1b[O") {
            i += 3;
        } else if rest.len() > 2 && rest[0] == 0x1b && rest[1] == b'[' && (rest[2] == b'?' || rest[2] == b'>') {
            let end = rest[3..].iter().position(|b| (0x40..=0x7e).contains(b));
            i += end.map_or(rest.len(), |e| 3 + e + 1);
        } else if rest.len() > 1 && rest[0] == 0x1b && matches!(rest[1], b']' | b'P' | b'_') {
            let mut j = 2;
            while j < rest.len() && rest[j] != 0x07 && !rest[j..].starts_with(b"\x1b\\") {
                j += 1;
            }
            i += if j >= rest.len() { j } else if rest[j] == 0x07 { j + 1 } else { j + 2 };
        } else {
            out.push(data[i]);
            i += 1;
        }
    }
    out
}

#[cfg(test)]
mod report_tests {
    use super::without_terminal_reports as f;
    #[test]
    fn drops_reports_keeps_keys() {
        assert!(f(b"\x1b[?997;1n").is_empty());
        assert!(f(b"\x1b[?997;2n\x1b[I").is_empty());
        assert!(f(b"\x1b]11;rgb:fdfd/f6f6/e3e3\x1b\\").is_empty());
        assert!(f(b"\x1b]10;rgb:5858/6e6e/7575\x07").is_empty());
        assert!(f(b"\x1b[?1;2c\x1b[>1;10;0c").is_empty());
        assert_eq!(f(b"\x1b[?997;1na"), b"a");
        assert_eq!(f(b"\x1b[A"), b"\x1b[A");
        assert_eq!(f(b"\r"), b"\r");
        assert_eq!(f(b"\x1b"), b"\x1b");
    }
}

/// Keeps the window title claude sets (OSC 0/2); vt100 reports it by callback.
#[derive(Default)]
struct TitleCb {
    title: String,
}

impl vt100::Callbacks for TitleCb {
    fn set_window_title(&mut self, _: &mut vt100::Screen, title: &[u8]) {
        self.title = String::from_utf8_lossy(title).into_owned();
    }
}

fn nz(n: u16) -> NonZeroU16 {
    NonZeroU16::new(n).unwrap_or(NonZeroU16::MIN)
}

fn new_parser(ws: &Winsize) -> vt100::Parser<TitleCb> {
    vt100::Parser::new_with_callbacks(nz(ws.ws_row), nz(ws.ws_col), 0, TitleCb::default())
}

/// The program the wrapper runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Agent {
    Claude,
    Pi,
    Codex,
}

impl Agent {
    pub fn name(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Pi => "pi",
            Agent::Codex => "codex",
        }
    }
}

struct Signals {
    winch: Arc<AtomicBool>,
    chld: Arc<AtomicBool>,
    term: Arc<AtomicBool>,
    sleep_now: Arc<AtomicBool>,
    wake_now: Arc<AtomicBool>,
    tstp: Arc<AtomicBool>,
    pipe: UnixStream,
}

impl Signals {
    fn install() -> Result<Self> {
        let (rx, tx) = UnixStream::pair()?;
        rx.set_nonblocking(true)?;
        tx.set_nonblocking(true)?;
        let flag = |sigs: &[i32]| -> Result<Arc<AtomicBool>> {
            let f = Arc::new(AtomicBool::new(false));
            for &s in sigs {
                signal_hook::flag::register(s, f.clone())?;
                signal_hook::low_level::pipe::register(s, tx.try_clone()?)?;
            }
            Ok(f)
        };
        Ok(Self {
            winch: flag(&[libc::SIGWINCH])?,
            chld: flag(&[libc::SIGCHLD])?,
            // Any of these would otherwise kill us with the terminal still raw.
            term: flag(&[libc::SIGTERM, libc::SIGHUP, libc::SIGINT, libc::SIGQUIT])?,
            sleep_now: flag(&[libc::SIGUSR1])?,
            wake_now: flag(&[libc::SIGUSR2])?,
            tstp: flag(&[libc::SIGTSTP])?,
            pipe: rx,
        })
    }

    fn drain(&self) {
        let mut buf = [0u8; 64];
        while nix::unistd::read(self.pipe.as_raw_fd(), &mut buf).is_ok_and(|n| n > 0) {}
    }
}

fn take(f: &AtomicBool) -> bool {
    f.swap(false, Ordering::SeqCst)
}

struct Child {
    /// The PTY leader (our direct child).
    pid: Pid,
    /// claude itself, the leader's child; looked up once it exists.
    claude: Option<Pid>,
    master: OwnedFd,
    /// Set once we asked it to exit for hibernation.
    stopping_since: Option<Instant>,
}

struct Waking {
    since: Instant,
    starts_before: u64,
    held_input: Vec<u8>,
    /// claude's output while it starts up and the held input is replayed.
    /// Shown in one go once it is ready, instead of the startup flicker and
    /// the input being retyped.
    output: Vec<u8>,
    /// claude's screen is showing: it wanted something from the user first.
    revealed: bool,
    /// Where typing goes in the frozen frame's prompt box (row, column), so
    /// keys typed while it wakes show there instead of in the badge.
    box_at: Option<(u16, u16)>,
}

pub struct Session {
    agent: Agent,
    real: PathBuf,
    args: Vec<String>,
    exe: String,
    me: u32,
    cwd: PathBuf,
    track_timers: bool,
    orig_termios: Termios,
    parser: vt100::Parser<TitleCb>,
    child: Option<Child>,
    waking: Option<Waking>,
    asleep: bool,
    last_activity: Instant,
    /// `last_activity` before the latest burst of screen changes, and when
    /// the screen last changed.
    prev_activity: Instant,
    last_change: Instant,
    /// The compaction (its PreCompact time) already accounted for.
    compact_seen: f64,
    last_output: Instant,
    screen_hash: u64,
    /// When the user last typed; compared with the last submitted prompt to
    /// tell whether text may be sitting unsent in the prompt box.
    last_input_at: f64,
    status: Status,
    cfg: Config,
    /// While asleep: when to compact the conversation, the compaction
    /// running now (with its lock), and when it finished.
    compact_plan: Option<compact::Plan>,
    compactor: Option<(std::process::Child, std::fs::File)>,
    compacted_at: Option<f64>,
    /// The permission mode to wake in, read when it went to sleep.
    resume_mode: Option<String>,
    /// pi: the session file and working directory to resume, read when it
    /// went to sleep, and the last activity the extension reported.
    pi_resume: Option<(String, PathBuf)>,
    pi_seen_event: f64,
    /// Unsent text the prompt held when the session went to sleep: shown on
    /// the sleep screen and put back on wake.
    draft: Option<String>,
    /// Codex: its session file and id once found, when the first codex was
    /// started (the file is the one written since), and the last event seen.
    codex_session: Option<(PathBuf, String)>,
    started_at: SystemTime,
    codex_seen_event: f64,
    /// Codex: another wrapped Codex shared this directory, so which session
    /// file is ours can't be told apart: never sleep.
    codex_ambiguous: bool,
    /// Claude: processes running background commands, remembered by pid so
    /// one that `exec`s (and loses its shell-snapshot argv) still holds.
    tool_pids: Vec<i32>,
    bg_seen: f64,
    /// Keys typed while the agent was exiting to sleep: they wake it again.
    pending_input: Vec<u8>,
    /// Codex: a replayed Enter (and what followed it) waiting for Codex to settle.
    codex_enter: Option<CodexEnter>,
    /// The path we were started through (argv[0], or its PATH match): the
    /// sleep re-exec goes through it to keep the process's name.
    invoked: Option<PathBuf>,
    /// The awake tree's largest recent RSS (when, KB), for the badge's figure;
    /// and when it was last sampled.
    rss_peak: (Instant, u64),
    rss_sampled: Instant,
    /// When the user last typed text (not just Esc, arrows or Ctrl-C): for
    /// Codex, what could be unsent in its prompt.
    last_text_at: f64,
}

/// Names the state file a sleeping session hands to the process it becomes.
pub const ASLEEP_ENV: &str = "SLEEPMAXXING_ASLEEP";

/// What a sleeping session hands to the fresh process it becomes.
#[derive(Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
struct AsleepState {
    agent: String,
    real: PathBuf,
    args: Vec<String>,
    termios: Vec<u8>,
    screen: Vec<u8>,
    rows: u16,
    cols: u16,
    title: String,
    track_timers: bool,
    status: Status,
    compact_plan: Option<compact::Plan>,
    compacted_at: Option<f64>,
    resume_mode: Option<String>,
    pi_resume: Option<(String, PathBuf)>,
    draft: Option<String>,
    codex_session: Option<(PathBuf, String)>,
    codex_ambiguous: bool,
    last_input_at: f64,
    last_text_at: f64,
    compact_seen: f64,
    pi_seen_event: f64,
    codex_seen_event: f64,
    bg_seen: f64,
    invoked: Option<PathBuf>,
}

impl AsleepState {
    fn path(pid: u32) -> PathBuf {
        crate::state::runtime_dir().join(format!("{pid}.asleep.json"))
    }
}

/// The file this process was started through: argv[0] if it is a path, else
/// the first match on PATH.
fn invoked_path() -> Option<PathBuf> {
    let argv0 = PathBuf::from(std::env::args_os().next()?);
    if argv0.components().count() > 1 {
        let abs = if argv0.is_absolute() { argv0 } else { std::env::current_dir().ok()?.join(argv0) };
        return abs.exists().then_some(abs);
    }
    std::env::split_paths(&std::env::var_os("PATH")?).map(|d| d.join(&argv0)).find(|p| p.is_file())
}

/// The signals that end or stop us, held across the sleep re-exec.
fn exit_signals() -> nix::sys::signal::SigSet {
    use nix::sys::signal::Signal::*;
    let mut set = nix::sys::signal::SigSet::empty();
    for s in [SIGTERM, SIGINT, SIGQUIT, SIGHUP, SIGTSTP] {
        set.add(s);
    }
    set
}

/// A usable line-mode terminal when the original settings are lost.
fn sane_tty() {
    use nix::sys::termios::{InputFlags as I, LocalFlags as L, OutputFlags as O};
    if let Ok(mut t) = termios::tcgetattr(stdin()) {
        t.local_flags |= L::ICANON | L::ECHO | L::ECHOE | L::ECHOK | L::ISIG | L::IEXTEN;
        t.input_flags |= I::ICRNL | I::IXON | I::BRKINT;
        t.output_flags |= O::OPOST | O::ONLCR;
        let _ = termios::tcsetattr(stdin(), SetArg::TCSANOW, &t);
    }
}

/// The terminal settings to restore on exit, as bytes for the next process.
fn termios_bytes(t: &Termios) -> Vec<u8> {
    let raw: libc::termios = t.clone().into();
    unsafe { std::slice::from_raw_parts((&raw as *const libc::termios).cast::<u8>(), std::mem::size_of::<libc::termios>()) }.to_vec()
}

fn termios_from_bytes(b: &[u8]) -> Option<Termios> {
    if b.len() != std::mem::size_of::<libc::termios>() {
        return None;
    }
    let mut raw: libc::termios = unsafe { std::mem::zeroed() };
    unsafe { std::ptr::copy_nonoverlapping(b.as_ptr(), (&mut raw as *mut libc::termios).cast::<u8>(), b.len()) };
    Some(Termios::from(raw))
}

fn stdin() -> BorrowedFd<'static> {
    unsafe { BorrowedFd::borrow_raw(0) }
}

fn write_all(fd: RawFd, mut data: &[u8]) {
    while !data.is_empty() {
        match nix::unistd::write(unsafe { BorrowedFd::borrow_raw(fd) }, data) {
            Ok(n) => data = &data[n..],
            Err(Errno::EAGAIN | Errno::EINTR) => {
                let mut fds = [PollFd::new(unsafe { BorrowedFd::borrow_raw(fd) }, PollFlags::POLLOUT)];
                let _ = poll(&mut fds, PollTimeout::from(100u16));
            }
            Err(_) => return,
        }
    }
}

fn out(data: &[u8]) {
    write_all(1, data);
}

fn winsize() -> Winsize {
    let mut ws = Winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 };
    unsafe {
        let _ = get_winsize(0, &mut ws);
    }
    ws
}

/// RSS of `root` and everything under it: the agent plus its MCP servers
/// and helpers, all of which stop when it does.
fn tree_rss_kb(root: Pid) -> u64 {
    let Ok(o) = Command::new("ps").args(["-A", "-o", "pid=,ppid=,rss="]).output() else { return 0 };
    let procs: Vec<(i32, i32, u64)> = String::from_utf8_lossy(&o.stdout)
        .lines()
        .filter_map(|l| {
            let mut f = l.split_whitespace().map(|x| x.parse::<i64>().ok());
            Some((f.next()?? as i32, f.next()?? as i32, f.next()?? as u64))
        })
        .collect();
    sum_tree(&procs, root.as_raw())
}

fn sum_tree(procs: &[(i32, i32, u64)], root: i32) -> u64 {
    let mut total = 0;
    let mut stack = vec![root];
    while let Some(p) = stack.pop() {
        for &(pid, ppid, rss) in procs {
            if pid == p {
                total += rss;
            }
            if ppid == p && pid != p {
                stack.push(pid);
            }
        }
    }
    total
}

fn child_of(parent: Pid) -> Option<Pid> {
    let o = Command::new("ps").args(["-A", "-o", "pid=,ppid="]).output().ok()?;
    String::from_utf8_lossy(&o.stdout).lines().find_map(|l| {
        let mut it = l.split_whitespace();
        let (pid, ppid) = (it.next()?, it.next()?);
        (ppid == parent.to_string()).then(|| pid.parse().ok().map(Pid::from_raw)).flatten()
    })
}

/// Background Bash/Monitor commands run as `bash -c source
/// .../shell-snapshots/...` under claude; MCP servers do not.
pub(crate) fn has_tool_processes(pid: Pid) -> bool {
    !tool_children(pid, None).is_empty()
}

/// Direct children of `parent` that run tool commands: those whose argv shows
/// Claude's shell snapshot, plus (with `born_after`) any started since then,
/// since a command that `exec`s replaces that argv within milliseconds.
fn tool_children(parent: Pid, born_after: Option<f64>) -> Vec<i32> {
    let Ok(o) = Command::new("ps").args(["-A", "-o", "pid=,ppid=,etime=,args="]).output() else { return vec![] };
    parse_tool_children(&String::from_utf8_lossy(&o.stdout), parent.as_raw(), born_after, now())
}

fn parse_tool_children(ps: &str, parent: i32, born_after: Option<f64>, now: f64) -> Vec<i32> {
    ps.lines()
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            let (pid, ppid, etime) = (f.next()?.parse::<i32>().ok()?, f.next()?.parse::<i32>().ok()?, f.next()?);
            let args: Vec<&str> = f.collect();
            if ppid != parent {
                return None;
            }
            let snapshot = args.iter().any(|a| a.contains("shell-snapshots"));
            // ps rounds the start down to the second: allow 2 s of slack.
            let fresh = born_after.is_some_and(|t| etime_secs(etime).is_some_and(|e| now - e >= t - 2.0));
            (snapshot || fresh).then_some(pid)
        })
        .collect()
}

/// `ps` etime, `[[dd-]hh:]mm:ss`, in seconds.
fn etime_secs(s: &str) -> Option<f64> {
    let (days, rest) = s.split_once('-').map_or((0.0, s), |(d, r)| (d.parse().unwrap_or(0.0), r));
    let secs = rest.split(':').try_fold(0.0, |acc, p| p.parse::<f64>().ok().map(|v| acc * 60.0 + v))?;
    Some(days * 86_400.0 + secs)
}

/// SIGKILL the agent's process group and the leader's: the leader starts the
/// agent in a group of its own, where the agent's children are too, and a
/// child that ignores the hangup would outlive a kill of the leader alone.
fn kill_tree(leader: Pid, agent: Option<Pid>) {
    let agent = agent.or_else(|| child_of(leader));
    if let Some(a) = agent {
        let _ = nix::sys::signal::killpg(a, Signal::SIGKILL);
    }
    let _ = nix::sys::signal::killpg(leader, Signal::SIGKILL);
    let _ = kill(leader, Signal::SIGKILL);
}

fn is_home(dir: &std::path::Path) -> bool {
    let home = crate::state::home();
    let canon = |p: &std::path::Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    canon(dir) == canon(&home)
}

fn alive(pid: i32) -> bool {
    kill(Pid::from_raw(pid), None).is_ok()
}

impl Session {
    pub fn new(agent: Agent, real: PathBuf, args: Vec<String>) -> Result<Self> {
        let ws = winsize();
        let exe = std::env::current_exe()?.canonicalize()?.to_string_lossy().into_owned();
        let me = std::process::id();
        let cwd = std::env::current_dir().unwrap_or_default();
        Ok(Self {
            track_timers: agent == Agent::Claude && !args::has_own_settings(&args),
            agent,
            real,
            args,
            exe,
            me,
            orig_termios: termios::tcgetattr(stdin()).context("stdin is not a terminal")?,
            parser: new_parser(&ws),
            child: None,
            waking: None,
            asleep: false,
            last_activity: Instant::now(),
            prev_activity: Instant::now(),
            last_change: Instant::now(),
            compact_seen: 0.0,
            last_output: Instant::now(),
            screen_hash: 0,
            last_input_at: 0.0,
            status: Status {
                pid: me,
                agent: agent.name().into(),
                cwd: cwd.to_string_lossy().into_owned(),
                since: now(),
                herdr_pane: herdr::pane(),
                ..Default::default()
            },
            cwd,
            cfg: Config::load(),
            compact_plan: None,
            compactor: None,
            compacted_at: None,
            resume_mode: None,
            pi_resume: None,
            pi_seen_event: 0.0,
            draft: None,
            codex_session: None,
            started_at: SystemTime::now(),
            codex_seen_event: 0.0,
            codex_ambiguous: false,
            tool_pids: vec![],
            bg_seen: 0.0,
            pending_input: vec![],
            codex_enter: None,
            invoked: invoked_path(),
            rss_peak: (Instant::now(), 0),
            rss_sampled: Instant::now(),
            last_text_at: 0.0,
        })
    }

    fn pi_state(&self) -> PiState {
        PiState::load(&PiState::path(self.me))
    }

    fn hooks(&self) -> HookState {
        HookState::load(&HookState::path(self.me))
    }

    fn raw_mode(&self) {
        let mut raw = self.orig_termios.clone();
        termios::cfmakeraw(&mut raw);
        let _ = termios::tcsetattr(stdin(), SetArg::TCSANOW, &raw);
    }

    fn cooked_mode(&self) {
        let _ = termios::tcsetattr(stdin(), SetArg::TCSANOW, &self.orig_termios);
    }

    fn spawn(&mut self, claude_args: &[String], cwd: Option<&std::path::Path>) -> Result<()> {
        let ws = winsize();
        let pty = openpty(Some(&ws), None)?;
        // Only the leader may hold the PTY: with our master fd inherited, the
        // agent would live on after we die (kill -9) instead of getting SIGHUP.
        for fd in [pty.master.as_raw_fd(), pty.slave.as_raw_fd()] {
            nix::fcntl::fcntl(fd, nix::fcntl::FcntlArg::F_SETFD(nix::fcntl::FdFlag::FD_CLOEXEC))?;
        }
        let mut argv: Vec<String> = vec![];
        if self.track_timers {
            argv.push("--settings".into());
            argv.push(hook::settings_json(&self.exe, &HookState::path(self.me)));
        }
        match self.agent {
            Agent::Pi => {
                // Explicit -e paths load even with --no-extensions.
                argv.push("-e".into());
                argv.push(pi::extension_path().to_string_lossy().into_owned());
            }
            Agent::Claude => {
                // Reports the prompt draft and puts it back on resume.
                argv.push("--plugin-dir".into());
                argv.push(draft::claude_mod_dir().to_string_lossy().into_owned());
            }
            Agent::Codex => {}
        }
        argv.extend_from_slice(claude_args);
        self.pending_input.clear();
        self.codex_enter = None;
        // A report is this process's: never one left by the one before.
        let _ = std::fs::remove_file(draft::out_path(self.me));
        let slave = pty.slave;
        // A leader process owns the PTY session and runs claude beneath it;
        // see leader.rs for why claude cannot lead the session itself.
        let mut cmd = Command::new(&self.exe);
        cmd.arg("__pty-leader")
            .arg(&self.real)
            .args(&argv)
            .stdin(slave.try_clone()?)
            .stdout(slave.try_clone()?)
            .stderr(slave.try_clone()?)
            .env("SLEEPMAXXING_PID", self.me.to_string())
            .env("SLEEPMAXXING_ARG0", self.agent.name());
        if self.agent == Agent::Pi {
            cmd.env(pi::STATE_ENV, PiState::path(self.me));
        }
        cmd.env(draft::OUT_ENV, draft::out_path(self.me)).env_remove(draft::IN_ENV);
        if draft::in_path(self.me).exists() {
            cmd.env(draft::IN_ENV, draft::in_path(self.me));
        }
        if let Some(dir) = cwd.filter(|d| d.is_dir()) {
            cmd.current_dir(dir);
        }
        unsafe {
            cmd.pre_exec(|| {
                nix::unistd::setsid()?;
                if libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = crate::retry::spawn_now(&mut cmd).with_context(|| format!("starting {}", self.real.display()))?;
        drop(slave);
        nix::fcntl::fcntl(pty.master.as_raw_fd(), nix::fcntl::FcntlArg::F_SETFL(nix::fcntl::OFlag::O_NONBLOCK))?;
        self.parser = new_parser(&ws);
        self.child = Some(Child { pid: Pid::from_raw(child.id() as i32), claude: None, master: pty.master, stopping_since: None });
        self.status.child_pid = None;
        Ok(())
    }

    pub fn run(mut self) -> Result<i32> {
        let signals = Signals::install()?;
        if self.agent == Agent::Claude {
            detect::refresh_in_background();
        }
        self.raw_mode();
        let first_args = self.args.clone();
        if let Err(e) = self.spawn(&first_args, None) {
            self.cooked_mode();
            return Err(e);
        }
        let code = self.event_loop(&signals);
        Ok(self.finish(code))
    }

    fn finish(&mut self, code: i32) -> i32 {
        // Mouse reports still in flight would land in the shell as text.
        let _ = termios::tcflush(stdin(), termios::FlushArg::TCIFLUSH);
        out(self.leave_modes().as_bytes());
        self.cooked_mode();
        crate::state::cleanup(self.me);
        code
    }

    fn event_loop(&mut self, signals: &Signals) -> i32 {
        let mut buf = vec![0u8; 64 * 1024];
        let mut last_tick = Instant::now();
        loop {
            let master_fd = self.child.as_ref().map(|c| c.master.as_raw_fd());
            let mut fds = vec![
                PollFd::new(stdin(), PollFlags::POLLIN),
                PollFd::new(signals.pipe.as_fd(), PollFlags::POLLIN),
            ];
            if let Some(fd) = master_fd {
                fds.push(PollFd::new(unsafe { BorrowedFd::borrow_raw(fd) }, PollFlags::POLLIN));
            }
            let timeout = if self.waking.is_some() || self.codex_enter.is_some() { WAKE_POLL } else { TICK };
            let _ = poll(&mut fds, PollTimeout::from(timeout.as_millis() as u16));
            let ready = |i: usize| fds.get(i).and_then(|f| f.revents()).is_some_and(|r| !r.is_empty());
            let (stdin_ready, sig_ready, master_ready) = (ready(0), ready(1), ready(2));
            drop(fds);

            if sig_ready {
                signals.drain();
            }
            if master_ready {
                self.pump_output(&mut buf);
            }
            if stdin_ready {
                match nix::unistd::read(0, &mut buf) {
                    Ok(0) | Err(Errno::EIO) => return self.shutdown(Signal::SIGHUP),
                    Ok(n) => self.on_input(&buf[..n]),
                    Err(_) => {}
                }
            }
            if take(&signals.winch) {
                self.resize();
            }
            if take(&signals.term) {
                return self.shutdown(Signal::SIGTERM);
            }
            if take(&signals.chld)
                && let Some(code) = self.reap() {
                    return code;
                }
            if take(&signals.tstp) {
                self.stop_self();
            }
            if take(&signals.wake_now) && self.asleep {
                self.wake(vec![]);
            }
            if take(&signals.sleep_now) {
                self.try_hibernate(true);
            }
            if self.waking.is_some() {
                self.check_ready();
            }
            if self.codex_enter.is_some() && self.waking.is_none() {
                self.drive_codex_enter();
            }
            if last_tick.elapsed() >= TICK {
                last_tick = Instant::now();
                self.tick();
            }
        }
    }

    fn pump_output(&mut self, buf: &mut [u8]) {
        let Some(child) = &self.child else { return };
        let (fd, stopping) = (child.master.as_raw_fd(), child.stopping_since.is_some());
        loop {
            match nix::unistd::read(fd, buf) {
                Ok(0) | Err(_) => return, // EAGAIN, or EIO once claude exits
                Ok(n) => {
                    self.last_output = Instant::now();
                    if stopping {
                        continue; // claude's goodbye text; the sleep screen replaces it
                    }
                    self.parser.process(&buf[..n]);
                    match &mut self.waking {
                        Some(w) if !w.revealed => w.output.extend_from_slice(&buf[..n]),
                        _ => out(&buf[..n]),
                    }
                }
            }
        }
    }

    /// Stop holding claude's output back: clear the resume screen and show
    /// everything claude drew since it started.
    fn reveal(&mut self) {
        if let Some(w) = &mut self.waking
            && !w.revealed {
                w.revealed = true;
                // Off the sleep screen and its modes first (alternate screen,
                // mouse, bracketed paste): the agent's own startup output then
                // sets whatever it wants, and a failed resume's error lands
                // on the main screen, where it stays after we exit.
                out(b"\x1b[?1000l\x1b[?1006l\x1b[?2004l\x1b[?1049l\x1b[2J\x1b[H");
                out(&std::mem::take(&mut w.output));
                herdr::mark_awake(self.agent.name());
            }
    }

    fn on_input(&mut self, data: &[u8]) {
        if self.asleep {
            let (keys, wheel) = split_mouse(&without_terminal_reports(data));
            if keys == b"\x1a" {
                self.stop_self(); // Ctrl-Z: back to the shell, still asleep
            } else if !keys.is_empty() {
                self.wake(if only_wakes(&keys) { vec![] } else { keys });
            } else if wheel {
                // Scrolling or a click/tap inside the tab: the user wants the
                // session (only the agent can scroll the conversation). Just
                // switching to the tab sends nothing, so that doesn't wake it.
                self.wake(vec![]);
            }
        } else if let Some(w) = &mut self.waking
            && !w.revealed {
            // Replies to an old process's queries, and mouse events aimed at
            // the frozen frame, are no use to the new one.
            w.held_input.extend_from_slice(&split_mouse(&without_terminal_reports(data)).0);
            self.draw_waking_screen();
        } else if let Some(child) = &self.child {
            if child.stopping_since.is_some() {
                // Too late for this process: hold them for the next one.
                self.pending_input.extend_from_slice(&split_mouse(&without_terminal_reports(data)).0);
                return;
            }
            write_all(child.master.as_raw_fd(), data);
            if self.codex_enter.is_some() && has_text(data) {
                log("typing while a replayed Enter waited for Codex; leaving it to the user");
                self.codex_enter = None;
            }
            // Terminal replies to the agent's own queries aren't use.
            if is_typed(data) {
                self.last_activity = Instant::now();
                self.last_input_at = now();
            }
            if has_text(data) {
                self.note_text();
            }
        }
    }

    fn note_text(&mut self) {
        self.last_text_at = now();
    }

    /// Stop ourselves (Ctrl-Z while asleep, or a SIGTSTP from outside): give
    /// the shell a sane terminal, and on `fg` take it back and redraw.
    fn stop_self(&mut self) {
        out(self.leave_modes().as_bytes());
        self.cooked_mode();
        let _ = kill(Pid::from_raw(std::process::id() as i32), Signal::SIGSTOP);
        // Continued by `fg`.
        self.raw_mode();
        if self.asleep {
            self.draw_sleep_screen();
        } else if let Some(c) = &self.child {
            // The shell drew over the agent's screen and turned its modes off:
            // put both back from our copy, then let the agent repaint too.
            let screen = self.parser.screen();
            let mut s = String::new();
            if screen.alternate_screen() {
                s.push_str("\x1b[?1049h");
            }
            s.push_str(&screen.contents_formatted());
            s.push_str(&screen.input_mode_formatted());
            out(s.as_bytes());
            let real = winsize();
            let shrunk = Winsize { ws_row: real.ws_row.saturating_sub(1).max(1), ..real };
            unsafe {
                let _ = set_winsize(c.master.as_raw_fd(), &shrunk);
            }
            // Back to back, the two sizes get coalesced and nothing repaints.
            std::thread::sleep(Duration::from_millis(150));
            unsafe {
                let _ = set_winsize(c.master.as_raw_fd(), &real);
            }
        }
    }

    fn resize(&mut self) {
        let ws = winsize();
        self.parser.screen_mut().set_size(nz(ws.ws_row), nz(ws.ws_col));
        if let Some(c) = &self.child {
            unsafe {
                let _ = set_winsize(c.master.as_raw_fd(), &ws);
            }
        } else if self.asleep {
            self.draw_sleep_screen();
        }
    }

    /// Returns the exit code when the session is over.
    fn reap(&mut self) -> Option<i32> {
        let child = self.child.as_ref()?;
        let status = waitpid(child.pid, Some(WaitPidFlag::WNOHANG | WaitPidFlag::WUNTRACED)).ok()?;
        match status {
            WaitStatus::Stopped(..) => {
                self.suspend();
                None
            }
            WaitStatus::Exited(_, code) => self.child_gone(code),
            WaitStatus::Signaled(_, sig, _) => self.child_gone(128 + sig as i32),
            _ => None,
        }
    }

    fn child_gone(&mut self, code: i32) -> Option<i32> {
        let mut buf = vec![0u8; 64 * 1024];
        self.pump_output(&mut buf); // flush claude's last words to the terminal
        self.reveal(); // a resume that failed: show why
        self.waking = None;
        let hibernating = self.child.as_ref().is_some_and(|c| c.stopping_since.is_some());
        self.child = None;
        self.status.child_pid = None;
        if !hibernating {
            return Some(code); // the user quit claude
        }
        self.asleep = true;
        self.status.asleep = true;
        self.status.since = now();
        self.compacted_at = None;
        crate::stats::record(self.status.freed_kb);
        let id = self.status.session_id.clone().unwrap_or_default();
        if self.agent == Agent::Pi && self.cfg.sleep_with_draft {
            self.draft = self.last_draft().or(self.draft.take());
        }
        if let Some(d) = &self.draft {
            log(&format!("asleep with a draft of {} chars", d.len()));
        }
        if self.agent == Agent::Claude {
            self.resume_mode = crate::state::transcript_path(&id).and_then(|t| crate::state::last_permission_mode(&t, &id));
            self.compact_plan = compact::plan(&id, &self.cwd);
            if let Some(p) = &self.compact_plan {
                log(&format!("will compact {} tokens in {:.0}s", p.tokens, p.at - now()));
            }
        }
        self.draw_sleep_screen();
        herdr::mark_asleep(self.agent.name());
        self.status.save();
        let pending = std::mem::take(&mut self.pending_input);
        if !pending.is_empty() {
            log(&format!("{} bytes typed while going to sleep; waking", pending.len()));
            self.wake(if only_wakes(&pending) { vec![] } else { pending });
        } else {
            self.sleep_light();
        }
        None
    }

    /// What gives the shell a sane terminal back: our input modes off, and
    /// the alternate screen left only if we (asleep, waking) or the agent are
    /// on it. Leaving it restores the main screen, where a non-fullscreen
    /// agent's old UI sits with the saved cursor inside its prompt box: clear
    /// from there down so the shell's prompt doesn't land in a stale box.
    fn leave_modes(&self) -> String {
        let in_alt = self.asleep || self.waking.as_ref().is_some_and(|w| !w.revealed) || self.parser.screen().alternate_screen();
        if in_alt { format!("{RESET_INPUT_MODES}\x1b[?1049l\r\x1b[J") } else { RESET_INPUT_MODES.to_string() }
    }

    /// Become a fresh copy of ourselves to sleep in: same pid, same terminal,
    /// with only what a sleeping session needs (the screen, what to resume).
    /// The heap the awake wrapper built up (the agent's screen updates, files
    /// read to plan the sleep) goes away, so a sleeping tab holds ~3 MB.
    /// If exec fails we just stay as we are.
    fn sleep_light(&mut self) {
        if std::env::var_os("SLEEPMAXXING_NO_REEXEC").is_some() || self.compactor.is_some() {
            return;
        }
        let screen = self.parser.screen();
        let (rows, cols) = screen.size();
        let state = AsleepState {
            agent: self.agent.name().into(),
            real: self.real.clone(),
            args: self.args.clone(),
            termios: termios_bytes(&self.orig_termios),
            screen: screen.contents_formatted().into_bytes(),
            rows: rows.get(),
            cols: cols.get(),
            title: self.parser.callbacks().title.clone(),
            track_timers: self.track_timers,
            status: self.status.clone(),
            compact_plan: self.compact_plan.clone(),
            compacted_at: self.compacted_at,
            resume_mode: self.resume_mode.clone(),
            pi_resume: self.pi_resume.clone(),
            draft: self.draft.clone(),
            codex_session: self.codex_session.clone(),
            codex_ambiguous: self.codex_ambiguous,
            last_input_at: self.last_input_at,
            last_text_at: self.last_text_at,
            compact_seen: self.compact_seen,
            pi_seen_event: self.pi_seen_event,
            codex_seen_event: self.codex_seen_event,
            bg_seen: self.bg_seen,
            invoked: self.invoked.clone(),
        };
        let path = AsleepState::path(self.me);
        let Ok(json) = serde_json::to_vec(&state) else { return };
        if !crate::state::write_atomic(&path, &json) {
            log("could not write the hand-over file; sleeping as is");
            return;
        }
        // Look like the same `claude` to the terminal (which names tabs after
        // the process): same name and arguments, through the shim when it is
        // this binary; the state file goes in the environment.
        // On Linux the process name is the file exec'd, so go through the
        // path the session was started with (a `claude` symlink), else the
        // installed shim, when either is this binary.
        let same = |p: &std::path::Path| std::fs::canonicalize(p).ok() == std::fs::canonicalize(&self.exe).ok();
        let program = [self.invoked.clone(), Some(crate::state::shim_dir().join(self.agent.name()))]
            .into_iter()
            .flatten()
            .find(|p| same(p))
            .unwrap_or_else(|| PathBuf::from(&self.exe));
        // A signal between the exec and the new process installing its
        // handlers would kill it with the terminal raw: hold them, the new
        // process takes them once it's ready (the mask survives exec).
        let _ = nix::sys::signal::sigprocmask(nix::sys::signal::SigmaskHow::SIG_BLOCK, Some(&exit_signals()), None);
        // No retry: unlike starting the agent, staying as we are is fine.
        #[allow(clippy::disallowed_methods)]
        let err = Command::new(&program).arg0(self.agent.name()).args(&self.args).env(ASLEEP_ENV, &path).exec();
        let _ = nix::sys::signal::sigprocmask(nix::sys::signal::SigmaskHow::SIG_UNBLOCK, Some(&exit_signals()), None);
        log(&format!("re-exec to sleep light failed, sleeping as is: {err}"));
        let _ = std::fs::remove_file(&path);
    }

    /// The other half of sleep_light: pick up a sleeping session in a fresh
    /// process and wait for a key.
    pub fn resume_asleep(path: &std::path::Path) -> Result<i32> {
        // Not for the agent we start on wake. Nothing else runs yet, so no
        // other thread reads the environment.
        unsafe { std::env::remove_var(ASLEEP_ENV) };
        let st = std::fs::read(path).map_err(anyhow::Error::from).and_then(|b| Ok(serde_json::from_slice::<AsleepState>(&b)?));
        let _ = std::fs::remove_file(path);
        let st = match st {
            Ok(st) => st,
            Err(e) => {
                // The terminal is still as the sleeping process left it.
                out(RESET_MODES.as_bytes());
                sane_tty();
                let _ = nix::sys::signal::sigprocmask(nix::sys::signal::SigmaskHow::SIG_UNBLOCK, Some(&exit_signals()), None);
                eprint!("\r\nsleepmaxxing: this sleeping session's state is gone ({e:#}).\r\nIts conversation is safe: `claude --resume` (or `codex resume`) brings it back.\r\n");
                return Ok(1);
            }
        };
        let agent = match st.agent.as_str() {
            "pi" => Agent::Pi,
            "codex" => Agent::Codex,
            _ => Agent::Claude,
        };
        let mut s = Session::new(agent, st.real, st.args)?;
        if let Some(t) = termios_from_bytes(&st.termios) {
            s.orig_termios = t;
        }
        let mut parser = vt100::Parser::new_with_callbacks(nz(st.rows), nz(st.cols), 0, TitleCb { title: st.title });
        parser.process(&st.screen);
        s.parser = parser;
        s.track_timers = st.track_timers;
        s.status = st.status;
        s.status.pid = s.me;
        s.compact_plan = st.compact_plan;
        s.compacted_at = st.compacted_at;
        s.resume_mode = st.resume_mode;
        s.pi_resume = st.pi_resume;
        s.draft = st.draft;
        s.codex_session = st.codex_session;
        s.codex_ambiguous = st.codex_ambiguous;
        s.last_input_at = st.last_input_at;
        s.last_text_at = st.last_text_at;
        s.compact_seen = st.compact_seen;
        s.pi_seen_event = st.pi_seen_event;
        s.codex_seen_event = st.codex_seen_event;
        s.bg_seen = st.bg_seen;
        if st.invoked.is_some() {
            s.invoked = st.invoked;
        }
        s.asleep = true;
        s.status.asleep = true;
        let signals = Signals::install()?;
        let _ = nix::sys::signal::sigprocmask(nix::sys::signal::SigmaskHow::SIG_UNBLOCK, Some(&exit_signals()), None);
        s.raw_mode();
        if winsize().ws_row != st.rows || winsize().ws_col != st.cols {
            s.resize(); // resized during the exec
        } else {
            s.draw_sleep_screen();
        }
        s.status.save();
        let code = s.event_loop(&signals);
        Ok(s.finish(code))
    }

    /// Claude handled Ctrl+Z and stopped, so the PTY leader stopped. Stop too
    /// so the shell gets the terminal back; on `fg`, resume claude.
    fn suspend(&mut self) {
        self.cooked_mode();
        let _ = kill(Pid::from_raw(0), Signal::SIGSTOP); // our process group
        // Continued by `fg`.
        self.raw_mode();
        if let Some(c) = &self.child {
            let _ = kill(c.pid, Signal::SIGCONT);
            // Nudge a full redraw: claude repaints on a size change.
            let real = winsize();
            let shrunk = Winsize { ws_row: real.ws_row.saturating_sub(1).max(1), ..real };
            unsafe {
                let _ = set_winsize(c.master.as_raw_fd(), &shrunk);
                let _ = set_winsize(c.master.as_raw_fd(), &real);
            }
        }
    }

    fn shutdown(&mut self, sig: Signal) -> i32 {
        self.stop_compacting();
        let Some(pid) = self.child.as_ref().map(|c| c.pid) else { return 128 + sig as i32 };
        // A resume still hidden stays hidden: its startup output asks the
        // terminal things, and the answers would land in the shell after us.
        if self.waking.as_ref().is_some_and(|w| w.revealed) {
            self.reveal();
        }
        let _ = kill(pid, sig);
        let mut buf = vec![0u8; 64 * 1024];
        let deadline = Instant::now() + KILL_GRACE;
        while Instant::now() < deadline {
            // Pass claude's cleanup output through so it can restore the terminal.
            self.pump_output(&mut buf);
            match waitpid(pid, Some(WaitPidFlag::WNOHANG)) {
                Ok(WaitStatus::StillAlive) => std::thread::sleep(Duration::from_millis(50)),
                _ => {
                    self.pump_output(&mut buf);
                    return 128 + sig as i32;
                }
            }
        }
        kill_tree(pid, self.child.as_ref().and_then(|c| c.claude));
        128 + sig as i32
    }

    /// The visible screen as plain text, the input herdr's rules expect.
    fn screen_text(&self) -> String {
        let s = self.parser.screen();
        s.rows(0, s.size().1.get()).map(|r| r.trim_end().to_string()).collect::<Vec<_>>().join("\n")
    }

    fn detect(&self) -> detect::Detection {
        detect::claude().detect(&self.screen_text(), &self.parser.callbacks().title)
    }

    fn title(&self) -> String {
        if self.agent == Agent::Codex
            && let Some(name) = self.codex_session.as_ref().and_then(|(_, id)| crate::codex::thread_name(id)) {
                return name;
            }
        if self.agent == Agent::Pi {
            let t = self.pi_state().title.unwrap_or_default();
            return if t.is_empty() { self.status.session_id.clone().unwrap_or_default() } else { t };
        }
        let t = self.parser.callbacks().title.trim();
        // Drop claude's status glyph (spinner, ✳) before the session title.
        let t = t.trim_start_matches(|c: char| !c.is_alphanumeric()).trim();
        if t.is_empty() { self.status.session_id.clone().unwrap_or_default() } else { t.to_string() }
    }

    /// While resuming: once claude is ready, replay the held input, then
    /// show the result.
    fn check_ready(&mut self) {
        let Some(w) = &self.waking else { return };
        let (elapsed, starts_before, since, revealed) = (w.since.elapsed(), w.starts_before, w.since, w.revealed);
        // A wake slow enough to be revealed is a loaded machine: Claude can
        // draw its box and still drop keys while it loads; let it settle.
        let quiet = if revealed { LATE_READY_QUIET } else { READY_QUIET };
        if self.last_output.elapsed() < quiet && elapsed < READY_TIMEOUT {
            return;
        }
        let (ready, state) = match self.agent {
            Agent::Claude => {
                let started = !self.track_timers || self.hooks().session_starts > starts_before;
                // Ready once claude has drawn its prompt box and is not busy. An
                // empty screen also classifies as idle, so the box is required.
                let text = self.screen_text();
                let state = self.detect().state;
                // A slow machine can miss the SessionStart report: by the
                // timeout, an idle prompt box is enough (never drop typed keys).
                let started = started || elapsed >= READY_TIMEOUT;
                (started && state == detect::State::Idle && detect::prompt_box_body(&text).is_some(), state)
            }
            Agent::Pi => {
                // The state file was cleared before the resume: a session_start
                // in it is the new pi's, and pi has drawn its editor once quiet.
                let st = self.pi_state();
                let state = if st.dialogs > 0 { detect::State::Blocked } else { detect::State::Unknown };
                (st.starts > 0 && !st.busy && st.dialogs == 0, state)
            }
            // Nothing to ask Codex: ready once the new process has drawn its
            // prompt (`›`), gone quiet, and stopped counting itself busy while
            // it loads the resumed session: until then Enter only queues.
            Agent::Codex => {
                let text = self.screen_text();
                let drawn = self.last_output > since && text.lines().any(|l| l.trim_start().starts_with('›'));
                (drawn && !codex_busy(&text), detect::State::Unknown)
            }
        };
        if ready && self.draft.is_some() {
            // The draft goes back before any held key, so those land after it.
            match self.draft_restored() {
                None if elapsed < DRAFT_WAIT => return,
                Some(true) => log("draft put back"),
                _ => {
                    // The mod or extension couldn't, or not yet. Take the
                    // draft back from it first (it stops filling once the file
                    // is gone), then paste only if the box doesn't hold it yet:
                    // a late fill plus a paste would put it in twice.
                    let _ = std::fs::remove_file(draft::in_path(self.me));
                    std::thread::sleep(Duration::from_millis(300));
                    self.pump_output(&mut vec![0u8; 64 * 1024]);
                    let first = self.draft.as_deref().and_then(|d| d.lines().find(|l| !l.trim().is_empty())).unwrap_or("").trim().to_string();
                    let in_box = detect::prompt_box_body(&self.screen_text()).is_some_and(|b| !first.is_empty() && b.contains(first.as_str()));
                    if in_box || self.draft_restored() == Some(true) {
                        log("draft put back (late)");
                    } else {
                        // Newlines as newlines (bracketed paste), never as Enter.
                        log("draft not put back by the agent; pasting it");
                        let bracketed = self.parser.screen().bracketed_paste();
                        if let (Some(d), Some(c)) = (&self.draft, &self.child) {
                            write_all(c.master.as_raw_fd(), &draft::paste(d, bracketed));
                        }
                        std::thread::sleep(Duration::from_millis(250));
                        self.pump_output(&mut vec![0u8; 64 * 1024]);
                    }
                }
            }
            self.draft = None;
            let _ = std::fs::remove_file(draft::in_path(self.me));
        }
        if ready {
            log(&format!("ready after {:.2}s", elapsed.as_secs_f64()));
            let held = std::mem::take(&mut self.waking.as_mut().unwrap().held_input);
            if !held.is_empty() {
                self.replay(&held);
                // Let the echo of the last keys land before showing the screen.
                std::thread::sleep(Duration::from_millis(100));
                self.pump_output(&mut vec![0u8; 64 * 1024]);
                self.last_input_at = now();
                if has_text(&held) {
                    self.note_text();
                }
            }
            self.finish_waking();
            return;
        }
        // A login, trust or other dialog came up first: show it and pass keys
        // through. The held input waits for the prompt box.
        if state == detect::State::Blocked || elapsed >= REVEAL_AFTER {
            if !self.waking.as_ref().is_some_and(|w| w.revealed) {
                log(&format!("revealed after {:.2}s: {} is {state:?}", elapsed.as_secs_f64(), self.agent.name()));
            }
            self.reveal();
        }
        // Never type held keys into whatever is on screen now. A dialog the
        // user is answering (trust, login, a new MCP server; detect doesn't
        // know them all) can take minutes: until the idle prompt box shows,
        // keep the keys for it, up to a limit, so a session can't stay
        // "waking" (and never sleep again) forever.
        if elapsed >= READY_TIMEOUT && elapsed < HOLD_BEHIND_DIALOG {
            return;
        }
        if elapsed >= READY_TIMEOUT {
            if self.draft.take().is_some() {
                log(&format!("not ready in time; the draft is left in {}", draft::in_path(self.me).display()));
            }
            log("not ready in time; held input dropped");
            self.finish_waking();
        }
    }

    /// Every RSS_SAMPLE_EVERY while awake, note the agent tree's RSS; keep the
    /// largest of the last RSS_PEAK_KEEP.
    fn sample_rss(&mut self) {
        if self.rss_sampled.elapsed() < RSS_SAMPLE_EVERY {
            return;
        }
        self.rss_sampled = Instant::now();
        let Some(pid) = self.child.as_ref().map(|c| c.pid) else { return };
        let kb = tree_rss_kb(pid);
        if kb >= self.rss_peak.1 || self.rss_peak.0.elapsed() >= RSS_PEAK_KEEP {
            self.rss_peak = (Instant::now(), kb);
        }
    }

    /// Send a held Enter to a resumed Codex once it has settled: shown neither
    /// "Resuming session" nor its busy hint for a while.
    fn drive_codex_enter(&mut self) {
        let text = self.screen_text();
        let Some(c) = &mut self.codex_enter else { return };
        if codex_busy(&text) || text.contains("Resuming session") {
            c.busy_seen = Instant::now();
        }
        let settled = c.since.elapsed() >= CODEX_ENTER_MIN && c.busy_seen.elapsed() >= CODEX_ENTER_QUIET;
        if !settled && c.since.elapsed() < CODEX_ENTER_MAX {
            return;
        }
        let rest = std::mem::take(&mut c.rest);
        log(&format!("replayed Enter sent to codex after {:.2}s", c.since.elapsed().as_secs_f64()));
        self.codex_enter = None;
        let Some(fd) = self.child.as_ref().map(|c| c.master.as_raw_fd()) else { return };
        let enter = ENTERS.iter().find(|e| rest.starts_with(e)).map_or(1, |e| e.len());
        write_all(fd, &rest[..enter.min(rest.len())]);
        self.replay(&rest[enter.min(rest.len())..]);
    }

    fn finish_waking(&mut self) {
        self.reveal();
        self.waking = None;
        self.last_activity = Instant::now();
    }

    fn tick(&mut self) {
        if self.waking.is_some() {
            return;
        }
        if let Some(c) = &mut self.child
            && let Some(since) = c.stopping_since {
                if since.elapsed() >= KILL_GRACE {
                    kill_tree(c.pid, c.claude);
                }
                return;
            }
        if self.asleep {
            self.tick_asleep();
            return;
        }
        if self.child.is_none() {
            return;
        }
        self.sample_rss();
        if let Some(c) = &mut self.child
            && c.claude.is_none()
        {
            c.claude = child_of(c.pid);
            self.status.child_pid = c.claude.map(|p| p.as_raw() as u32);
        }
        if self.agent == Agent::Pi {
            self.tick_pi();
            return;
        }
        if self.agent == Agent::Codex {
            self.tick_codex();
            return;
        }

        // Claude compacting the conversation on its own, as it does to an
        // idle session before the prompt cache expires, is housekeeping, not
        // use: its screen changes don't restart the idle clock. Undo a bump
        // from its first frames if they were drawn before the hook ran.
        let hooks = self.hooks();
        let compacting = hooks.compacting(now());
        if hooks.compact_started > self.compact_seen {
            self.compact_seen = hooks.compact_started;
            let started = Instant::now() - Duration::from_secs_f64((now() - hooks.compact_started).max(0.0));
            if self.last_input_at < hooks.compact_started && self.last_activity + BURST_GAP > started {
                self.last_activity = self.prev_activity.min(self.last_activity);
            }
        }
        let mut h = std::collections::hash_map::DefaultHasher::new();
        // The footer under the prompt box (status line, notices) redraws on
        // its own; only the conversation and the prompt count as activity.
        detect::activity_text(&self.parser.screen().contents(), self.parser.screen().size().1.get() as usize).hash(&mut h);
        let hash = h.finish();
        if hash != self.screen_hash {
            self.screen_hash = hash;
            if !compacting {
                if self.last_change.elapsed() >= BURST_GAP {
                    self.prev_activity = self.last_activity;
                }
                self.last_activity = self.last_activity.max(self.last_output);
            }
            self.last_change = Instant::now();
            self.status.held_by = None; // re-evaluated once idle again
        }
        if let Some(claude) = self.child.as_ref().and_then(|c| c.claude) {
            let born_after = (hooks.bg_shell_at > self.bg_seen).then_some(hooks.bg_shell_at);
            self.bg_seen = self.bg_seen.max(hooks.bg_shell_at);
            self.tool_pids.retain(|&p| alive(p));
            for p in tool_children(claude, born_after) {
                if !self.tool_pids.contains(&p) {
                    self.tool_pids.push(p);
                }
            }
        }
        if let Some(id) = hooks.session_id {
            self.status.session_id = Some(id);
        }
        self.status.title = self.title();
        self.cfg = Config::load();
        let idle = self.last_activity.elapsed().as_secs_f64();
        if idle >= self.cfg.idle_minutes * 60.0 {
            self.try_hibernate(false);
        }
        self.status.since = now() - idle;
        self.status.save();
    }

    /// Whether a Claude draft keeps the session awake, and why.
    fn claude_draft_hold(&self) -> Option<String> {
        if detect::prompt_box_shell_mode(&self.screen_text()) {
            // The mod can put back the text but not `!` mode: it would come
            // back as a prompt to the model.
            return Some("unsent shell command in the prompt".into());
        }
        let held = Some("unsent text in the prompt".to_string());
        if !self.cfg.sleep_with_draft {
            return held;
        }
        let Some(report) = draft::ClaudeReport::load(&draft::out_path(self.me)) else {
            return held; // the mod isn't reporting (an older Claude, mods off)
        };
        if report.at / 1000.0 < self.last_input_at {
            return Some("typing".into()); // keys the mod hasn't seen yet
        }
        // A slow Claude can report its box before reading the last keys from
        // the terminal: the report's time is after them, its text isn't. The
        // box on screen is what Claude has drawn; the report must hold it.
        let screen = self.screen_text();
        if let Some(body) = detect::prompt_box_body(&screen)
            && !report_covers(&report.text, body)
        {
            return Some("typing".into());
        }
        draft::unrestorable(&report.text).map(|why| format!("unsent text in the prompt ({why})"))
    }

    /// The draft as last reported: read just before stopping the agent
    /// (which held_by checked is newer than the last key), and for pi again
    /// once it exited, from its shutdown report.
    fn last_draft(&self) -> Option<String> {
        let text = match self.agent {
            Agent::Claude => draft::ClaudeReport::load(&draft::out_path(self.me))?.text,
            Agent::Pi => self.pi_state().draft_text,
            Agent::Codex => return None,
        };
        (!text.trim().is_empty()).then_some(text)
    }

    /// While waking with a draft: put back yet, or given up on (and pasted).
    fn draft_restored(&self) -> Option<bool> {
        let restored = match self.agent {
            Agent::Claude => draft::ClaudeReport::load(&draft::out_path(self.me)).map_or(0.0, |r| r.restored),
            Agent::Pi => self.pi_state().draft_restored,
            Agent::Codex => return None,
        };
        (restored != 0.0).then_some(restored > 0.0)
    }

    /// pi's idle clock runs from the last key typed and the last thing the
    /// extension reported (a prompt, a run ending, compaction), not from the
    /// screen: pi's footer and prompt-cache refreshes are not use.
    fn tick_pi(&mut self) {
        let st = self.pi_state();
        if st.last_event > self.pi_seen_event {
            self.pi_seen_event = st.last_event;
            let ago = Duration::from_secs_f64((now() - st.last_event).max(0.0));
            let at = Instant::now().checked_sub(ago).unwrap_or_else(Instant::now);
            self.last_activity = self.last_activity.max(at);
            self.status.held_by = None; // re-evaluated once idle again
        }
        if st.busy || st.compacting || st.dialogs > 0 {
            self.last_activity = Instant::now();
        }
        if st.session_id.is_some() {
            self.status.session_id = st.session_id.clone();
        }
        self.status.title = self.title();
        self.cfg = Config::load();
        let idle = self.last_activity.elapsed().as_secs_f64();
        if idle >= self.cfg.idle_minutes * 60.0 {
            self.try_hibernate(false);
        }
        self.status.since = now() - idle;
        self.status.save();
    }

    /// Codex's idle clock runs from the last key typed and the last line of
    /// its session file, not from the screen; a running turn keeps it at now.
    fn tick_codex(&mut self) {
        let want = crate::codex::resumed_id(&self.args);
        if want.is_none() && !self.codex_ambiguous {
            let me = self.me;
            let dir = self.status.cwd.clone();
            self.codex_ambiguous = crate::state::Status::load_all()
                .iter()
                .any(|s| s.pid != me && s.agent == "codex" && s.cwd == dir);
        }
        if self.codex_ambiguous {
            self.codex_session = None; // may be the other one's; don't show it
            self.status.session_id = None;
        }
        if !self.codex_ambiguous {
            // Look again every tick: a second candidate showing up later
            // (another Codex here) means ours can't be told apart any more.
            let dir = crate::codex::work_dir(&self.args, &self.cwd);
            let found = crate::codex::find_sessions(&dir, self.started_at, want.as_deref(), &self.screen_text());
            match found.as_slice() {
                [] => {}
                [one] if want.is_some() || self.codex_session.as_ref().is_none_or(|s| s.1 == one.1) => {
                    self.codex_session = Some(one.clone());
                }
                _ => {
                    log(&format!("{} codex sessions could be ours; never sleeping this one", found.len().max(2)));
                    self.codex_ambiguous = true;
                    self.codex_session = None;
                    self.status.session_id = None;
                }
            }
        }
        if let Some((path, id)) = &self.codex_session {
            let turn = crate::codex::last_turn(path);
            if turn.last_event > self.codex_seen_event {
                self.codex_seen_event = turn.last_event;
                let ago = Duration::from_secs_f64((now() - turn.last_event).max(0.0));
                let at = Instant::now().checked_sub(ago).unwrap_or_else(Instant::now);
                self.last_activity = self.last_activity.max(at);
                self.status.held_by = None; // re-evaluated once idle again
            }
            if turn.busy {
                self.last_activity = Instant::now();
            }
            self.status.session_id = Some(id.clone());
        }
        self.status.title = self.title();
        self.cfg = Config::load();
        let idle = self.last_activity.elapsed().as_secs_f64();
        if idle >= self.cfg.idle_minutes * 60.0 {
            self.try_hibernate(false);
        }
        self.status.since = now() - idle;
        self.status.save();
    }

    /// Why the session cannot sleep right now, if anything.
    fn held_by(&self) -> Option<String> {
        if !self.cfg.enabled {
            return Some("disabled in config".into());
        }
        if self.cfg.excludes(&self.cwd) {
            return Some("excluded directory".into());
        }
        if self.agent == Agent::Claude && is_home(&self.cwd) {
            // Claude never remembers trusting the home folder ("Yes lasts for
            // this session only"), so every wake would stop at its dialog.
            return Some("home folder: Claude asks to trust it again on every start".into());
        }
        if self.agent == Agent::Pi {
            let st = self.pi_state();
            let draft_ok = self.cfg.sleep_with_draft && st.polled_at >= self.last_input_at;
            if let Some(why) = st.held_by(draft_ok) {
                return Some(why);
            }
            return None;
        }
        if self.agent == Agent::Codex {
            if self.codex_ambiguous {
                return Some("can't tell this session's conversation apart from another Codex in this directory".into());
            }
            // A background terminal outlives the turn (its process belongs to
            // Codex's daemon, out of our sight); Codex shows it in the footer.
            if codex_background_terminals(&self.screen_text()) {
                return Some("codex background terminal running".into());
            }
            let Some((path, _)) = &self.codex_session else {
                return Some("no saved conversation for this session".into());
            };
            let turn = crate::codex::last_turn(path);
            if turn.busy {
                return Some("codex is working".into());
            }
            // Codex can't report its prompt box, so any key after the last
            // prompt (keys typed during a turn included) may be unsent text.
            if self.last_text_at > turn.last_prompt {
                return Some("keys typed since the last prompt".into());
            }
            return None;
        }
        if !self.track_timers {
            return Some("--settings passed; cannot track timers".into());
        }
        let hooks = self.hooks();
        let Some(id) = hooks.session_id.as_deref() else {
            return Some("no session id yet".into());
        };
        // Resuming needs the saved conversation; a session can also switch to
        // another one (Claude's agents panel) without a new SessionStart.
        if crate::state::transcript_path(id).is_none() {
            return Some("no saved conversation for this session".into());
        }
        let timers = hooks.pending_timers();
        if !timers.is_empty() {
            return Some(timers.join(", "));
        }
        // Remote Control reaches the session through this process, from
        // claude.ai or the phone; asleep, it would show as offline.
        let claude = self.child.as_ref().and_then(|c| c.claude);
        if !self.cfg.sleep_with_remote_control
            && claude.and_then(|p| crate::state::claude_registry(p.as_raw() as u32))
            .is_some_and(|r| r["bridgeSessionId"].is_string())
        {
            return Some("Remote Control is on".into());
        }
        let d = self.detect();
        if d.state != detect::State::Idle {
            let state = format!("{:?}", d.state).to_lowercase();
            return Some(match d.rule {
                Some(rule) => format!("claude {state} ({rule})"),
                None => format!("claude {state}"),
            });
        }
        // Typed since the last submitted prompt: unless the prompt box is
        // visibly empty, assume a draft is waiting.
        // With the mod's report of the box, newer than the last key, the
        // draft sleeps and comes back with the session.
        if self.last_input_at > hooks.last_submit {
            let text = self.screen_text();
            let empty = detect::prompt_box_body(&text)
                .is_some_and(detect::prompt_is_empty);
            if !empty && let Some(why) = self.claude_draft_hold() {
                return Some(why);
            }
        }
        if self.tool_pids.iter().any(|&p| alive(p)) {
            return Some("background shell".into());
        }
        None
    }

    /// While asleep, compact the conversation when Claude would have, had it
    /// stayed open: one headless `/compact` before the prompt cache expires.
    fn tick_asleep(&mut self) {
        if let Some((child, _)) = &mut self.compactor {
            let Ok(Some(exit)) = child.try_wait() else { return };
            log(&format!("compaction finished: {exit}"));
            self.compactor = None; // releases the lock
            self.status.held_by = None;
            if exit.success() {
                self.compacted_at = Some(now());
                self.draw_sleep_screen();
            }
            self.status.save();
            return;
        }
        let Some(plan) = &self.compact_plan else { return };
        let t = now();
        if t < plan.at {
            return;
        }
        self.cfg = Config::load();
        if t > plan.deadline || !self.cfg.compact_while_asleep {
            self.compact_plan = None;
            return;
        }
        let Some(id) = self.status.session_id.clone() else { return };
        // Opened in another terminal meanwhile: it is that claude's to
        // compact. Or it was used there and closed: plan again.
        if crate::state::session_open_elsewhere(&id, None) {
            log("not compacting: the session is open elsewhere");
            self.compact_plan = None;
            return;
        }
        let cwd = match compact::plan(&id, &self.cwd) {
            Some(fresh) if fresh.at <= t => fresh.cwd,
            fresh => {
                self.compact_plan = fresh;
                return;
            }
        };
        // Another session may hold the lock; try again next tick.
        if let Some(running) = compact::start(&self.real, &args::resume_args(&self.args), &id, &cwd) {
            log("compacting");
            self.compactor = Some(running);
            self.compact_plan = None;
            self.status.held_by = Some("compacting".into());
            self.status.save();
        }
    }

    /// Waking or exiting: a compaction still running is abandoned. Claude
    /// writes the compacted conversation only once it has the summary.
    fn stop_compacting(&mut self) {
        let Some((mut child, _lock)) = self.compactor.take() else { return };
        let pid = Pid::from_raw(child.id() as i32);
        let _ = kill(pid, Signal::SIGTERM);
        for _ in 0..40 {
            if child.try_wait().ok().flatten().is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
        log("compaction stopped");
        self.status.held_by = None;
    }

    fn try_hibernate(&mut self, forced: bool) {
        if self.asleep || self.waking.is_some() {
            return;
        }
        let Some(child) = &self.child else { return };
        if child.stopping_since.is_some() {
            return;
        }
        self.status.held_by = self.held_by();
        if self.status.held_by.is_some() {
            if forced {
                self.status.refused = Some((now(), self.status.held_by.clone().unwrap_or_default()));
                self.status.save();
            }
            return;
        }
        let pid = child.pid;
        // One sample taken while the agent stops can miss an MCP server
        // that is restarting; take the largest recent one too.
        let recent = if self.rss_peak.0.elapsed() < RSS_PEAK_KEEP { self.rss_peak.1 } else { 0 };
        self.status.freed_kb = tree_rss_kb(pid).max(recent);
        self.draft = if self.cfg.sleep_with_draft { self.last_draft() } else { None };
        // A report older than the last key can hold text since deleted (held_by
        // let it sleep because the box on screen is empty): don't bring it back.
        if self.agent == Agent::Claude
            && draft::ClaudeReport::load(&draft::out_path(self.me)).is_some_and(|r| r.at / 1000.0 < self.last_input_at)
        {
            self.draft = None;
        }
        if self.agent == Agent::Pi {
            let st = self.pi_state();
            let cwd = st.cwd.map(PathBuf::from).unwrap_or_else(|| self.cwd.clone());
            self.pi_resume = st.session_file.map(|f| (f, cwd));
            self.status.session_id = st.session_id.or(self.status.session_id.take());
        }
        self.status.title = self.title();
        if let Some(c) = &mut self.child {
            c.stopping_since = Some(Instant::now());
        }
        let _ = kill(pid, Signal::SIGTERM);
    }

    /// Write input held during a resume. Claude reads text and Enter arriving
    /// in one chunk as a paste, where Enter is a newline rather than submit, so
    /// each Enter goes in its own write after a pause, as if typed.
    ///
    /// Before each Enter, look at the screen: if the text went into Claude's
    /// agents panel instead of the prompt (keyboard focus can sit on the panel
    /// with nothing on screen showing it), Enter would start a background agent
    /// task. Close the panel and drop the rest rather than submit there.
    fn replay(&mut self, data: &[u8]) {
        let Some(fd) = self.child.as_ref().map(|c| c.master.as_raw_fd()) else { return };
        let mut buf = vec![0u8; 64 * 1024];
        let (mut start, mut i) = (0, 0);
        while i < data.len() {
            if data[i..].starts_with(PASTE_START) {
                // A paste: one write, its newlines stay newlines.
                let end = data[i..].windows(PASTE_END.len()).position(|w| w == PASTE_END).map_or(data.len(), |e| i + e + PASTE_END.len());
                i = end;
                continue;
            }
            let Some(enter) = ENTERS.iter().find(|e| data[i..].starts_with(e)) else {
                i += 1;
                continue;
            };
            write_all(fd, &data[start..i]);
            if self.agent == Agent::Codex {
                // A resumed Codex loads for several seconds and drops an
                // Enter meanwhile (it only queues). Send the rest, from this
                // Enter on, once it has settled: see drive_codex_enter.
                let now = Instant::now();
                self.codex_enter = Some(CodexEnter { rest: data[i..].to_vec(), since: now, busy_seen: now });
                return;
            }
            std::thread::sleep(Duration::from_millis(250));
            self.pump_output(&mut buf);
            if self.agent == Agent::Claude && agents_panel_open(&self.screen_text()) {
                write_all(fd, b"\x1b");
                return;
            }
            write_all(fd, enter);
            i += enter.len();
            start = i;
        }
        write_all(fd, &data[start..]);
    }

    /// The agent's last screen, as the vt100 mirror holds it (output while
    /// it exits is dropped, so this is its last frame), with `badge` on the
    /// right of the bottom row. The terminal's modes are reset as for the
    /// card, so keys reach us plainly.
    fn draw_frozen_screen(&self, badge: &str) {
        let screen = self.parser.screen();
        let mut s = String::from(SLEEP_MODES);
        s.push_str(&format!("\x1b]0;💤 {}\x07", self.status.title));
        s.push_str(&screen.contents_formatted());
        s.push_str(&badge_at(screen.size().0.get(), screen.size().1.get(), badge));
        out(s.as_bytes());
    }

    fn draw_sleep_screen(&self) {
        if self.cfg.frozen_screen {
            let freed = if self.status.freed_kb > 0 { format!(" · freed {} MB", self.status.freed_kb / 1024) } else { String::new() };
            return self.draw_frozen_screen(&format!("💤 asleep{freed} · any key wakes"));
        }
        let title = &self.status.title;
        let mut s = String::new();
        // Undo the modes claude left on: kitty keyboard, bracketed paste,
        // mouse reporting, alternate screen; then show the cursor and clear.
        s.push_str(SLEEP_MODES);
        s.push_str("\x1b[2J\x1b[H");
        s.push_str(&format!("\x1b]0;💤 {title}\x07"));
        let since = chrono_like(self.status.since);
        let freed = if self.status.freed_kb > 0 { format!(" · freed {} MB", self.status.freed_kb / 1024) } else { String::new() };
        let cols = winsize().ws_col as usize;
        for line in [
            String::new(),
            format!("  💤  hibernated — {title}"),
            String::new(),
            format!("  session {}", self.status.session_id.as_deref().unwrap_or("?")),
            format!("  asleep since {since}{freed}"),
            self.compacted_at.map(|t| format!("  compacted at {}, before the prompt cache expired", chrono_like(t))).unwrap_or_default(),
            String::new(),
        ]
        .into_iter()
        .chain(self.draft.as_deref().map(|d| {
            let mut lines = vec!["  unsent draft, back in the prompt on wake:".to_string()];
            lines.extend(draft::preview(d, cols, 8));
            lines.push(String::new());
            lines
        }).unwrap_or_default())
        .chain(["  press any key to resume".to_string()])
        {
            s.extend(line.chars().take(cols));
            s.push_str("\r\n");
        }
        out(s.as_bytes());
    }

    /// Shown while claude resumes, with what has been typed so far so the
    /// keys visibly land somewhere.
    ///
    /// Herdr reads Claude's state off the screen: a braille spinner title
    /// and a `✻ …` status line count as working, so `herdr agent prompt
    /// --wait` sees activity while the session resumes.
    fn draw_waking_screen(&self) {
        let cols = winsize().ws_col as usize;
        let held = self.waking.as_ref().map(|w| typed_preview(&w.held_input)).unwrap_or_default();
        if self.cfg.frozen_screen {
            // The frame stays on the terminal. What's typed shows in its
            // prompt box, where it will land; without a box, in the badge.
            let ws = winsize();
            let box_at = self
                .waking
                .as_ref()
                .filter(|w| previewable(&w.held_input))
                .and_then(|w| w.box_at)
                .filter(|&(r, c)| r < ws.ws_row && c + 1 < ws.ws_col);
            let mut s = format!("\x1b]0;⠂ {}\x07", self.status.title);
            match box_at {
                Some((row, col)) => {
                    s.push_str(&badge_at(ws.ws_row, ws.ws_col, "✻ waking…"));
                    let room = (ws.ws_col - col - 1) as usize;
                    let skip = held.chars().count().saturating_sub(room);
                    let shown: String = held.chars().skip(skip).collect();
                    s.push_str(&format!("\x1b[{};{}H\x1b[0m\x1b[K{shown}\x1b[?25h", row + 1, col + 1));
                }
                None => {
                    let tail: String = held.chars().rev().take(24).collect::<Vec<_>>().into_iter().rev().collect();
                    let badge = if tail.is_empty() { "✻ waking…".to_string() } else { format!("✻ waking… ❯ {tail}") };
                    s.push_str(&badge_at(ws.ws_row, ws.ws_col, &badge));
                }
            }
            out(s.as_bytes());
            return;
        }
        let mut s = format!("\x1b]0;⠂ {}\x07\x1b[2J\x1b[H\r\n✻ Resuming session…\r\n", self.status.title);
        if !held.is_empty() {
            // Keep the end of long input in view.
            let room = cols.saturating_sub(4).max(1);
            let skip = held.chars().count().saturating_sub(room);
            s.push_str("\r\n\x1b[2m❯ ");
            s.extend(held.chars().skip(skip));
            s.push_str("\x1b[0m\r\n");
        }
        out(s.as_bytes());
    }

    fn wake(&mut self, held_input: Vec<u8>) {
        let Some(id) = self.status.session_id.clone() else { return };
        if self.agent == Agent::Pi && self.pi_resume.is_none() {
            return;
        }
        log(&format!("wake input {:?}", String::from_utf8_lossy(&held_input)));
        // No background command of the old agent survived it. A background
        // Bash reported before the sleep must not make the new agent's
        // children (its MCP servers) look like one.
        self.bg_seen = self.bg_seen.max(self.hooks().bg_shell_at);
        self.tool_pids.clear();
        self.stop_compacting();
        self.compact_plan = None;
        self.asleep = false;
        self.status.asleep = false;
        self.status.freed_kb = 0;
        let hooks = self.hooks();
        let starts_before = hooks.session_starts;
        let (argv, cwd) = match self.agent {
            Agent::Claude => {
                // A dir trusted "for this session" only would stop every wake at
                // Claude's trust dialog, whose default is "No, exit".
                let (dirs, untrusted): (Vec<String>, Vec<String>) = hooks.added_dirs.iter().cloned().partition(|d| compact::claude_trusts(std::path::Path::new(d)));
                for d in &untrusted {
                    log(&format!("/add-dir {d} not restored: Claude only trusted it for that session"));
                }
                let mut argv = args::for_resume(&self.args, self.resume_mode.as_deref(), &dirs);
                argv.push("--resume".into());
                argv.push(id);
                (argv, None)
            }
            Agent::Codex => (crate::codex::resume_args(&self.args, &id), None),
            Agent::Pi => {
                let Some((file, cwd)) = self.pi_resume.clone() else { return };
                // The next session_start in it is the resumed pi's.
                let _ = std::fs::remove_file(PiState::path(self.me));
                let mut argv = pi::resume_args(&self.args);
                argv.push("--session".into());
                argv.push(file);
                (argv, Some(cwd))
            }
        };
        match &self.draft {
            Some(d) => draft::write_in(self.me, d),
            None => {
                let _ = std::fs::remove_file(draft::in_path(self.me));
            }
        }
        log(&format!("resume with {argv:?}"));
        let box_at = if self.cfg.frozen_screen { prompt_input_at(self.parser.screen()) } else { None };
        self.waking = Some(Waking { since: Instant::now(), starts_before, held_input, output: vec![], revealed: false, box_at });
        self.draw_waking_screen();
        if let Err(e) = self.spawn(&argv, cwd.as_deref()) {
            self.waking = None;
            out(format!("\r\nsleepmaxxing: could not resume: {e:#}\r\n").as_bytes());
            self.asleep = true;
            return;
        }
        self.status.since = now();
        self.status.save();
    }
}

/// Codex's footer while it counts itself busy (a turn, or loading a resumed
/// session): Enter queues the message instead of sending it.
fn codex_busy(screen: &str) -> bool {
    screen.contains("tab to queue message") || screen.contains("esc to interrupt")
}

/// Codex's footer: `1 background terminal running`, `2 background terminals running`.
fn codex_background_terminals(screen: &str) -> bool {
    screen.lines().any(|l| {
        let Some(i) = l.find(" background terminal") else { return false };
        l[..i].rsplit(|c: char| !c.is_ascii_digit()).next().is_some_and(|n| !n.is_empty() && n != "0")
            && l[i..].contains("running")
    })
}

/// Whether the mod's report of the prompt box holds what the screen shows in
/// it: the end of the drawn text (spaces, the `❯` and wrapping aside). A
/// collapsed paste shows a placeholder the report can't match: unrestorable
/// anyway, so holding it awake is right.
fn report_covers(report: &str, box_body: &str) -> bool {
    let squash = |s: &str| s.chars().filter(|c| !c.is_whitespace() && *c != '❯').collect::<String>();
    let shown = squash(box_body);
    if shown.is_empty() || detect::prompt_is_empty(box_body) {
        return true;
    }
    let tail: String = shown.chars().rev().take(10).collect::<Vec<_>>().into_iter().rev().collect();
    squash(report).contains(&tail)
}

/// Whether held keys can be shown where they'll land: plain text, Enter and
/// pastes, and Backspace only over keys typed in this wake. Arrows, Home/End,
/// Ctrl-A/E… or erasing into the draft move the cursor in ways we don't track.
fn previewable(held: &[u8]) -> bool {
    let mut typed = 0usize;
    let mut i = 0;
    while i < held.len() {
        let rest = &held[i..];
        if rest.starts_with(PASTE_START) || rest.starts_with(PASTE_END) {
            i += PASTE_START.len();
            continue;
        }
        if held[i] == 0x1b {
            // Only Enter (kitty keyboard form) is fine among escape sequences.
            let Some(e) = ENTERS.iter().find(|e| rest.starts_with(e)) else { return false };
            typed += 1;
            i += e.len();
            continue;
        }
        match held[i] {
            0x7f | 0x08 => {
                if typed == 0 {
                    return false;
                }
                typed -= 1;
            }
            b'\r' | b'\n' | b'\t' => typed += 1,
            b if b < 0x20 => return false,
            b if b & 0xc0 != 0x80 => typed += 1, // count characters, not UTF-8 continuation bytes
            _ => {}
        }
        i += 1;
    }
    true
}

/// Where typing would go in the agent's prompt box on this screen: the row of
/// the lowest `❯` (Claude) or `›` (Codex) line, or the last line of a box that
/// spans several (a multi-line or wrapped draft), and the column after what is
/// typed there already. A dimmed or grey placeholder (`Try "…"`, `Ask Codex
/// to do anything`) counts as empty.
fn prompt_input_at(screen: &vt100::Screen) -> Option<(u16, u16)> {
    let (rows, cols) = screen.size();
    let (rows, cols) = (rows.get(), cols.get());
    let row = (0..rows).rev().find(|&r| {
        let mut c = 0;
        while c < cols && screen.cell(r, c).is_some_and(|x| x.contents().trim().is_empty()) {
            c += 1;
        }
        screen.cell(r, c).is_some_and(|x| matches!(x.contents(), "❯" | "›"))
    })?;
    let symbol = (0..cols).find(|&c| screen.cell(row, c).is_some_and(|x| matches!(x.contents(), "❯" | "›")))?;
    let blank = |r: u16| (0..cols).all(|c| screen.cell(r, c).is_none_or(|x| x.contents().trim().is_empty()));
    let rule = |r: u16| (0..cols).filter_map(|c| screen.cell(r, c)).filter(|x| !x.contents().trim().is_empty()).all(|x| x.contents() == "─") && !blank(r);
    // Claude's box can span several rows (a multi-line or wrapped draft):
    // typing goes at the end of its last row, above the bottom rule. Codex's
    // footer follows its prompt row directly, so stay on that row.
    let is_claude = screen.cell(row, symbol).is_some_and(|x| x.contents() == "❯");
    let mut last = row;
    while is_claude && last + 1 < rows && !rule(last + 1) && !blank(last + 1) {
        last += 1;
    }
    let (row, start) = if last == row { (row, symbol + 2) } else { (last, 0) };
    let faint = |c: u16| {
        screen.cell(row, c).is_some_and(|x| {
            x.dim() || matches!(x.fgcolor(), vt100::Color::Idx(8 | 240..=250)) || matches!(x.fgcolor(), vt100::Color::Rgb(r, g, b) if r == g && g == b && r < 0xc0)
        })
    };
    // The end of what's really typed: the last non-blank, non-faint cell.
    let end = (start..cols).rev().find(|&c| screen.cell(row, c).is_some_and(|x| !x.contents().trim().is_empty()) && !faint(c));
    Some((row, end.map_or(start, |e| e + 1).max(start)))
}

/// `text` in reverse video at the right end of the bottom row, padded so it
/// covers any earlier badge. Badges start with one emoji, two columns wide.
fn badge_at(rows: u16, cols: u16, text: &str) -> String {
    let cols = cols as usize;
    let text: String = format!(" {text} ").chars().take(cols.saturating_sub(2)).collect();
    let width = text.chars().count() + 1;
    let pad = 40usize.saturating_sub(width).min(cols.saturating_sub(width));
    let col = cols.saturating_sub(width + pad) + 1;
    format!("\x1b[0m\x1b[{rows};{col}H{}\x1b[7m{text}\x1b[0m\x1b[?25l", " ".repeat(pad))
}

/// Claude's agents panel, open for a new task: typing there and pressing
/// Enter starts a background agent rather than sending a prompt.
fn agents_panel_open(screen: &str) -> bool {
    let s = screen.to_lowercase();
    s.contains("describe a task for a new session") || (s.contains("enter to return") && s.contains("space to reply"))
}

/// Held keystrokes as text for the resume screen: printable characters,
/// Enter as ⏎, backspace applied, escape sequences (arrows and the like) dropped.
fn typed_preview(data: &[u8]) -> String {
    let mut out = String::new();
    let text = String::from_utf8_lossy(data);
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\x1b' => {
                // A CSI or SS3 sequence runs to its final letter or `~`.
                let mut seq = String::new();
                if let Some(intro) = chars.next() {
                    seq.push(intro);
                    if matches!(intro, '[' | 'O') {
                        for n in chars.by_ref() {
                            seq.push(n);
                            if n.is_ascii_alphabetic() || n == '~' {
                                break;
                            }
                        }
                    }
                }
                if seq == "[13u" || seq == "[13;1u" {
                    out.push_str(" ⏎ ");
                }
            }
            '\r' | '\n' => out.push_str(" ⏎ "),
            '\x7f' | '\x08' => {
                out.pop();
            }
            c if !c.is_control() => out.push(c),
            _ => {}
        }
    }
    out.trim_end().to_string()
}

pub(crate) fn log(msg: &str) {
    if let Some(path) = std::env::var_os("SLEEPMAXXING_LOG") {
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{:.3} {msg}", now());
        }
    }
}

/// Enter as a terminal sends it: CR, or kitty-protocol CSI 13 u.
const ENTERS: &[&[u8]] = &[b"\r", b"\x1b[13u", b"\x1b[13;1u"];

/// Local "Oct 23 14:05" without pulling in a date crate.
fn chrono_like(ts: f64) -> String {
    let t = ts as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&t, &mut tm) };
    let mut buf = [0u8; 32];
    let fmt = c"%b %d %H:%M";
    let n = unsafe { libc::strftime(buf.as_mut_ptr() as *mut _, buf.len(), fmt.as_ptr(), &tm) };
    String::from_utf8_lossy(&buf[..n]).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn focus_reports_are_not_keystrokes() {
        assert!(without_terminal_reports(b"\x1b[I").is_empty());
        assert!(without_terminal_reports(b"\x1b[O\x1b[I").is_empty());
        assert_eq!(without_terminal_reports(b"\x1b[Ifix"), b"fix");
        assert_eq!(without_terminal_reports(b"\x1b[A"), b"\x1b[A"); // arrow keys still wake
    }

    #[test]
    fn previews_typed_input() {
        assert_eq!(typed_preview(b"fix the testx\x7f\r"), "fix the test ⏎");
        assert_eq!(typed_preview(b"hi\x1b[Dthere\x1b[13u"), "hithere ⏎");
        assert_eq!(typed_preview(b"\x1b[A"), "");
    }

    #[test]
    fn finds_tool_processes_even_after_exec() {
        let ps = "  100     1  01:00 claude\n  \
                    201   100  00:59 node mcp-server.js\n  \
                    202   100  00:10 /bin/zsh -c source ~/.claude/shell-snapshots/s.sh && sleep 9\n  \
                    203   100  00:03 python3 -c long_job()\n  \
                    204   999  00:01 /bin/zsh -c shell-snapshots elsewhere\n";
        // No background command reported: only the snapshot shell.
        assert_eq!(parse_tool_children(ps, 100, None, 1000.0), vec![202]);
        // A background command reported at t=996: the exec'd job (born at 997) too, not the MCP server.
        assert_eq!(parse_tool_children(ps, 100, Some(996.0), 1000.0), vec![202, 203]);
        assert_eq!(etime_secs("1-02:03:04"), Some(93_784.0));
        assert_eq!(etime_secs("00:07"), Some(7.0));
    }

    #[test]
    fn sees_codex_busy_while_it_loads() {
        assert!(codex_busy("› reply\n  tab to queue message · ? for shortcuts"));
        assert!(codex_busy("• Working (3s • esc to interrupt)"));
        assert!(!codex_busy("› Ask Codex to do anything\n  ? for shortcuts"));
    }

    #[test]
    fn sees_codex_background_terminals() {
        assert!(codex_background_terminals("  • Working (27s) · 1 background terminal running"));
        assert!(codex_background_terminals("› x\n  3 background terminals running · ? for shortcuts"));
        assert!(!codex_background_terminals("› Ask Codex to do anything"));
        assert!(!codex_background_terminals("0 background terminals running"));
    }

    #[test]
    fn terminal_replies_are_not_typing() {
        assert!(!is_typed(b"\x1b[?1;2;4c\x1b[1;1R")); // DA + cursor report, seen from tmux
        assert!(!is_typed(b"\x1b[24;80R\x1b[I"));
        assert!(is_typed(b"a"));
        assert!(is_typed(b"\x1b[A")); // an arrow key
        assert_eq!(without_cursor_reports(b"x\x1b[3;7Ry"), b"xy");
    }

    #[test]
    fn text_is_what_could_sit_unsent() {
        assert!(has_text(b"a") && has_text(b"\x1b[Ahello") && has_text("é".as_bytes()));
        assert!(!has_text(b"\x1b") && !has_text(b"\x1b\x1b") && !has_text(b"\x03\r"));
        assert!(!has_text(b"\x1b[A\x1b[B\x1bOP") && !has_text(b"\x1b[13;1u"));
        assert!(!has_text(b"\x1b[?1;2c\x1b[5;9R"));
        // A paste's markers aren't text, its body is.
        assert!(has_text(b"\x1b[200~x\x1b[201~") && !has_text(b"\x1b[200~\x1b[201~"));
    }

    #[test]
    fn only_bare_enter_ctrl_c_and_esc_just_wake() {
        assert!(only_wakes(b"\r") && only_wakes(b"\x03") && only_wakes(b"\x1b"));
        assert!(!only_wakes(b"a") && !only_wakes(b"\rx") && !only_wakes(b"\x1b[A"));
    }

    #[test]
    fn finds_where_typing_goes_in_the_frozen_prompt() {
        let at = |frame: &str| {
            let mut p = vt100::Parser::new(nz(10), nz(40), 0);
            p.process(frame.as_bytes());
            prompt_input_at(p.screen())
        };
        // Claude: history prompt above, the box at row 4 with a draft.
        let frame = "❯ old prompt\r\n⏺ answer\r\n\r\n────────────\r\n❯ draft text\r\n────────────\r\n  footer";
        assert_eq!(at(frame), Some((4, 12)));
        // An empty box with a dimmed placeholder: typing starts after `❯ `.
        assert_eq!(at("x\r\n❯ \x1b[2mTry \"fix lint\"\x1b[0m\r\n"), Some((1, 2)));
        // Codex: `›` with a grey placeholder.
        assert_eq!(at("• ok\r\n\r\n› \x1b[38;5;244mAsk Codex to do anything\x1b[0m\r\n"), Some((2, 2)));
        // No prompt on screen.
        assert_eq!(at("just text\r\nmore"), None);
        // A two-line draft: typing goes after the second line, above the rule.
        let two = "────────────\r\n❯ first line\r\n  second\r\n────────────\r\n  footer";
        assert_eq!(at(two), Some((2, 8)));
    }

    #[test]
    fn a_report_must_hold_what_the_box_shows() {
        assert!(report_covers("reply with just: x", "❯ reply with just: x"));
        assert!(report_covers("a long line that wraps", "❯ a long line\n  that wraps"));
        assert!(!report_covers("", "❯ wkEnter reply with just: x")); // stale empty report
        assert!(!report_covers("wkEnter rep", "❯ wkEnter reply with just: x")); // stale partial report
        assert!(report_covers("", "❯ ")); // empty box
        assert!(report_covers("", "❯ Try \"fix lint\"")); // placeholder
    }

    #[test]
    fn previews_only_what_lands_where_shown() {
        assert!(previewable(b"hello world"));
        assert!(previewable(b"ab\x7fc")); // backspace over our own key
        assert!(previewable(b"x\r") && previewable("é".as_bytes()));
        assert!(previewable(b"\x1b[200~pasted\x1b[201~"));
        assert!(!previewable(b"\x7fQ")); // erases into the draft
        assert!(!previewable(b"\x1b[D\x1b[DZ")); // arrows move the cursor
        assert!(!previewable(b"\x01x")); // Ctrl-A
    }

    #[test]
    fn the_wheel_and_a_click_wake_a_release_does_not() {
        // SGR: wheel up (64), wheel down (65), left press (M) and release (m).
        assert_eq!(split_mouse(b"\x1b[<64;10;5M"), (vec![], true));
        assert_eq!(split_mouse(b"\x1b[<65;1;1M"), (vec![], true));
        assert_eq!(split_mouse(b"\x1b[<0;10;5M"), (vec![], true));
        assert_eq!(split_mouse(b"\x1b[<0;10;5m"), (vec![], false));
        // Motion with a button held (32) is not a press.
        assert_eq!(split_mouse(b"\x1b[<32;10;5M"), (vec![], false));
        // Keys around a report stay; X10 wheel (64 + 32 = 96 = '`'), X10 release (3 + 32 = '#').
        assert_eq!(split_mouse(b"a\x1b[<0;3;4mb"), (b"ab".to_vec(), false));
        assert_eq!(split_mouse(b"\x1b[M`!!"), (vec![], true));
        assert_eq!(split_mouse(b"\x1b[M#!!"), (vec![], false));
        assert_eq!(split_mouse(b"\x1b[M !!"), (vec![], true)); // X10 left press
        // Not a mouse report: left alone.
        assert_eq!(split_mouse(b"\x1b[A"), (b"\x1b[A".to_vec(), false));
        // Asleep, wheel reports must stay on: nothing after 1000h may turn them off.
        let after = &SLEEP_MODES[SLEEP_MODES.find("?1000h").unwrap()..];
        assert!(!after.contains("?1000l") && !after.contains("?1002l") && !after.contains("?1003l"));
    }

    #[test]
    fn terminal_settings_survive_the_handover() {
        let mut raw: libc::termios = unsafe { std::mem::zeroed() };
        raw.c_lflag = libc::ICANON | libc::ECHO;
        raw.c_cc[libc::VMIN] = 1;
        let t = Termios::from(raw);
        let back: libc::termios = termios_from_bytes(&termios_bytes(&t)).unwrap().into();
        assert_eq!(back.c_lflag, raw.c_lflag);
        assert_eq!(back.c_cc[libc::VMIN], 1);
        assert!(termios_from_bytes(&[1, 2, 3]).is_none());
    }

    #[test]
    fn knows_the_home_folder() {
        assert!(is_home(&crate::state::home()));
        assert!(!is_home(&crate::state::home().join("Documents")));
    }

    #[test]
    fn sums_the_whole_process_tree() {
        // 10 → 11 → 12, 10 → 13; 20 is someone else's.
        let procs = [(10, 1, 100), (11, 10, 20), (12, 11, 3), (13, 10, 7), (20, 1, 999)];
        assert_eq!(sum_tree(&procs, 10), 130);
        assert_eq!(sum_tree(&procs, 11), 23);
    }

    #[test]
    fn badge_sits_at_the_bottom_right() {
        // " 💤 asleep " is 11 columns (the emoji takes 2); with 29 of padding
        // the badge fills columns 41-80.
        assert_eq!(badge_at(24, 80, "💤 asleep"), format!("\x1b[0m\x1b[24;41H{}\x1b[7m 💤 asleep \x1b[0m\x1b[?25l", " ".repeat(29)));
        // Narrow terminal: text cut so the badge still fits in the row.
        assert!(badge_at(5, 8, "💤 asleep · any key wakes").starts_with("\x1b[0m\x1b[5;1H"));
    }

    #[test]
    fn detects_the_agents_panel() {
        // As drawn by Claude 2.1.30x when text lands in the panel.
        let panel = "──────\n❯ describe a task for a new session\n──────\n  ⏵⏵ bypass permissions · enter to return · space to reply · ctrl+x to delete · ? for shortcuts";
        assert!(agents_panel_open(panel));
        let prompt = "──────\n❯ fix the redirect\n──────\n  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 3 agents";
        assert!(!agents_panel_open(prompt));
    }
}
