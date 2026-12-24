//! `rv run`. Lane C.

use std::ffi::OsString;
use std::process::ExitCode;

use rv_core::{Paths, Result};

/// Runs a program with stand-ins for the keys rv holds, and ends as it did.
pub(super) fn show(_program: &[OsString], _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
