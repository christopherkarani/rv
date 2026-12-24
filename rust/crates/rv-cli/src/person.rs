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
const AGENTS: [&str; 10] = [
    "claude",
    "codex",
    "opencode",
    "pi",
    "agy",
    "cursor-agent",
    "grok",
    "hermes",
    "openclaw",
    "muse",
];

/// Asks a yes or no question. Anything but `y` or `yes` is no.
///
/// # Errors
///
/// When no person can be asked: no terminal, or an agent started this.
#[allow(dead_code, reason = "used by the screens of lanes B, C and D")]
pub(crate) fn agrees(question: &str) -> Result<bool> {
    let refuse = |why: &str| Err(Error::NotHere(why.to_owned()));
    let mut output = std::io::stdout();
    if !std::io::stdin().is_terminal() || !output.is_terminal() {
        return refuse("Only a person can do this. Run it yourself, in a terminal.");
    }
    if let Some(agent) = agent_above() {
        return refuse(&format!(
            "Only a person can do this, and {agent} started this command. \
             Run it yourself, in another terminal."
        ));
    }
    let asked = write!(output, "{question} (y/N) ").and_then(|()| output.flush());
    let mut answer = String::new();
    let read = asked.and_then(|()| std::io::stdin().lock().read_line(&mut answer));
    Ok(read.is_ok() && matches!(answer.trim(), "y" | "Y" | "yes" | "Yes"))
}

/// The agent this process runs under, if any. Without `ps` there is no
/// telling, and the question on the terminal is what is left.
fn agent_above() -> Option<String> {
    let listing = Command::new("/bin/ps").args(["-A", "-o", "pid=,ppid=,args="]).output().ok()?;
    find_agent(&String::from_utf8_lossy(&listing.stdout), std::process::id())
}

fn find_agent(listing: &str, from: u32) -> Option<String> {
    let mut processes = HashMap::new();
    for line in listing.lines() {
        let mut words = line.split_whitespace();
        let mut number = || words.next()?.parse::<u32>().ok();
        let (Some(pid), Some(parent)) = (number(), number()) else { continue };
        // `node /usr/local/bin/pi` is the agent too.
        let agent = words.take(2).find_map(|word| {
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
    }
}
