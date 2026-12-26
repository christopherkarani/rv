//! What the agent asked to do.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

/// A coding agent rv can guard.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[allow(missing_docs)]
pub enum Host {
    Claude,
    Codex,
    Cursor,
    Grok,
    Opencode,
    Pi,
    Hermes,
    Openclaw,
    Antigravity,
    Muse,
}

impl Host {
    /// Every host, in the order `rv setup` shows them.
    pub const ALL: [Self; 10] = [
        Self::Claude,
        Self::Codex,
        Self::Cursor,
        Self::Grok,
        Self::Opencode,
        Self::Pi,
        Self::Hermes,
        Self::Openclaw,
        Self::Antigravity,
        Self::Muse,
    ];

    /// The word used on the command line, in the log and in fixture folders.
    #[must_use]
    pub const fn word(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Cursor => "cursor",
            Self::Grok => "grok",
            Self::Opencode => "opencode",
            Self::Pi => "pi",
            Self::Hermes => "hermes",
            Self::Openclaw => "openclaw",
            Self::Antigravity => "antigravity",
            Self::Muse => "muse",
        }
    }

    /// The host a word names, or `None`.
    #[must_use]
    pub fn from_word(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|host| host.word() == word)
    }
}

impl std::fmt::Display for Host {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.word())
    }
}

/// One tool call, as every host codec hands it to the guard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolCall {
    /// Who asked.
    pub host: Host,
    /// The host's own session id, when it sends one. Groups `rv log` rows.
    pub session: Option<String>,
    /// The folder the call runs in. `None` when the host does not say; then
    /// no rule may assume a path is inside the project.
    pub cwd: Option<PathBuf>,
    /// What it asked for.
    pub kind: CallKind,
    /// The files that the host's own tool takes away. The guard judges
    /// [`ToolCall::kind`]; this is for `rv undo`.
    pub takes: Takes,
}

/// Files that are gone, as they were, once a file tool is done. An edit that
/// only changes some lines is not here: the host shows it, and can take it
/// back.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Takes {
    /// Deleted, or given another name.
    pub deleted: Vec<PathBuf>,
    /// Written anew as a whole, or much of them taken out.
    pub replaced: Vec<PathBuf>,
}

impl Takes {
    /// Whether nothing goes.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.deleted.is_empty() && self.replaced.is_empty()
    }
}

/// What a tool call does, reduced to what the guard judges.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CallKind {
    /// Shell text the host will hand to a shell.
    Shell(String),
    /// A file read through the host's own tool (not the shell).
    Read(PathBuf),
    /// One or more files written or edited through the host's own tool. A
    /// patch tool names several.
    Write(Vec<PathBuf>),
    /// The same, with the new text, when the host tells it. The text decides
    /// where it can turn rv off: in a project's own agent settings, and in a
    /// file that a shell reads when it starts.
    WriteText {
        /// The files.
        paths: Vec<PathBuf>,
        /// Every piece of text the call would write.
        text: String,
    },
    /// The host's settings for a project, which something has just changed. The
    /// host asks whether it may take them up while it runs.
    Settings {
        /// The file.
        path: PathBuf,
        /// What is in it now.
        text: String,
        /// The commands in it that the host would run by itself.
        commands: Vec<String>,
    },
    /// Anything rv has no opinion on. It runs and is not logged.
    Other(String),
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_host_word_round_trips() {
        for host in Host::ALL {
            assert_eq!(Host::from_word(host.word()), Some(host));
        }
        assert_eq!(Host::from_word("nobody"), None);
    }
}
