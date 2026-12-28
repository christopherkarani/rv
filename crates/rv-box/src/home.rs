//! Bringing work home.
//!
//! All of it comes, at once, after `rv undo` has kept what it replaces. What
//! both sides changed is not overwritten: the box's version goes beside the
//! person's. Files that this computer would run by itself wait for a yes.
//! Commits come through `git fetch`, which checks what it takes; the box's
//! `.git` folder itself never does, because its settings and hooks can start
//! programs.

mod agent_hooks;
mod care;
mod commits;
mod compare;
mod held;
mod land;
mod lines;
mod place;
mod settings;

use std::path::PathBuf;

use rv_core::Result;
use serde::{Deserialize, Serialize};

use crate::ProjectCopy;
pub use held::{Stands, Waiting, waiting};
pub use land::{Held, Landed, Landing};

/// What came out of a box, next to what the person did meanwhile.
#[derive(Debug)]
pub struct Homecoming {
    /// Everything the box changed, sorted by path.
    pub changes: Vec<Change>,
    files: compare::Compared,
    commits: Option<commits::Commits>,
}

/// One path that differs between the box and the project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    /// The path inside the project.
    pub path: PathBuf,
    /// What the box did.
    pub kind: ChangeKind,
    /// What becomes of it.
    pub fate: Fate,
    /// How many lines came and went.
    pub lines: Lines,
    /// The box moved a stand-in, or made a copy of one, so rv does not put
    /// the key in its place.
    pub holds_stand_in: bool,
    steps: Vec<compare::Step>,
}

/// What the box did to a path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(missing_docs)]
pub enum ChangeKind {
    Added,
    Changed,
    Removed,
}

/// What becomes of a change.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Fate {
    /// It comes home as it is.
    Lands,
    /// The person changed it too, so the box's version comes under this name.
    Beside(PathBuf),
    /// The box removed what the person changed. It stays.
    Stays,
    /// This computer would run it by itself, and when. It waits for a yes:
    /// [`Homecoming::let_in`].
    Runs(&'static str),
    /// It never comes home by itself, and why.
    Held(&'static str),
}

/// Lines that came and went.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[allow(missing_docs)]
pub struct Lines {
    pub added: usize,
    pub removed: usize,
}

impl Homecoming {
    /// Compares the copy with the project. Changes nothing in either.
    ///
    /// # Errors
    ///
    /// When a folder cannot be read. The box's work is all still there then.
    pub fn look(copy: &ProjectCopy) -> Result<Self> {
        let mut files = compare::compare(copy)?;
        let commits = commits::Commits::look(copy)?;
        Ok(Self { changes: std::mem::take(&mut files.changes), files, commits })
    }

    /// What a box that still runs has changed so far, sorted by path. Commits
    /// are left out.
    ///
    /// # Errors
    ///
    /// When a folder cannot be read.
    pub fn so_far(copy: &ProjectCopy) -> Result<Vec<Change>> {
        compare::so_far(copy).map(|compared| compared.changes)
    }

    /// Whether the box changed nothing at all.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.changes.is_empty() && self.commits.is_none()
    }

    /// What waits for a yes, and when it would run.
    pub fn questions(&self) -> impl Iterator<Item = (&Change, &'static str)> {
        self.changes.iter().filter_map(|change| match change.fate {
            Fate::Runs(when) => Some((change, when)),
            _ => None,
        })
    }

    /// The person said yes to a change that [`Self::questions`] gave.
    pub fn let_in(&mut self, path: &std::path::Path) {
        let asked = self.changes.iter_mut().find(|change| change.path == path);
        if let Some(change) = asked.filter(|change| matches!(change.fate, Fate::Runs(_))) {
            change.fate = Fate::Lands;
        }
    }
}
