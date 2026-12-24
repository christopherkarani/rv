//! Keeps a copy before a command deletes or overwrites, and puts it back.
//!
//! Two halves. [`losses`] is a pure question: what would this command take
//! away? [`Keeper`] does the disk work: copy those things into rv's folder,
//! list what is kept, put a copy back.
//!
//! The copy is a best effort. When it takes too long, is too big, or fails,
//! the command still runs and the log says that nothing was kept. rv never
//! writes into the project's own Git data; it copies files and remembers
//! where branches pointed.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod keeper;
mod losses;

use std::path::PathBuf;
use std::time::Duration;

use jiff::Timestamp;
use rv_core::Host;
use serde::{Deserialize, Serialize};

pub use keeper::Keeper;
pub use losses::losses;

/// Something a command would take away.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Loss {
    /// Files or folders that are deleted, overwritten or moved over. May
    /// hold a glob, which the keeper expands as the shell would.
    Paths(Vec<PathBuf>),
    /// Changes in a Git project that are not committed: `git reset --hard`,
    /// `git checkout .`, `git clean -fd`.
    Uncommitted {
        /// A folder inside the project.
        within: PathBuf,
        /// Only these paths, or everything.
        only: Option<Vec<PathBuf>>,
        /// Whether files Git does not know are lost too (`git clean`).
        unknown_files: bool,
    },
    /// A branch, tag or stash entry that would no longer be reachable.
    Reference {
        /// A folder inside the project.
        within: PathBuf,
        /// `refs/heads/feature`, `stash@{0}`.
        name: String,
    },
}

/// How much the keeper may spend on one command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Budget {
    /// Wall time. The agent is waiting.
    pub time: Duration,
    /// Files and folders looked at.
    pub entries: usize,
    /// Bytes really written. Files cloned by the file system cost nothing.
    pub bytes: u64,
}

impl Default for Budget {
    fn default() -> Self {
        Self { time: Duration::from_secs(2), entries: 50_000, bytes: 512 * 1024 * 1024 }
    }
}

/// What a kept copy holds. Written as `copy.json` in the copy's folder, last,
/// so a copy without one is unfinished and is swept.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Copy {
    /// The same id as the log line.
    pub id: String,
    /// When it was made.
    pub at: Timestamp,
    /// Which agent ran the command.
    pub host: Host,
    /// The command, with credentials taken out.
    pub command: String,
    /// The Git project it was in.
    pub project: Option<PathBuf>,
    /// Files and folders, by where they were.
    pub files: Vec<KeptFile>,
    /// Where branches and stashes pointed.
    pub references: Vec<KeptReference>,
    /// What could not be kept, in plain sentences.
    pub missing: Vec<String>,
    /// Set when it was put back, so that a second `rv undo` says so.
    #[serde(default)]
    pub put_back: Option<Timestamp>,
}

/// One file or folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptFile {
    /// Its full path before the command.
    pub was_at: PathBuf,
    /// Its place inside the copy's folder: `files/0001`. `None` for a path
    /// that did not exist, which undo then removes.
    pub kept_at: Option<PathBuf>,
}

/// One reference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptReference {
    /// Its full name.
    pub name: String,
    /// The commit it named.
    pub commit: String,
}

/// What `rv undo` did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PutBack {
    /// How many files and folders are back.
    pub files: usize,
    /// How many references are back.
    pub references: usize,
    /// The copy of what stood there just before, so undo can be undone.
    pub replaced: Option<String>,
}
