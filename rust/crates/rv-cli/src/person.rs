//! Makes sure a person is asking.
//!
//! The guard stops `rv uninstall` when an agent types it. It cannot see
//! inside a script that an agent wrote and then runs. So every command that
//! weakens rv or hands out a key also asks here: is there a terminal, and is
//! no agent among the programs that started this one?

use std::collections::HashMap;
use std::io::{BufRead as _, IsTerminal as _, Write as _};
use std::process::Command;

use rv_core::{Error, Result};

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

/// Makes sure of it without a question, for a command that a person's own
/// words say all about.
///
/// # Errors
///
/// When no person can be asked: no terminal, or an agent started this.
pub(crate) fn is_here() -> Result<()> {
    let refuse = |why: &str| Err(Error::NotHere(why.to_owned()));
    if let Some(agent) = agent_above() {
        return refuse(&format!(
            "Only a person can do this, and {agent} started this command. \
             Run it yourself, in another terminal."
        ));
    }
    if !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
        return refuse("Only a person can do this. Run it yourself, in a terminal.");
    }
    Ok(())
}

/// Asks a yes or no question. Anything but `y` or `yes` is no.
///
/// # Errors
///
/// As [`is_here`].
pub(crate) fn agrees(question: &str) -> Result<bool> {
    is_here()?;
    let mut output = std::io::stdout();
    let asked = write!(output, "{question} (y/N) ").and_then(|()| output.flush());
    let mut answer = String::new();
    let read = asked.and_then(|()| std::io::stdin().lock().read_line(&mut answer));
    Ok(read.is_ok() && matches!(answer.trim(), "y" | "Y" | "yes" | "Yes"))
}

/// The agent this process runs under, if any. Without `ps` there is no
/// telling, and the question on the terminal is what is left.
fn agent_above() -> Option<String> {
    let marked = MARKS.iter().find(|(name, _)| std::env::var_os(name).is_some());
    if let Some((_, agent)) = marked {
        return Some((*agent).to_owned());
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
