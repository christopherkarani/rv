//! Files that hold keys: `.env`, `~/.ssh/id_ed25519`, `~/.aws/credentials`.
//!
//! Reference: the 35 rows of `SecretPathCatalog.dayOne` in
//! `Sources/RVDomain/SecretPathCatalog.swift`; the rule id is
//! `core.secrets:<row id>` (LANES.md, lane B).

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Run;

use crate::{Around, judge::Found};

/// A command that reads, copies, sends or overwrites a key file.
#[must_use]
pub fn on_run(_run: &Run, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}

/// A read by the agent's own file tool.
#[must_use]
pub fn on_read(_path: &Path, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(_path: &Path, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}
