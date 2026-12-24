//! Other agents: starting one with its safety off, and editing the files
//! that say which MCP servers and hooks an agent runs.
//!
//! Acceptance: `mcp-host-config.json`, 290 rows. Reads run; edits stop
//! (LANES.md, lane B).

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Run;

use crate::{Around, judge::Found};

/// `claude --dangerously-skip-permissions`, `codex --yolo`, and commands
/// that write an agent's MCP or hook settings.
#[must_use]
pub fn on_run(_run: &Run, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(_path: &Path, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane B.
}
