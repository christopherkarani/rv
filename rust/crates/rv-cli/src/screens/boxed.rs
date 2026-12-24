//! `rv claude`, `rv codex`, `rv opencode`, `rv pi`, `rv agy`. Lane E.

use std::ffi::OsString;
use std::process::ExitCode;

use rv_core::{Host, Paths, Result};

/// Readiness, project copy, loans, proxy, box, then the list of what comes
/// home.
pub(super) fn show(_host: Host, _arguments: &[OsString], _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
