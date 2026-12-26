//! The log that rv writes inside the boxes of an agent, read from out here
//! while they run.
//!
//! It lies in the agent's home, and the agent can write there too. So it is
//! read as [`crate::talk`] reads: only a plain file, no link anywhere on the
//! way, and never more than a bounded part of it. Whoever asks takes every
//! word in it as the agent's.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::PathBuf;

use rustix::fs::{Mode, OFlags, open, openat};

/// How much of it one look reads. The newest part, when there is more.
const MOST_BYTES: u64 = 1024 * 1024;
/// How many lines one look gives. The newest, when there are more.
const MOST_LINES: usize = 2_000;

/// The log of one agent's boxes.
#[derive(Debug)]
pub struct Journal {
    home: PathBuf,
    /// How far each file was read.
    seen: HashMap<String, u64>,
}

impl Journal {
    /// The one in an agent's home, which need not be there yet.
    #[must_use]
    pub fn of(home: impl Into<PathBuf>) -> Self {
        Self { home: home.into(), seen: HashMap::new() }
    }

    /// The whole lines that came into a month's file since the last look, the
    /// oldest first. `month` is `2026-12`.
    pub fn look(&mut self, month: &str) -> Vec<Vec<u8>> {
        self.read(month).unwrap_or_default()
    }

    fn read(&mut self, month: &str) -> Option<Vec<Vec<u8>>> {
        let mut file = self.open(month)?;
        let length = file.metadata().ok().filter(std::fs::Metadata::is_file)?.len();
        let seen = self.seen.get(month).copied().unwrap_or(0);
        // A file that got shorter is another one.
        let seen = if seen > length { 0 } else { seen };
        let from = seen.max(length.saturating_sub(MOST_BYTES));
        file.seek(SeekFrom::Start(from)).ok()?;
        let mut bytes = Vec::new();
        file.take(MOST_BYTES).read_to_end(&mut bytes).ok()?;
        // The end of a line may still be on its way.
        let whole = bytes.iter().rposition(|byte| *byte == b'\n').map_or(0, |at| at + 1);
        bytes.truncate(whole);
        self.seen.insert(month.to_owned(), from + whole as u64);
        let mut lines: Vec<Vec<u8>> =
            bytes.split(|byte| *byte == b'\n').map(<[u8]>::to_vec).collect();
        if from > seen {
            // It starts in the middle of a line.
            lines.drain(..1.min(lines.len()));
        }
        lines.retain(|line| !line.is_empty());
        lines.drain(..lines.len().saturating_sub(MOST_LINES));
        Some(lines)
    }

    /// Opens every folder on the way by its name in the one before, so that
    /// none of them can be a link.
    fn open(&self, month: &str) -> Option<File> {
        let folder = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let mut at = open(&self.home, folder, Mode::empty()).ok()?;
        for name in [rv_core::paths::ROOT_NAME, "log"] {
            at = openat(&at, name, folder, Mode::empty()).ok()?;
        }
        // A pipe would keep rv waiting.
        let file = OFlags::RDONLY | OFlags::NONBLOCK | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        openat(&at, format!("{month}.jsonl"), file, Mode::empty()).ok().map(File::from)
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write as _;
    use std::os::unix::fs::symlink;
    use std::path::Path;

    use super::*;

    const MONTH: &str = "2026-12";

    fn world() -> (tempfile::TempDir, PathBuf, Journal) {
        let home = tempfile::tempdir().unwrap();
        let log = home.path().join(".rv2/log");
        std::fs::create_dir_all(&log).unwrap();
        let journal = Journal::of(home.path());
        (home, log.join("2026-12.jsonl"), journal)
    }

    fn add(path: &Path, text: &[u8]) {
        let mut file = File::options().create(true).append(true).open(path).unwrap();
        file.write_all(text).unwrap();
    }

    #[test]
    fn each_look_gives_what_is_new_in_whole_lines() {
        let (_home, path, mut journal) = world();
        assert!(journal.look(MONTH).is_empty());
        add(&path, b"one\ntwo\nthr");
        assert_eq!(journal.look(MONTH), [b"one", b"two"]);
        assert!(journal.look(MONTH).is_empty());
        add(&path, b"ee\n");
        assert_eq!(journal.look(MONTH), [b"three"]);
        std::fs::write(&path, "new\n").unwrap();
        assert_eq!(journal.look(MONTH), [b"new"]);
    }

    #[test]
    fn a_box_cannot_lead_it_somewhere_else() {
        let (home, path, mut journal) = world();
        let secret = home.path().join("secret");
        std::fs::write(&secret, "mine\n").unwrap();
        symlink(&secret, &path).unwrap();
        assert!(journal.look(MONTH).is_empty());
        // A pipe would keep it waiting.
        std::fs::remove_file(&path).unwrap();
        assert!(std::process::Command::new("mkfifo").arg(&path).status().unwrap().success());
        assert!(journal.look(MONTH).is_empty());
        std::fs::remove_file(&path).unwrap();
        std::fs::create_dir(&path).unwrap();
        assert!(journal.look(MONTH).is_empty());
        // Nor by a folder on the way.
        std::fs::remove_dir(&path).unwrap();
        let elsewhere = home.path().join("elsewhere");
        std::fs::create_dir(&elsewhere).unwrap();
        std::fs::write(elsewhere.join("2026-12.jsonl"), "mine\n").unwrap();
        std::fs::remove_dir(path.parent().unwrap()).unwrap();
        symlink(&elsewhere, path.parent().unwrap()).unwrap();
        assert!(journal.look(MONTH).is_empty());
    }

    #[test]
    fn a_box_cannot_keep_it_reading() {
        let (_home, path, mut journal) = world();
        let line = format!("{}\n", "x".repeat(99));
        add(&path, line.repeat(30_000).as_bytes());
        let lines = journal.look(MONTH);
        assert_eq!(lines.len(), MOST_LINES);
        assert!(lines.iter().all(|line| line.len() == 99));
        // What was passed over does not come later.
        assert!(journal.look(MONTH).is_empty());
        // One line without an end is no line.
        add(&path, &vec![b'y'; 2 * 1024 * 1024]);
        assert!(journal.look(MONTH).is_empty());
    }
}
