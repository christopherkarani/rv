//! What a command would take away.

use std::path::Path;

use rv_shell::Reading;

use crate::Loss;

/// The losses in a command, found from its words alone. Nothing here looks at
/// the disk; the keeper finds out what exists.
///
/// `start` is the folder the command runs in and `home` the home folder.
/// A target rv cannot name (`rm -rf "$DIR"`) is not listed: there is nothing
/// to copy, and the command runs.
///
/// Reference: `Sources/RVDomain/CommandLosses.swift` and
/// `Sources/RVUndo/UndoLossFinder.swift` (LANES.md, lane D).
#[must_use]
pub fn losses(_reading: &Reading, _start: &Path, _home: &Path) -> Vec<Loss> {
    Vec::new() // Lane D.
}
