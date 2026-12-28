//! Makes sure a person is asking.
//!
//! The guard stops `rv uninstall` when an agent types it. It cannot see
//! inside a script that an agent wrote and then runs. So every command that
//! weakens rv or hands out a key also asks here: is there a terminal, and is
//! no agent among the programs that started this one?

use std::collections::HashMap;
use std::io::IsTerminal as _;
use std::process::Command;

use rv_core::{Error, Result};

use crate::look::{self, Question};

/// What the agents' programs are called.
const AGENTS: [&str; 12] = [
    "claude",
    "codex",
    "opencode",
    "pi",
    "agy",
    "cursor-agent",
    "grok",
    "hermes",
    "openclaw",
    "openclaw-gateway",
    "openclaw-agent",
    "muse",
];

/// What the agents set for every command they start. A script that leaves
/// its parent behind (`setsid`, `nohup … &`) still has these.
const MARKS: [(&str, &str); 9] = [
    ("CLAUDECODE", "claude"),
    ("CLAUDE_CODE_ENTRYPOINT", "claude"),
    ("CODEX_THREAD_ID", "codex"),
    ("CODEX_SANDBOX", "codex"),
    ("CODEX_CI", "codex"),
    ("CURSOR_AGENT", "cursor-agent"),
    ("OPENCODE", "opencode"),
    ("PI_CODING_AGENT", "pi"),
    ("HERMES_SESSION_ID", "hermes"),
];

/// Asks a person, and says whether the answer was the first one. `deed` is
/// what only a person can do: `add a key`.
///
/// # Errors
///
/// When no person can be asked: no terminal, or an agent started this.
pub(crate) fn agrees(deed: &str, question: &Question<'_>) -> Result<bool> {
    check(deed)?;
    Ok(question.put() == 0)
}

/// Whether a person can be asked.
///
/// # Errors
///
/// When not, with what to tell them.
pub(crate) fn check(deed: &str) -> Result<()> {
    let by = agent_above();
    if by.is_some() || !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
        return Err(Error::NeedsPerson { deed: deed.to_owned(), by });
    }
    Ok(())
}

/// Whether a person can be asked on the terminal, also where standard input
/// is a script, as under `curl … | sh`: questions read the terminal itself.
pub(crate) fn can_ask() -> bool {
    look::is_live() && look::has_keyboard() && agent_above().is_none()
}

/// Whether a list can stay open here: a person looks at it, and no agent
/// waits for it to end.
pub(crate) fn is_here() -> bool {
    look::is_live() && check("").is_ok()
}

/// Whether no agent runs this, by its mark or by the processes above. Some
/// agents set no mark, and a script can take one away.
pub(crate) fn is_alone() -> bool {
    agent_above().is_none()
}

/// The agent whose mark is in the environment.
pub(crate) fn marked() -> Option<&'static str> {
    MARKS.iter().find(|(name, _)| std::env::var_os(name).is_some()).map(|(_, agent)| *agent)
}

/// The agent this process runs under, if any. Without `ps` there is no
/// telling, and the question on the terminal is what is left.
fn agent_above() -> Option<String> {
    if let Some(agent) = marked() {
        return Some(agent.to_owned());
    }
    let listing =
        Command::new("/bin/ps").args(["-A", "-ww", "-o", "pid=,ppid=,args="]).output().ok()?;
    find_agent(&String::from_utf8_lossy(&listing.stdout), std::process::id())
}

fn find_agent(listing: &str, from: u32) -> Option<String> {
    let mut processes = HashMap::new();
    for line in listing.lines() {
        let mut words = line.split_whitespace();
        let mut number = || words.next()?.parse::<u32>().ok();
        let (Some(pid), Some(parent)) = (number(), number()) else { continue };
        // `node /usr/local/bin/pi` is the agent too, and so is
        // `~/.local/share/claude/versions/2.1.3`, which Claude starts again
        // by its full path.
        let agent = words.take(2).find_map(|word| {
            if word.contains("/claude/versions/") {
                return Some("claude");
            }
            let name = word.rsplit('/').next()?;
            AGENTS.iter().copied().find(|agent| *agent == name)
        });
        processes.insert(pid, (parent, agent));
    }
    let mut at = from;
    // The listing is a moment in time; the count ends a loop in it.
    for _ in 0..processes.len() {
        let (parent, _) = processes.get(&at)?;
        at = *parent;
        if let Some((_, Some(agent))) = processes.get(&at) {
            return Some((*agent).to_owned());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_agent_above_is_found() {
        let listing = "    1     0 /sbin/init\n  50 1 -zsh\n 60 50 node /usr/local/bin/pi --x\n\
                       70 60 /bin/bash -c ./fix.sh\n 80 70 rv uninstall\n 90 50 rv uninstall\n";
        assert_eq!(find_agent(listing, 80).as_deref(), Some("pi"));
        assert_eq!(find_agent(listing, 90), None);
        assert_eq!(find_agent("7 7 rv", 7), None);
        let versioned = "5 1 /Users/ann/.local/share/claude/versions/2.1.3 --x\n6 5 rv uninstall\n";
        assert_eq!(find_agent(versioned, 6).as_deref(), Some("claude"));
    }
}
