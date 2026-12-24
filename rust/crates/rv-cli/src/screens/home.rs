//! `rv` alone.

use std::process::ExitCode;

use jiff::{SignedDuration, Timestamp};
use rv_core::{Error, Host, Paths, Result};
use rv_hooks::wiring::{self, Wired};
use rv_log::{Entry, Log};
use rv_undo::Keeper;

use super::{boxed, log, undo};
use crate::look::{self, Mark, agent, ago};

/// What still counts as lately.
const LATELY: SignedDuration = SignedDuration::from_hours(24);

/// What is guarded, what was stopped lately, what can come back, and the one
/// next step.
pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    let guard = Guard::of(|host| wiring::check(host, paths));
    let now = Timestamp::now();
    let stops = stopped_lately(paths, now)?;
    let copies = Keeper::at(paths.undo()).list()?;
    let copy = undo::newest_here(&copies);

    look::header("");
    for line in boxed::while_away(paths) {
        anstream::println!("{line}");
    }
    guard.show();
    if let Some(last) = stops.first() {
        let more = match stops.len() - 1 {
            0 => String::new(),
            more => format!(", and {} in the last day", look::count(more, "more", "more")),
        };
        let what = look::cut(&log::says(&last.event, paths.home()), 50);
        look::fact(Mark::Stopped, "Stopped", &format!("{what}, {}{more}", ago(last.at, now)));
    } else {
        look::fact(Mark::Off, "Stopped", "Nothing in the last day");
    }
    if let Some(copy) = copy {
        let holds = undo::holds(copy, paths.home());
        look::fact(undo::mark(copy), "Undo", &format!("{holds}, {}", ago(copy.at, now)));
    }
    let (say, command) = match guard.next() {
        Some(next) => next,
        None if copy.is_some() => ("Put it back:", "rv undo"),
        None if !stops.is_empty() => ("Why it was stopped:", "rv why"),
        None => ("What agents did:", "rv log"),
    };
    look::next(say, command);
    Ok(ExitCode::SUCCESS)
}

fn stopped_lately(paths: &Paths, now: Timestamp) -> Result<Vec<Entry>> {
    let mut stops = Vec::new();
    // Entries stand in the order of their time: the first old one ends it.
    for entry in Log::at(paths.log()).entries()? {
        let entry = entry?;
        if now.duration_since(entry.at) > LATELY {
            break;
        }
        if log::was_stopped(&entry) {
            stops.push(entry);
        }
    }
    Ok(stops)
}

/// Which agents call rv.
#[derive(Debug, Default, PartialEq, Eq)]
struct Guard {
    guarded: Vec<String>,
    open: Vec<String>,
    broken: Vec<String>,
    waiting: Vec<String>,
}

impl Guard {
    fn of(check: impl Fn(Host) -> Result<Wired>) -> Self {
        let mut guard = Self::default();
        for host in Host::ALL {
            let name = agent(host).to_owned();
            match check(host) {
                Ok(Wired::Yes) => guard.guarded.push(name),
                Ok(Wired::Waiting(why)) => guard.waiting.push(format!("{name}: {why}")),
                Ok(Wired::No) => guard.open.push(name),
                Ok(Wired::NoAgent) => {}
                Ok(Wired::Broken(why)) => guard.broken.push(format!("{name}: {why}")),
                Err(Error::File { path, source, .. }) => {
                    guard
                        .broken
                        .push(format!("{name}: {} can't be read: {source}", path.display()));
                }
                Err(e) => guard.broken.push(format!("{name}: {e}")),
            }
        }
        guard
    }

    fn show(&self) {
        if !self.guarded.is_empty() {
            look::fact(Mark::Done, "Guarded", &look::and(&self.guarded));
        } else if self.broken.is_empty() && self.waiting.is_empty() {
            look::fact(Mark::Off, "Guarded", "No agent yet");
        }
        for broken in &self.broken {
            look::fact(Mark::Stopped, "Broken", &look::plain(broken));
        }
        for waiting in &self.waiting {
            look::fact(Mark::Partly, "Waiting", &look::plain(waiting));
        }
        if !self.open.is_empty() {
            look::fact(Mark::Off, "Open", &format!("{} can do anything", look::and(&self.open)));
        }
    }

    /// What to do about it, before anything else.
    fn next(&self) -> Option<(&'static str, &'static str)> {
        if !self.broken.is_empty() {
            Some(("Repair it:", "rv doctor"))
        } else if self.guarded.is_empty() && self.waiting.is_empty() {
            Some(("Set rv up for your agents:", "rv setup"))
        } else {
            None
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    fn guard(wired: &[(Host, Wired)]) -> Guard {
        Guard::of(|host| {
            let found = wired.iter().find(|(h, _)| *h == host).map(|(_, w)| w.clone());
            Ok(found.unwrap_or(Wired::NoAgent))
        })
    }

    #[test]
    fn a_broken_hook_comes_before_everything_else() {
        let broken = Wired::Broken("its settings name an rv that is gone".to_owned());
        let found =
            guard(&[(Host::Pi, Wired::Yes), (Host::Codex, broken), (Host::Grok, Wired::No)]);
        assert_eq!(found.guarded, ["Pi"]);
        assert_eq!(found.open, ["Grok"]);
        assert_eq!(found.broken, ["Codex: its settings name an rv that is gone"]);
        assert_eq!(found.next().unwrap().1, "rv doctor");
    }

    #[test]
    fn an_agent_that_waits_for_a_yes_is_not_guarded() {
        let found = guard(&[(Host::Codex, Wired::Waiting("say yes to rv in /hooks".to_owned()))]);
        assert_eq!(found.waiting, ["Codex: say yes to rv in /hooks"]);
        assert!(found.guarded.is_empty());
        assert_eq!(found.next(), None);
    }

    #[test]
    fn without_a_guarded_agent_setup_is_next() {
        assert_eq!(guard(&[]).next().unwrap().1, "rv setup");
        assert_eq!(guard(&[(Host::Claude, Wired::No)]).next().unwrap().1, "rv setup");
        assert_eq!(guard(&[(Host::Claude, Wired::Yes)]).next(), None);
    }

    #[test]
    fn a_fault_in_one_agents_settings_is_said() {
        let guard = Guard::of(|host| match host {
            Host::Claude => Err(Error::NotHere("odd".to_owned())),
            _ => Ok(Wired::NoAgent),
        });
        assert_eq!(guard.broken, ["Claude: odd"]);
    }
}
