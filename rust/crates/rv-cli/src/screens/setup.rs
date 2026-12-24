//! `rv setup` and `rv uninstall`. Lane B.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// Finds the agents on this computer and puts rv's hook into each.
pub(super) fn show(_paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}

/// Takes the hooks out, then rv's folder, after asking about kept copies and
/// keys.
pub(super) fn uninstall(_paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
