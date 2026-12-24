//! `rv doctor`. Lane B.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// Each agent's hook, a real call through it, the log folder, the key store
/// and whether boxes can run, with the one command that fixes each problem.
pub(super) fn show(_paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
