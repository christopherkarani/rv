//! `rv undo`. Lane D.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// Lists what can be put back, or puts one copy back: the newest when no id
/// is given.
pub(super) fn show(_id: Option<&str>, _list: bool, _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
