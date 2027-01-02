//! Writes down every decision, one JSON line each, one file a month.
//!
//! A line is written with a single append, which the system keeps whole even
//! when several agents write at once. Nothing has to run for the log to work,
//! and `grep` reads it. A log that cannot be written never stops a command.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod lines;

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
pub use rv_core::new_id;
use rv_core::{App, Error, Host, Result, Stop, Unread};
use serde::{Deserialize, Serialize};

/// One line of the log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    /// Short, unique, and what a person types after `rv why`.
    pub id: String,
    /// When.
    pub at: Timestamp,
    /// Which agent. `None` when an app did it that rv does not guard.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<Host>,
    /// The agent's session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    /// The folder.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<PathBuf>,
    /// The box it happened in, by the name of its run. The boxes of an agent
    /// in one project share a home, and so a log.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub in_box: Option<String>,
    /// What happened.
    #[serde(flatten)]
    pub event: Event,
}

/// Why there is no copy of something that a command deletes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum NotKept {
    /// Its name is only known once the command runs: `rm -rf "$DIR"`.
    Unnamed,
    /// The same, but rv kept the project in case. Only what goes elsewhere has
    /// no copy.
    Elsewhere,
    /// The copy could not be written.
    Failed,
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
        /// The card the agent got, when it was.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        stop: Option<Box<Stop>>,
        /// What rv could not read.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        unread: Vec<Unread>,
        /// The copy `rv undo` can put back.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kept: Option<String>,
        /// Why something it deletes is in no copy at all.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        not_kept: Option<NotKept>,
        /// How long the guard took.
        micros: u64,
        /// The agent's own name for the call. [`Event::Ended`] has it too.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        call: Option<String>,
        /// The files that a file tool writes, and their lines.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        changes: Vec<Came>,
    },
    /// An agent used a tool that rv does not know, and it is given what a shell
    /// or a file tool is given. It ran, and nobody judged it.
    Unchecked {
        /// The agent's name for the tool. Never what it was asked.
        tool: String,
    },
    /// The person sent the agent a message.
    Asked {
        /// What it says, with keys taken out.
        words: String,
    },
    /// A call that ran is over.
    Ended {
        /// The agent's own name for it, or the id of the call's entry when the
        /// agent gives it none.
        call: String,
        /// Whether it failed. `None` when the agent does not say.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        failed: Option<bool>,
        /// Whether what it printed says that tests passed.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tests: Option<bool>,
    },
    /// The agent can't go on before the person says something.
    Waits {
        /// What it asks, with keys taken out.
        words: String,
    },
    /// The agent is done with what it was asked, or stopped.
    Answered {
        /// The last thing it said, with keys taken out. Nothing when it was
        /// interrupted.
        words: String,
        /// Something it started runs on, and it goes on when that is over.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        busy: bool,
        /// It ended with an error.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        failed: bool,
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
        /// How many calls this line stands for: this one, and those since the
        /// last line about the key.
        #[serde(default = "one", skip_serializing_if = "is_one")]
        times: u32,
    },
    /// A program reached a site through rv, with or without a key. The first
    /// connection to a site has a line of its own; those after it are counted
    /// and written down together a few seconds later.
    Reached {
        /// The host.
        to: String,
        /// How many connections this line stands for.
        #[serde(default = "one", skip_serializing_if = "is_one")]
        times: u32,
    },
    /// An agent used an MCP server.
    Served {
        /// Which app asked.
        app: App,
        /// Which server.
        server: String,
        /// Which of its tools. Never what was asked: that can hold anything.
        tool: String,
        /// Whether the answer was an error.
        failed: bool,
        /// How long it took.
        millis: u64,
    },
    /// Work came home from a box.
    BroughtHome {
        /// How many files.
        files: usize,
        /// The copy of what they replaced.
        kept: Option<String>,
        /// The first [`MOST_FILES`] of them.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        changed: Vec<Came>,
    },
    /// A box ended, and its work is home or nothing had changed. The line
    /// names its project, which the log inside cannot know.
    BoxEnded {
        /// When it began.
        began: Timestamp,
    },
}

impl Event {
    /// Whether it is about the talk between an agent and its person. Only
    /// `rv term` shows that, and only to a person.
    #[must_use]
    pub const fn is_talk(&self) -> bool {
        matches!(
            self,
            Self::Asked { .. } | Self::Ended { .. } | Self::Waits { .. } | Self::Answered { .. }
        )
    }
}

/// How many files a line names when a box brings its work home.
pub const MOST_FILES: usize = 200;

/// A file that came home from a box, or that an agent wrote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Came {
    /// Its path in the project.
    pub path: String,
    /// How many lines are new.
    pub added: usize,
    /// How many are gone.
    pub removed: usize,
}

const fn one() -> u32 {
    1
}

#[allow(clippy::trivially_copy_pass_by_ref)]
const fn is_one(times: &u32) -> bool {
    *times == 1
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

    /// Every entry, newest first. Only as much of the log is read as is
    /// asked for. Lines that do not parse are skipped: a newer rv may have
    /// written them.
    ///
    /// # Errors
    ///
    /// When the folder cannot be read, or, for one item, a file. No log at all
    /// is an empty one.
    pub fn entries(&self) -> Result<impl Iterator<Item = Result<Entry>> + use<>> {
        Ok(self.lines()?.filter_map(|line| line.map(|line| parse(&line)).transpose()))
    }

    /// The newest entries first, at most `most`, that `wanted` picks.
    ///
    /// # Errors
    ///
    /// When a file exists and cannot be read. No log at all is an empty one.
    pub fn newest(&self, most: usize, wanted: impl Fn(&Entry) -> bool) -> Result<Vec<Entry>> {
        self.entries()?.filter(|e| e.as_ref().map_or(true, &wanted)).take(most).collect()
    }

    /// What is added from now on. Entries that were there before come from
    /// [`Self::entries`], asked for after this: one that is written in between
    /// is in both.
    #[must_use]
    pub fn follow(&self) -> Follow {
        let mut follow = Follow { log: self.clone(), seen: HashMap::new() };
        for path in self.files().unwrap_or_default() {
            let length = path.metadata().map_or(0, |file| file.len());
            follow.seen.insert(path, length);
        }
        follow
    }

    /// The newest entry with this id, or with an id that ends in it.
    ///
    /// # Errors
    ///
    /// When there is none, or a file cannot be read.
    pub fn find(&self, id: &str) -> Result<Entry> {
        for line in self.lines()?.filter(|_| !id.is_empty()) {
            let line = line?;
            // Only a line with this id is worth parsing.
            let Some(start) = last_start(&line) else { continue };
            let own = line.get(start + START.len()..).unwrap_or(&[]);
            if own.split(|b| *b == b'"').next().is_some_and(|own| own.ends_with(id.as_bytes()))
                && let Some(entry) = parse(&line)
            {
                return Ok(entry);
            }
        }
        let id = id.replace(char::is_control, "?");
        Err(Error::NotFound {
            what: format!("Nothing in the log is called {id}."),
            try_this: Some("rv log"),
        })
    }

    fn lines(&self) -> Result<impl Iterator<Item = Result<Vec<u8>>> + use<>> {
        let files = self.files()?.into_iter().rev();
        Ok(files.flat_map(|path| {
            let (lines, failed) = match lines::Backwards::open(&path) {
                Ok(lines) => (Some(lines), None),
                Err(e) => (None, Some(Err(e))),
            };
            let lines = lines.into_iter().flatten().chain(failed);
            lines.map(move |line| line.map_err(Error::file("Reading", &path)))
        }))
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

/// Reads a log while others write to it.
#[derive(Debug)]
pub struct Follow {
    log: Log,
    /// How far each file was read.
    seen: HashMap<PathBuf, u64>,
}

impl Follow {
    /// What was added since the last time, the oldest first. What cannot be
    /// read now comes the next time.
    pub fn more(&mut self) -> Vec<Entry> {
        let mut all = Vec::new();
        for path in self.log.files().unwrap_or_default() {
            let seen = self.seen.get(&path).copied().unwrap_or(0);
            let length = path.metadata().map_or(0, |file| file.len());
            // Somebody cleared it.
            let seen = if length < seen { 0 } else { seen };
            if length == seen {
                continue;
            }
            let mut bytes = Vec::new();
            let read = File::open(&path).and_then(|mut file| {
                file.seek(SeekFrom::Start(seen))?;
                file.read_to_end(&mut bytes)
            });
            if read.is_err() {
                continue;
            }
            // The end of a line may still be on its way.
            let whole = bytes.iter().rposition(|byte| *byte == b'\n').map_or(0, |at| at + 1);
            bytes.truncate(whole);
            all.extend(bytes.split(|byte| *byte == b'\n').filter_map(parse));
            self.seen.insert(path, seen + whole as u64);
        }
        all
    }
}

/// How every line starts. Inside a value, the quotes would be escaped.
const START: &[u8] = b"{\"id\":\"";

/// Where the last entry in a line starts. When the disk was full, half an
/// entry can stand in front of a whole one.
fn last_start(line: &[u8]) -> Option<usize> {
    line.windows(START.len()).rposition(|part| part == START)
}

fn parse(line: &[u8]) -> Option<Entry> {
    serde_json::from_slice(line).ok().or_else(|| {
        let start = last_start(line).filter(|start| *start > 0)?;
        serde_json::from_slice(line.get(start..)?).ok()
    })
}

/// Makes a folder only its owner can open.
fn private_folder(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt as _;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(at: &str, what: &str) -> Entry {
        let at: Timestamp = at.parse().unwrap();
        Entry {
            id: new_id(at),
            at,
            host: Some(Host::Claude),
            session: None,
            cwd: None,
            in_box: None,
            event: Event::Judged {
                kind: "shell".into(),
                what: what.into(),
                stopped: false,
                stop: None,
                unread: Vec::new(),
                kept: None,
                not_kept: None,
                micros: 900,
                call: None,
                changes: Vec::new(),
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
    fn half_a_line_costs_only_itself() {
        let folder = tempfile::tempdir().unwrap();
        let log = Log::at(folder.path());
        let path = folder.path().join("2026-12.jsonl");
        let (a, b) =
            (entry("2026-12-01T10:00:00Z", "a \"{\"id\":\""), entry("2026-12-01T10:00:01Z", "b"));
        log.add(&a).unwrap();
        let whole = std::fs::read(&path).unwrap();
        // The disk was full after 40 bytes; then there was room again.
        std::fs::write(&path, [&whole, &whole[..40]].concat()).unwrap();
        log.add(&b).unwrap();
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\xff\xfe\0\n{")
            .unwrap();
        assert_eq!(log.newest(9, |_| true).unwrap(), [b.clone(), a.clone()]);
        assert_eq!(log.find(&a.id).unwrap(), a);
        assert_eq!(log.find(&b.id[4..]).unwrap(), b);
        for wrong in ["", "nope", "\"", "\u{1b}[2J"] {
            assert_eq!(log.find(wrong).unwrap_err().exit_code(), 2, "{wrong:?}");
        }
    }

    #[test]
    fn a_log_can_be_followed() {
        let folder = tempfile::tempdir().unwrap();
        let log = Log::at(folder.path());
        log.add(&entry("2026-11-30T10:00:00Z", "a")).unwrap();
        let mut follow = log.follow();
        assert_eq!(follow.more(), []);
        let (b, c) = (entry("2026-11-30T10:00:01Z", "b"), entry("2026-12-01T10:00:00Z", "c"));
        log.add(&b).unwrap();
        log.add(&c).unwrap();
        assert_eq!(follow.more(), [b, c]);
        assert_eq!(follow.more(), []);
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
