//! Speaks each agent's hook format, and wires rv into the agent.
//!
//! A codec is two functions: the bytes an agent sends become a
//! [`ToolCall`], and rv's answer becomes the bytes and exit code that agent
//! understands. Codecs decide nothing.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

pub mod card;
mod hosts;
pub mod wiring;

use rv_core::{Host, Stop, ToolCall};

/// What the hook process prints and how it ends.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Reply {
    /// Standard output, without a final newline.
    pub stdout: String,
    /// Standard error, without a final newline.
    pub stderr: String,
    /// The exit code. For most agents only 0 and 2 mean anything; any other
    /// number lets the command run, which is why rv never ends a hook with 1.
    pub exit: u8,
}

/// What an agent sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    /// A call to judge.
    Call(ToolCall),
    /// An event rv has nothing to say about, such as a session starting.
    NotForUs,
    /// Bytes this codec does not understand. The call is stopped with a card
    /// that says to run `rv doctor`: rv could not see what it was, and an
    /// agent update that changes the format should be loud.
    Unreadable,
}

/// One agent's format.
pub trait Codec: Sync {
    /// Which agent.
    fn host(&self) -> Host;

    /// Reads what the agent wrote to the hook's standard input.
    fn read(&self, input: &[u8]) -> Request;

    /// The answer that lets a call run. For most agents, silence.
    fn run(&self) -> Reply;

    /// The answer that stops a call. `person` is the first name on this
    /// computer's account, or `None`.
    fn stop(&self, stop: &Stop, person: Option<&str>) -> Reply;
}

/// The codec for an agent.
///
/// # Panics
///
/// For agents whose codec is not written yet (LANES.md, lane B).
#[must_use]
pub fn codec(host: Host) -> &'static dyn Codec {
    match host {
        Host::Claude => &hosts::claude::Claude,
        Host::Codex
        | Host::Cursor
        | Host::Grok
        | Host::Opencode
        | Host::Pi
        | Host::Hermes
        | Host::Openclaw
        | Host::Antigravity
        | Host::Muse => todo!("lane B: {host}"),
    }
}
