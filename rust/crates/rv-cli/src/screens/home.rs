//! `rv` alone. Lane D.

use std::process::ExitCode;

use rv_core::{Paths, Result};

/// What is guarded, what was stopped today, and the one next step.
pub(super) fn show(_paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
