//! What an agent tells rv beside its calls, and what rv knows of a call
//! beside the call itself. Both are for the log, and for a person.
//!
//! The hooks for this are not the guard's. They have a word of their own,
//! `rv hear`, always end well, and print nothing.

use std::path::PathBuf;

use rv_core::Host;

use crate::hosts;

/// One thing an agent tells.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Heard {
    /// The person sent a message.
    Asked(String),
    /// A call that ran is over.
    Ended {
        /// The agent's name for the call. OpenCode and Pi give rv none.
        call: Option<String>,
        /// The command.
        command: Option<String>,
        /// `None` when the agent does not say.
        failed: Option<bool>,
        /// Whether what it printed says that tests passed.
        tests: Option<bool>,
    },
    /// The agent can't go on without the person.
    Waits(String),
    /// The agent is done.
    Answered {
        /// The last thing it said, or nothing.
        words: String,
        /// Something it started runs on.
        busy: bool,
        /// It ended with an error.
        failed: bool,
    },
}

/// The same, and where.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Told {
    /// The agent's session.
    pub session: Option<String>,
    /// The folder.
    pub cwd: Option<PathBuf>,
    /// What it tells.
    pub heard: Heard,
}

/// Reads one. `None` for everything that is not worth a line.
#[must_use]
pub fn hear(input: &[u8]) -> Option<Told> {
    hosts::heard(input)
}

/// What the request for a call says beside the call.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Aside {
    /// The agent's name for the call.
    pub call: Option<String>,
    /// The files it writes.
    pub written: Vec<Written>,
    /// The last message of the person, from an agent that sends it with every
    /// call.
    pub asked: Option<String>,
}

/// A file that a call writes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Written {
    /// As the agent names it.
    pub path: PathBuf,
    /// What it takes out and what it puts in, for each place in the file.
    pub edits: Vec<(String, String)>,
    /// The edit is the whole file: what goes is what stands there now.
    pub is_whole: bool,
}

/// Reads that from the request for a call. `runs` is whether rv lets it: a
/// call that is stopped writes no files.
#[must_use]
pub fn aside(host: Host, input: &[u8], runs: bool) -> Aside {
    hosts::aside(host, input, runs)
}

/// The name of the tool a request is for, when rv does not know that tool and
/// it is given a command, or a file and what to put there. Agents rename their
/// tools, and the guard goes by the names.
#[must_use]
pub fn unknown_tool(input: &[u8]) -> Option<String> {
    hosts::unknown(input)
}

/// Whether this rv knows a tool that an older one may not have known.
#[must_use]
pub fn knows_tool(name: &str) -> bool {
    hosts::knows(name)
}
