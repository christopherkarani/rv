//! Bringing work home.
//!
//! Nothing leaves the copy until the person has seen the list and said yes.
//! Files come home by copying, after `rv undo` has kept what they replace.
//! Commits come home as a Git bundle made inside the box, which is data and
//! runs nothing; the box's `.git` folder itself never does, because its
//! settings and hooks can start programs.

use std::path::PathBuf;

use rv_core::Result;
use rv_undo::Keeper;

use crate::ProjectCopy;

/// One path that differs between the box and the project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    /// The path inside the project.
    pub path: PathBuf,
    /// What the box did.
    pub kind: ChangeKind,
    /// Whether it needs a second look. These start unpicked.
    pub care: Option<Care>,
}

/// What the box did to a path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(missing_docs)]
pub enum ChangeKind {
    Added,
    Changed,
    Removed,
}

/// Why a change needs a second look.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Care {
    /// The person changed it too since the box started. Theirs stays; the
    /// box's version can be put beside it.
    BothChanged,
    /// Something on this machine runs it by itself: Git hooks, `.envrc`,
    /// editor tasks, agent settings.
    RunsByItself,
    /// A link that leads out of the project.
    LinkOutside,
    /// It holds a stand-in where a key was. The real value is put back.
    HeldAKey,
}

/// Everything the box changed, sorted by path.
///
/// # Errors
///
/// When a folder cannot be read. The box and its copy are then kept.
pub fn changes(_copy: &ProjectCopy) -> Result<Vec<Change>> {
    todo!("lane E")
}

/// What came home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Landed {
    /// How many files.
    pub files: usize,
    /// How many commits.
    pub commits: usize,
    /// The copy of what they replaced, for `rv undo`.
    pub kept: Option<String>,
}

/// Copies the picked changes into the project, after `keeper` has kept what
/// they replace. All or nothing: when one file fails, the kept copy is put
/// back.
///
/// # Errors
///
/// When a file cannot be kept or written. The copy stays, so nothing is lost.
pub fn bring_home(_copy: &ProjectCopy, _picked: &[Change], _keeper: &Keeper) -> Result<Landed> {
    todo!("lane E")
}
