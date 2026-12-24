//! `rv protect`. Lane B.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// Turns rule packs on or off. The three that are always on stay on.
pub(super) fn show(_packs: &[String], _off: bool, _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
