//! Writes down every decision, one JSON line each, one file a month.
//!
//! A line is written with a single append, which the system keeps whole even
//! when several agents write at once. Nothing has to run for the log to work,
//! and `grep` reads it. A log that cannot be written never stops a command.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

use std::io::Write as _;
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Error, Hit, Host, Result, RuleId, Unread, verdict::Cut};
use serde::{Deserialize, Serialize};

/// One line of the log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    /// Short, unique, and what a person types after `rv why`.
    pub id: String,
    /// When.
    pub at: Timestamp,
    /// Which agent.
    pub host: Host,
    /// The agent's session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    /// The folder.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<PathBuf>,
    /// What happened.
    #[serde(flatten)]
    pub event: Event,
}

/// What a line records.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "kebab-case")]
pub enum Event {
    /// The guard answered a call.
    Judged {
        /// `shell`, `read` or `write`.
        kind: String,
        /// The command or path, with credentials taken out.
        what: String,
        /// Whether it was stopped.
        stopped: bool,
        /// Every rule that matched.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        rules: Vec<Matched>,
        /// What rv could not read.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        unread: Vec<Unread>,
        /// The copy `rv undo` can put back.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kept: Option<String>,
        /// How long the guard took.
        micros: u64,
    },
    /// A lent key was used.
    KeyUsed {
        /// The key's name.
        key: String,
        /// The host it went to.
        to: String,
        /// The request's method and path, without its query.
        request: String,
        /// What the API answered.
        status: Option<u16>,
    },
    /// Work came home from a box.
    BroughtHome {
        /// How many files.
        files: usize,
        /// The copy of what they replaced.
        kept: Option<String>,
    },
}

/// A rule that matched, and why it let the command run, if it did.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Matched {
    /// `core.git:reset-hard`.
    pub rule: RuleId,
    /// The cut that applied.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub let_go: Option<Cut>,
}

impl From<&Hit> for Matched {
    fn from(hit: &Hit) -> Self {
        Self { rule: hit.rule.clone(), let_go: hit.let_go }
    }
}

/// The log's folder.
#[derive(Debug, Clone)]
pub struct Log {
    folder: PathBuf,
}

impl Log {
    /// The log in `folder`, which is `Paths::log()`.
    #[must_use]
    pub fn at(folder: impl Into<PathBuf>) -> Self {
        Self { folder: folder.into() }
    }

    /// Adds a line.
    ///
    /// # Errors
    ///
    /// When the folder or file cannot be written. The hook ignores this.
    pub fn add(&self, entry: &Entry) -> Result<()> {
        let path = self.folder.join(format!("{}.jsonl", entry.at.strftime("%Y-%m")));
        let mut line = serde_json::to_vec(entry)
            .map_err(|e| Error::Damaged { path: path.clone(), why: e.to_string() })?;
        line.push(b'\n');
        let open = || std::fs::OpenOptions::new().append(true).create(true).mode(0o600).open(&path);
        let mut file = match open() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                private_folder(&self.folder).map_err(Error::file("Making", &self.folder))?;
                open()
            }
            other => other,
        }
        .map_err(Error::file("Writing", &path))?;
        file.write_all(&line).map_err(Error::file("Writing", &path))
    }

    /// The newest entries first, at most `most`, that `wanted` picks. Lines
    /// that do not parse are skipped: a newer rv may have written them.
    ///
    /// # Errors
    ///
    /// When a file exists and cannot be read. No log at all is an empty one.
    pub fn newest(&self, most: usize, wanted: impl Fn(&Entry) -> bool) -> Result<Vec<Entry>> {
        let mut found = Vec::new();
        for path in self.files()?.into_iter().rev() {
            let text = std::fs::read_to_string(&path).map_err(Error::file("Reading", &path))?;
            let entries = text.lines().rev().filter_map(|l| serde_json::from_str(l).ok());
            found.extend(entries.filter(|e| wanted(e)).take(most - found.len()));
            if found.len() == most {
                break;
            }
        }
        Ok(found)
    }

    fn files(&self) -> Result<Vec<PathBuf>> {
        let entries = match std::fs::read_dir(&self.folder) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(Error::file("Reading", &self.folder)(e)),
        };
        let mut files: Vec<PathBuf> = entries
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|e| e == "jsonl"))
            .collect();
        files.sort();
        Ok(files)
    }
}

/// Makes a folder only its owner can open.
fn private_folder(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt as _;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}

/// An id for an entry or a kept copy: the time in milliseconds and the
/// process, in base 32. Two agents cannot make the same one, and ids sort by
/// time.
#[must_use]
pub fn new_id(now: Timestamp) -> String {
    const DIGITS: &[u8; 32] = b"0123456789abcdefghjkmnpqrstvwxyz";
    let process = u64::from(std::process::id()) & 0xFFFF;
    let mut number = (now.as_millisecond().unsigned_abs() << 16) | process;
    let mut id: Vec<u8> = Vec::new();
    while number > 0 {
        id.extend(DIGITS.get((number % 32) as usize));
        number /= 32;
    }
    id.iter().rev().map(|b| char::from(*b)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(at: &str, what: &str) -> Entry {
        let at: Timestamp = at.parse().unwrap();
        Entry {
            id: new_id(at),
            at,
            host: Host::Claude,
            session: None,
            cwd: None,
            event: Event::Judged {
                kind: "shell".into(),
                what: what.into(),
                stopped: false,
                rules: Vec::new(),
                unread: Vec::new(),
                kept: None,
                micros: 900,
            },
        }
    }

    #[test]
    fn newest_first_across_months() {
        let folder = tempfile::tempdir().unwrap();
        let log = Log::at(folder.path().join("log"));
        assert_eq!(log.newest(5, |_| true).unwrap(), []);
        let old = entry("2026-11-30T10:00:00Z", "a");
        let new = entry("2026-12-01T10:00:00Z", "b");
        log.add(&old).unwrap();
        log.add(&new).unwrap();
        assert_eq!(log.newest(5, |_| true).unwrap(), [new.clone(), old]);
        assert_eq!(log.newest(1, |_| true).unwrap(), [new]);
    }

    #[test]
    fn many_writers_leave_whole_lines() {
        let folder = tempfile::tempdir().unwrap();
        let log = Log::at(folder.path());
        let long = "x".repeat(20_000);
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    for _ in 0..50 {
                        log.add(&entry("2026-12-01T10:00:00Z", &long)).unwrap();
                    }
                });
            }
        });
        assert_eq!(log.newest(1_000, |_| true).unwrap().len(), 400);
    }

    #[test]
    fn a_line_from_a_newer_rv_is_skipped() {
        let folder = tempfile::tempdir().unwrap();
        std::fs::write(folder.path().join("2026-12.jsonl"), "{\"event\":\"future\"}\n").unwrap();
        let log = Log::at(folder.path());
        log.add(&entry("2026-12-01T10:00:00Z", "a")).unwrap();
        assert_eq!(log.newest(9, |_| true).unwrap().len(), 1);
    }
}
