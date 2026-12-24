//! `rv keys`, `rv keys add`, `rv keys forget`. Lane C.

use std::process::ExitCode;

use rv_core::{Paths, Result};

use crate::args::Keys;

/// Lists the keys, or adds or forgets one. A value is typed into rv, never
/// put on the command line.
pub(super) fn show(_action: Option<Keys>, _paths: &Paths) -> Result<ExitCode> {
    super::not_built()
}
