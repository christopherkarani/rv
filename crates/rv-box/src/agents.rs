//! The agents rv starts in a box, and what each needs there.

use std::ffi::{OsStr, OsString};

use rv_core::Host;

/// An agent as a box knows it.
#[derive(Debug, Clone, Copy)]
pub struct Agent {
    /// What its program is called.
    pub program: &'static str,
    /// How it comes into the box, which has no agent in it at first.
    pub installer: Installer,
    /// What it would get for itself at its first start, while it takes no key.
    pub helpers: Option<Helpers>,
    /// The file it keeps its own sign-in in, below its home. rv looks at
    /// whether it is there, and never into it. `None` for one that keeps it
    /// together with everything else.
    pub sign_in: Option<&'static str>,
    /// What tells it not to ask before each command. The box is the wall, and
    /// rv's hook still judges.
    starts_with: &'static [&'static str],
    /// The person's own words on that. rv adds nothing next to them.
    asks: &'static [&'static str],
    /// First words with which it starts no session.
    chores: &'static [&'static str],
}

/// Programs that an agent gets with its own code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Helpers {
    /// Where it looks for them, below its home.
    pub files: &'static [&'static str],
    /// JavaScript that has it get them. Its word is the folder of the
    /// agent's package.
    pub get: &'static str,
}

/// Where an agent comes from. Its makers' own installer runs in the box.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Installer {
    /// A package on npm.
    Npm(&'static str),
    /// A shell script at an address.
    Script(&'static str),
}

/// What every agent answers without a session.
const ABOUT: [&str; 5] = ["--help", "-h", "--version", "-v", "-V"];

/// What rv knows about an agent in a box. `None` for one it does not start.
#[must_use]
pub const fn agent(host: Host) -> Option<Agent> {
    Some(match host {
        Host::Claude => Agent {
            program: "claude",
            installer: Installer::Npm("@anthropic-ai/claude-code"),
            helpers: None,
            sign_in: Some(".claude/.credentials.json"),
            starts_with: &[],
            asks: &[],
            chores: &[],
        },
        Host::Codex => Agent {
            program: "codex",
            installer: Installer::Npm("@openai/codex"),
            helpers: None,
            sign_in: Some(".codex/auth.json"),
            starts_with: &["--dangerously-bypass-approvals-and-sandbox"],
            asks: &[
                "--dangerously-bypass-approvals-and-sandbox",
                "--yolo",
                "--full-auto",
                "--sandbox",
                "-s",
                "--ask-for-approval",
                "-a",
            ],
            chores: &[
                "login",
                "logout",
                "mcp",
                "completion",
                "apply",
                "cloud",
                "features",
                "app-server",
                "app",
                "sandbox",
                "debug",
                "doctor",
                "update",
                "plugin",
                "execpolicy",
                "archive",
                "unarchive",
                "delete",
                "remote-control",
                "help",
            ],
        },
        Host::Opencode => Agent {
            program: "opencode",
            installer: Installer::Npm("@opencode/cli"),
            helpers: None,
            sign_in: None,
            starts_with: &["--auto"],
            asks: &["--auto", "--yolo", "--dangerously-skip-permissions"],
            chores: &[
                "upgrade",
                "update",
                "uninstall",
                "acp",
                "api",
                "debug",
                "auth",
                "login",
                "mcp",
                "plugin",
                "models",
                "stats",
                "mini",
                "session",
                "service",
                "reload",
                "machine",
                "pair",
                "serve",
                "help",
            ],
        },
        Host::Pi => Agent {
            program: "pi",
            installer: Installer::Npm("@earendil-works/pi-coding-agent"),
            helpers: Some(Helpers {
                files: &[".pi/agent/bin/fd", ".pi/agent/bin/rg"],
                get: "const its = await import(`${process.argv[1]}/dist/utils/tools-manager.js`);\
                      await Promise.all(['fd', 'rg'].map((tool) => its.ensureTool(tool)));",
            }),
            sign_in: Some(".pi/agent/auth.json"),
            starts_with: &[],
            asks: &[],
            chores: &[],
        },
        Host::Antigravity => Agent {
            program: "agy",
            installer: Installer::Script("https://antigravity.google/cli/install.sh"),
            helpers: None,
            sign_in: Some(".gemini/antigravity-cli/credentials.json"),
            starts_with: &["--dangerously-skip-permissions"],
            asks: &["--dangerously-skip-permissions", "--mode"],
            chores: &[
                "help",
                "install",
                "update",
                "mcp",
                "plugin",
                "models",
                "usage",
                "changelog",
                "conversations",
                "agents",
                "acp",
                "remote-control",
                "mic-serve",
            ],
        },
        Host::Cursor | Host::Grok | Host::Hermes | Host::Openclaw | Host::Muse => return None,
    })
}

impl Agent {
    /// The agent's words: the person's own, and what keeps the agent from
    /// asking. Nothing is added when the person chose, or when no session
    /// starts.
    #[must_use]
    pub fn words(&self, typed: &[OsString]) -> Vec<OsString> {
        let options = typed.iter().take_while(|word| *word != "--");
        let is_free = options.into_iter().all(|word| !self.is_chosen(word));
        let mut words = typed.to_vec();
        if is_free && self.starts_session(typed) {
            // OpenCode knows it only behind the word that starts a run.
            let at = usize::from(self.program == "opencode" && typed.first().is_some_and(is_run));
            words.splice(at..at, self.starts_with.iter().map(Into::into));
        }
        words
    }

    /// Whether these words start a session, and not one of its chores.
    #[must_use]
    pub fn starts_session(&self, words: &[OsString]) -> bool {
        let is_about = |word: &OsString| ABOUT.iter().any(|about| word == about);
        !words.first().is_some_and(|word| self.chores.iter().any(|chore| word == chore))
            && !words.iter().take_while(|word| *word != "--").any(is_about)
    }

    fn is_chosen(&self, word: &OsStr) -> bool {
        let word = word.to_string_lossy();
        let name = word.split('=').next().unwrap_or(&word);
        ABOUT.contains(&name) || self.asks.contains(&name)
    }
}

fn is_run(word: &OsString) -> bool {
    word == "run"
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(host: Host, typed: &str) -> String {
        let typed: Vec<OsString> = typed.split_whitespace().map(Into::into).collect();
        agent(host).unwrap().words(&typed).join(OsStr::new(" ")).into_string().unwrap()
    }

    #[test]
    fn a_session_starts_without_questions() {
        for (host, typed, runs) in [
            (Host::Claude, "--continue", "--continue"),
            (Host::Codex, "", "--dangerously-bypass-approvals-and-sandbox"),
            (Host::Codex, "resume x", "--dangerously-bypass-approvals-and-sandbox resume x"),
            (Host::Opencode, "", "--auto"),
            (Host::Opencode, "run fix it", "run --auto fix it"),
            (Host::Pi, "-p hi", "-p hi"),
            (Host::Antigravity, "", "--dangerously-skip-permissions"),
        ] {
            assert_eq!(words(host, typed), runs);
        }
    }

    #[test]
    fn the_persons_own_choice_stands() {
        for (host, typed) in [
            (Host::Codex, "-s read-only"),
            (Host::Codex, "--sandbox=read-only fix"),
            (Host::Codex, "login"),
            (Host::Codex, "--version"),
            (Host::Opencode, "auth login"),
            (Host::Antigravity, "--mode plan"),
        ] {
            assert_eq!(words(host, typed), typed);
        }
        // Behind `--` stands a prompt.
        assert!(words(Host::Codex, "-- explain -s").starts_with("--dangerously"));
    }
}
