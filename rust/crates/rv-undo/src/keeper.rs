//! The disk half of undo.

use std::path::PathBuf;

use rv_core::{Host, Result};

use crate::{Budget, Copy, Loss, PutBack};

/// Keeps copies in one folder, `Paths::undo()`.
#[derive(Debug, Clone)]
pub struct Keeper {
    folder: PathBuf,
}

impl Keeper {
    /// Total space all copies may take. The oldest go first.
    pub const MOST_BYTES: u64 = 5 * 1024 * 1024 * 1024;
    /// How long a copy is kept.
    pub const MOST_DAYS: u32 = 14;

    /// A keeper for `folder`.
    #[must_use]
    pub fn at(folder: impl Into<PathBuf>) -> Self {
        Self { folder: folder.into() }
    }

    /// The folder copies live in.
    #[must_use]
    pub fn folder(&self) -> &std::path::Path {
        &self.folder
    }

    /// Copies what `losses` names, before the command runs. `None` when
    /// nothing was there to lose. Uses file-system clones where it can
    /// (APFS, Btrfs, XFS) and plain copies inside `budget` elsewhere.
    ///
    /// # Errors
    ///
    /// When rv's own folder cannot be written. A file that cannot be copied
    /// is not an error; it is named in [`Copy::missing`].
    pub fn keep(
        &self,
        _id: &str,
        _host: Host,
        _command: &str,
        _losses: &[Loss],
        _budget: Budget,
    ) -> Result<Option<Copy>> {
        todo!("lane D")
    }

    /// Every finished copy, newest first.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be read.
    pub fn list(&self) -> Result<Vec<Copy>> {
        todo!("lane D")
    }

    /// Puts a copy back. What stands there now is kept first, under a new id.
    ///
    /// # Errors
    ///
    /// When there is no such copy, or a file cannot be put back. Files are
    /// put in place one by one; the error names the first that failed and
    /// how many were done.
    pub fn put_back(&self, _id: &str) -> Result<PutBack> {
        todo!("lane D")
    }

    /// Removes unfinished copies, copies older than [`Self::MOST_DAYS`] and,
    /// oldest first, copies beyond [`Self::MOST_BYTES`]. Called at most once
    /// an hour from the hook, after it has answered.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be read.
    pub fn sweep(&self) -> Result<usize> {
        todo!("lane D")
    }
}
