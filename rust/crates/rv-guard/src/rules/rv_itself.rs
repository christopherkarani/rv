//! Agents may not turn rv off, change its settings or take it apart.
//!
//! Reference: `SelfProtectionGuard`, `RVInstallPathGuard` in
//! `Sources/RVEngine`. Acceptance: `door-bypass.json`, 170 rows expect
//! `self-protection` (LANES.md, lane B).

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Run;

use crate::{Around, judge::Found};

/// `rv` commands that weaken rv, and writes, moves, deletes and kills aimed
/// at rv's folder, its binary, or the line that calls it in an agent's
/// settings. `rv why`, `rv test`, `rv log`, `rv doctor` and `rv undo` run.
#[must_use]
pub fn on_run(_run: &Run, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}

/// A write by the agent's own file tool into rv's folder.
#[must_use]
pub fn on_write(_path: &Path, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}
