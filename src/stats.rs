//! Lifetime tally of the memory naps freed, for `sleepmaxxing stats`.
//! Local only: one line per nap ("<unix time> <freed KB>") next to the config.
//! Nothing is ever sent anywhere.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

fn path() -> PathBuf {
    crate::state::config_path().with_file_name("naps.log")
}

/// Count one nap. A single short `O_APPEND` write, so wrappers falling asleep
/// at the same moment never interleave their lines.
pub fn record(freed_kb: u64) {
    if freed_kb == 0 {
        return;
    }
    let p = path();
    if let Some(dir) = p.parent() {
        let _ = fs::create_dir_all(dir);
    }
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&p) {
        let _ = f.write_all(format!("{} {freed_kb}\n", crate::state::now() as u64).as_bytes());
    }
}

/// (naps, total KB, first nap unix time). Bad lines are skipped.
fn tally(text: &str) -> (u64, u64, Option<u64>) {
    let mut naps = 0;
    let mut kb = 0;
    let mut first = None;
    for line in text.lines() {
        let mut it = line.split_whitespace();
        let (Some(Ok(t)), Some(Ok(k))) = (it.next().map(str::parse::<u64>), it.next().map(str::parse::<u64>)) else { continue };
        naps += 1;
        kb += k;
        first = Some(first.map_or(t, |f: u64| f.min(t)));
    }
    (naps, kb, first)
}

fn human(kb: u64) -> String {
    let mb = kb as f64 / 1024.0;
    if mb >= 1024.0 * 1024.0 {
        format!("{:.1} TB", mb / 1024.0 / 1024.0)
    } else if mb >= 1024.0 {
        format!("{:.1} GB", mb / 1024.0)
    } else {
        format!("{mb:.0} MB")
    }
}

pub fn show() {
    let (naps, kb, first) = tally(&fs::read_to_string(path()).unwrap_or_default());
    if naps == 0 {
        println!("💤 no naps yet: idle sessions fall asleep after idle_minutes (see `sleepmaxxing config`)");
        return;
    }
    let days = first.map_or(0, |f| ((crate::state::now() as u64).saturating_sub(f) / 86400) + 1);
    let s = if naps == 1 { "" } else { "s" };
    let d = if days == 1 { "" } else { "s" };
    println!("💤 sleepmaxxing freed {} of RAM across {naps} nap{s} in {days} day{d}", human(kb));
    println!("   share it: github.com/xFlaviews/sleepmaxxing");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tally_sums_and_skips_garbage() {
        let (n, kb, first) = tally("200 1024\nnot a line\n100 2048\n300\n");
        assert_eq!((n, kb, first), (2, 3072, Some(100)));
    }

    #[test]
    fn human_units() {
        assert_eq!(human(512 * 1024), "512 MB");
        assert_eq!(human(3 * 1024 * 1024 / 2), "1.5 GB");
        assert_eq!(human(2 * 1024 * 1024 * 1024), "2.0 TB");
    }
}
