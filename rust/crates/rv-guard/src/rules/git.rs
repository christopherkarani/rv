//! Git commands whose harm depends on more than their text: aliases, branch
//! deletes spelled as a push.
//!
//! Reference: `Sources/RVEngine/ApplyGitSemantics.swift`. These raise the
//! `core.git` rules whose pattern in the pack is `(?!)`; look them up with
//! [`crate::packs::rule`] so the card text stays in one place (LANES.md,
//! lane A).

use rv_core::ToolCall;
use rv_shell::Run;

use crate::{Around, judge::Found};

/// The Git rules that a pattern cannot express.
#[must_use]
pub fn on_run(_run: &Run, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane A.
}
