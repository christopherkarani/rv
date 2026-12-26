//! The apps that can use MCP servers.

use serde::{Deserialize, Serialize};

use crate::Host;

/// An app that an MCP server can be given to. Not the same list as [`Host`]:
/// some of these are chat apps and editors that rv does not guard, and some
/// agents that rv guards know no MCP servers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
#[allow(missing_docs)]
pub enum App {
    Claude,
    ClaudeDesktop,
    Codex,
    Cursor,
    Opencode,
    Antigravity,
    Gemini,
    Vscode,
    Windsurf,
    Muse,
}

impl App {
    /// Every app, in the order rv names them.
    pub const ALL: [Self; 10] = [
        Self::Claude,
        Self::Codex,
        Self::Cursor,
        Self::Opencode,
        Self::Antigravity,
        Self::ClaudeDesktop,
        Self::Vscode,
        Self::Windsurf,
        Self::Gemini,
        Self::Muse,
    ];

    /// The word used on the command line and in the log.
    #[must_use]
    pub const fn word(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::ClaudeDesktop => "claude-desktop",
            Self::Codex => "codex",
            Self::Cursor => "cursor",
            Self::Opencode => "opencode",
            Self::Antigravity => "antigravity",
            Self::Gemini => "gemini",
            Self::Vscode => "vscode",
            Self::Windsurf => "windsurf",
            Self::Muse => "muse",
        }
    }

    /// Its name, as its makers write it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Claude => "Claude",
            Self::ClaudeDesktop => "Claude Desktop",
            Self::Codex => "Codex",
            Self::Cursor => "Cursor",
            Self::Opencode => "OpenCode",
            Self::Antigravity => "Antigravity",
            Self::Gemini => "Gemini",
            Self::Vscode => "VS Code",
            Self::Windsurf => "Windsurf",
            Self::Muse => "Muse",
        }
    }

    /// The app a word names, or `None`.
    #[must_use]
    pub fn from_word(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|app| app.word().eq_ignore_ascii_case(word))
    }

    /// The app an agent is, for one that can have MCP servers.
    #[must_use]
    pub fn of(host: Host) -> Option<Self> {
        Self::ALL.into_iter().find(|app| app.host() == Some(host))
    }

    /// The agent rv guards in this app, if any.
    #[must_use]
    pub const fn host(self) -> Option<Host> {
        match self {
            Self::Claude => Some(Host::Claude),
            Self::Codex => Some(Host::Codex),
            Self::Cursor => Some(Host::Cursor),
            Self::Opencode => Some(Host::Opencode),
            Self::Antigravity => Some(Host::Antigravity),
            Self::Muse => Some(Host::Muse),
            Self::ClaudeDesktop | Self::Gemini | Self::Vscode | Self::Windsurf => None,
        }
    }
}

impl std::fmt::Display for App {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.word())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_agent_is_one_app() {
        assert_eq!(App::of(Host::Claude), Some(App::Claude));
        assert_eq!(App::of(Host::Pi), None);
    }

    #[test]
    fn every_word_round_trips() {
        for app in App::ALL {
            assert_eq!(App::from_word(app.word()), Some(app));
            assert_eq!(serde_json::to_value(app).unwrap(), app.word());
        }
        assert_eq!(App::from_word("nobody"), None);
    }
}
