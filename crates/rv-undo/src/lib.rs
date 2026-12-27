//! Keeps a copy before a command deletes or overwrites, and puts it back.
//!
//! Two halves. [`losses`] is a pure question: what would this command take
//! away? [`Keeper`] does the disk work: copy those things into rv's folder,
//! list what is kept, put a copy back.
//!
//! The copy is a best effort. When it takes too long, is too big, or fails,
//! the command still runs, and the copy says what is not in it. While it
//! keeps, rv never writes into the project's own Git data; it copies files
//! and remembers where branches pointed. Only `rv undo` moves a branch back.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod contents;
mod files;
mod find;
mod git;
mod keep;
mod keep_git;
mod keeper;
mod key_files;
mod losses;
mod missing;
mod names;
mod now;
mod put;
mod put_git;
mod since;
mod staged;
#[cfg(test)]
mod whole_tests;

// The tests in `tests/` run once more in here, with folders copied in one go.
#[cfg(test)]
extern crate self as rv_undo;

use std::path::PathBuf;
use std::time::Duration;

use jiff::Timestamp;
use rv_core::Host;
use serde::{Deserialize, Serialize};

pub use files::copy_file;
pub use find::is_made_again;
pub use keeper::Keeper;
pub use losses::{Doubt, Folders, Losses, losses, losses_in_scripts};
pub use since::{Changed, Since};

/// Something a command would take away.
///
/// Paths are full paths, not looked up on the disk. One may hold `*`, `?`,
/// `[…]` or `**`. The keeper takes a file of exactly that name and also
/// everything the shell would make of it, so a file called `[id].tsx` is safe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Loss {
    /// Files or folders that are deleted. A `*`, `?` or `[` stands for others,
    /// as in a shell.
    Paths(Vec<PathBuf>),
    /// The same for exactly these, whatever their names hold.
    Exactly(Vec<PathBuf>),
    /// Something is written to `at`. Where `at` is a folder, each of `from`
    /// lands in it under its own name.
    Onto {
        /// The file or folder written to.
        at: PathBuf,
        /// What is put there. One that ends in `/` may also put its contents
        /// there. Empty when rv cannot tell; then a folder is kept whole.
        from: Vec<PathBuf>,
        /// The sources are gone afterwards. When something is lost at `at`,
        /// they are kept too, so that undo can give them their old names.
        moves: bool,
    },
    /// An archive or a patch that writes over the files it names.
    Listed {
        /// The archive or patch.
        list: PathBuf,
        /// How to read it.
        kind: List,
        /// The folder its names are relative to.
        into: PathBuf,
    },
    /// Files that are new, or replace old ones. Undo removes the new ones.
    New(Vec<PathBuf>),
    /// Work in a Git project that is not committed.
    Uncommitted {
        /// The folder the command runs in.
        within: PathBuf,
        /// Only these, as they were given to Git. `None` for everything.
        only: Option<Vec<String>>,
        /// Where the files' new contents come from.
        to: Target,
    },
    /// Files Git does not know: `git clean`.
    Unknown {
        /// The folder the command runs in.
        within: PathBuf,
        /// Only these, as they were given to Git. Empty for everything.
        only: Vec<String>,
        /// Which files.
        which: Unknown,
        /// Whether whole folders go too (`-d`).
        folders: bool,
        /// Whether other projects inside this one go too (`-ff`).
        projects: bool,
    },
    /// Branches, tags or stash entries that would be gone, or point somewhere
    /// else.
    References {
        /// A folder inside the project.
        within: PathBuf,
        /// `refs/heads/feature`, `stash@{0}`, or `stash` for all entries.
        names: Vec<String>,
    },
    /// A second working folder of a project, and what Git knows about it:
    /// `git worktree remove --force`.
    Worktree(PathBuf),
}

/// A file that names other files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum List {
    /// Anything `tar -t` reads.
    Tar,
    /// A zip file.
    Zip,
    /// A diff.
    Patch,
}

/// Where Git takes a file's new contents from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    /// From what is staged: `git checkout -- file`.
    Staged,
    /// From the last commit: `git reset --hard`.
    Head,
    /// From this commit or branch: `git reset --hard origin/main`.
    Revision(String),
    /// Back to where the merge or rebase began: `git rebase --abort`.
    Start,
    /// rv cannot tell: `git reset --hard "$BASE"`. Also for what always
    /// changes the list of staged files: `git rm`.
    Unclear,
}

/// Which files `git clean` takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unknown {
    /// Those that no ignore file names.
    NotIgnored,
    /// `-x`: those and the ignored ones.
    All,
    /// `-X`: only the ignored ones.
    Ignored,
}

/// How much the keeper may spend on one command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Budget {
    /// Wall time. The agent is waiting, but what is not copied by then is gone.
    pub time: Duration,
    /// Wall time for what a tool makes again, and for a copy in case, which
    /// most often brings nothing back.
    pub quick: Duration,
    /// Files and folders looked at.
    pub entries: usize,
    /// Bytes really written. Files cloned by the file system cost nothing.
    pub bytes: u64,
}

impl Default for Budget {
    fn default() -> Self {
        // Agents give up on rv after 20 or 30 seconds.
        Self {
            time: Duration::from_secs(10),
            quick: Duration::from_secs(2),
            entries: 200_000,
            bytes: 512 * 1024 * 1024,
        }
    }
}

impl Budget {
    /// No limit but the disk, for a person who waits: `rv undo`.
    #[must_use]
    pub const fn unlimited() -> Self {
        let day = Duration::from_secs(24 * 60 * 60);
        Self { time: day, quick: day, entries: usize::MAX, bytes: u64::MAX }
    }

    const fn is_unlimited(&self) -> bool {
        self.entries == usize::MAX
    }
}

/// What a kept copy holds. Written as `copy.json` in the copy's folder, last,
/// so a copy without one is unfinished and is swept. The files inside kept
/// folders are listed in `contents.jsonl` beside it.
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
    /// The Git project it was in, or the folder it ran in.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "names::maybe")]
    pub project: Option<PathBuf>,
    /// Files and folders, by where they were.
    pub files: Vec<KeptFile>,
    /// Where branches, tags and stashes pointed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub references: Vec<KeptReference>,
    /// Where each Git project it touched stood.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub git: Vec<KeptGit>,
    /// What is not in the copy, in plain sentences.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missing: Vec<String>,
    /// The same in a few words, without what tools make again. For the line
    /// when the command runs; the record has the sentences.
    #[serde(skip)]
    pub lost: Option<String>,
    /// The size of the files in it.
    pub bytes: u64,
    /// The copy that `rv undo` was putting back when it made this one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub undoes: Option<String>,
    /// Set when it was put back, so that a second `rv undo` says so.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub put_back: Option<Timestamp>,
}

impl Loss {
    /// Whether files are gone afterwards, and not only changed or moved.
    #[must_use]
    pub const fn deletes(&self) -> bool {
        match self {
            Self::Paths(paths) | Self::Exactly(paths) => !paths.is_empty(),
            Self::Unknown { .. } | Self::Worktree(_) => true,
            _ => false,
        }
    }
}

impl Copy {
    /// How many files, links included, it brings back that no tool makes
    /// again. When there is one, all of them count, as everywhere else.
    #[must_use]
    pub fn worth_telling(&self) -> u64 {
        let own = || self.files.iter().filter(|f| f.of_git.is_none() && f.kind != Kind::Nothing);
        let project = self.project.as_deref();
        let is_own_work = |file: &KeptFile| {
            let inside = project.and_then(|project| file.was_at.strip_prefix(project).ok());
            let mut above = inside.unwrap_or(&file.was_at).ancestors();
            !above.any(|part| {
                let whole = project.map_or_else(|| part.to_owned(), |project| project.join(part));
                !part.as_os_str().is_empty() && is_made_again(&whole)
            })
        };
        if !own().any(|file| file.in_it() > 0 && is_own_work(file)) {
            return 0;
        }
        own().map(KeptFile::in_it).sum()
    }

    /// How many files the command made. Putting the copy back removes them.
    #[must_use]
    pub fn new_files(&self) -> usize {
        // A copy from before they were counted holds at least the one.
        let least = |f: &KeptFile| u64::from(f.kind == Kind::Nothing && f.folders == 0);
        let all: u64 = self.files.iter().map(|file| file.new.max(least(file))).sum();
        usize::try_from(all).unwrap_or(usize::MAX)
    }

    /// Whether putting it back is worth offering. A copy that `rv undo` made
    /// can hold nothing but names of files to remove again. So can one of
    /// work that came home from a box, and there that is the point.
    #[must_use]
    pub fn brings_back(&self) -> bool {
        self.files.iter().any(|f| f.entries > 0 && f.kind != Kind::Nothing && f.of_git.is_none())
            || self.references.iter().any(|r| r.commit.is_some())
            || (self.undoes.is_none() && (!self.git.is_empty() || self.new_files() > 0))
    }

    /// Whether something in it was kept in case. Then ask [`Keeper::now`] what
    /// it would bring back.
    #[must_use]
    pub fn is_in_case(&self) -> bool {
        self.files.iter().any(|file| file.only.is_some())
    }
}

#[allow(clippy::trivially_copy_pass_by_ref, reason = "serde asks with a reference")]
const fn is_zero(number: &u64) -> bool {
    *number == 0
}

/// One file or folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptFile {
    /// Its full path before the command. Links in it are resolved, except the
    /// last name, which may itself be a link.
    #[serde(with = "names")]
    pub was_at: PathBuf,
    /// What it was.
    pub kind: Kind,
    /// How many files, links and folders were kept, itself included.
    pub entries: u64,
    /// How many of them are folders.
    #[serde(default)]
    pub folders: u64,
    /// How many files were not there. Undo removes them.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub new: u64,
    /// Set for Git's own notes about a merge or rebase in progress: the
    /// place in [`Copy::git`] they belong to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub of_git: Option<usize>,
    /// Set when it was kept in case, because nobody could tell what the
    /// command deletes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub only: Option<Only>,
}

impl KeptFile {
    /// How many files and links that is.
    #[must_use]
    pub const fn in_it(&self) -> u64 {
        self.entries.saturating_sub(self.folders + self.new)
    }
}

/// What undo brings back of something that was kept in case. It never changes
/// a file that is still there and holds something.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Only {
    /// Each file of it that is gone by then, or empty.
    Missing,
    /// All of it, when nothing of it is there. Half of a `.git` folder from
    /// then and half from now fit nothing.
    Whole,
}

/// What was at a path.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[allow(missing_docs)]
pub enum Kind {
    File,
    Link,
    Folder,
    /// Nothing was there, or names in it were missing. Undo removes them.
    Nothing,
}

/// One branch, tag or stash entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptReference {
    /// A folder of its project, where Git can run.
    #[serde(with = "names")]
    pub within: PathBuf,
    /// Its full name. A stash entry is `refs/stash`.
    pub name: String,
    /// The commit it named. `None` when it was not there.
    pub commit: Option<String>,
    /// The commit it names once the change is made, when rv can tell. Undo
    /// moves it back only while it still does.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub then: Option<String>,
    /// The message of a stash entry.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// A branch's own settings, such as where it is pushed to.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub settings: Vec<(String, String)>,
}

/// Where a Git project stood.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptGit {
    /// The folder the command ran in.
    #[serde(with = "names")]
    pub within: PathBuf,
    /// What the command was limited to. Then `HEAD` stayed where it was.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub only: Option<Vec<String>>,
    /// The commit `HEAD` named. `None` before the first one.
    pub head: Option<String>,
    /// The branch it was on, such as `refs/heads/main`. `None` when it was on
    /// no branch.
    pub branch: Option<String>,
    /// The commit `HEAD` names once the change is made, when rv can tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub then: Option<String>,
    /// The kept copy of the list of staged files.
    pub staged: Option<u32>,
}

/// What `rv undo` did.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PutBack {
    /// How many files and links are back.
    pub files: usize,
    /// How many folders are back.
    pub folders: usize,
    /// How many files that were not there before are gone again.
    pub removed: usize,
    /// How many branches, tags and stash entries are back.
    pub references: usize,
    /// Whether Git's list of staged files, or the branch, was put back.
    pub git: bool,
    /// The copy of what stood there just before, so undo can be undone.
    pub replaced: Option<String>,
    /// What was not put back, in plain sentences.
    pub left: Vec<String>,
}

impl PutBack {
    /// Whether anything changed.
    #[must_use]
    pub const fn did_something(&self) -> bool {
        self.files + self.folders + self.removed + self.references > 0 || self.git
    }
}
