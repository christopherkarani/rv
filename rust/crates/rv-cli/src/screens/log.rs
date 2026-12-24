//! `rv log` and `rv why`. Lane D.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// The newest lines of the log.
pub(super) fn show(_count: usize, _stopped: bool, _json: bool, _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}

/// One line of it, explained. The last stop when no id is given.
pub(super) fn why(_id: Option<&str>, _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
