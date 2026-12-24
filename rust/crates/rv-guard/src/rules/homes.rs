//! Commands that take away a place nothing brings back: `/`, the home folder
//! or a folder that holds it, and system folders.
//!
//! Writes to dotfiles directly in the home folder, launch agents and rv's
//! folder also belong here. Everything else outside the project runs and is
//! logged. The list is point 3 of the stop-list decision; the reference is
//! `Sources/RVService/LeanHomeWrites.swift` (LANES.md, lane A).
//!
//! The delete half is written out as the worked example of a rule in code:
//! ask about one command, look at words that are resolved already, return a
//! hit with the card's text, stay silent otherwise.

use std::path::{Path, PathBuf};

use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::Run;

use crate::{Around, judge::Found, places};

const SYSTEM: [&str; 9] =
    ["/etc", "/usr", "/bin", "/sbin", "/System", "/Library", "/private/etc", "/var/db", "/boot"];

/// A command that writes to, moves or deletes one of those places.
#[must_use]
pub fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    if !matches!(run.program(), "rm" | "rmdir" | "unlink" | "shred" | "srm" | "trash") {
        return Vec::new(); // Lane A: the write half.
    }
    let targets = run.args().iter().filter(|w| !w.text.starts_with('-'));
    let hit =
        targets.filter_map(|w| place(&w.text, run, call, around)).find(|p| precious(p, around));
    hit.map(|place| Found {
        hit: Hit {
            rule: RuleId::fixed("rv.homes:delete-home-or-system"),
            severity: Severity::Critical,
            part: run.line(),
            let_go: None,
        },
        harm: format!("deletes {}", place.display()),
        instead: Some("name the folder in the project you mean, like rm -rf ./build".to_owned()),
        instead_note: None,
        yours_to_run: false,
    })
    .into_iter()
    .collect()
}

/// A write by the agent's own file tool, to the same places.
#[must_use]
pub fn on_write(_path: &Path, _call: &ToolCall, _around: &Around) -> Vec<Found> {
    Vec::new() // Lane A.
}

/// `/`, a system folder or something in it, the home folder, or a folder that
/// holds the home folder.
fn precious(place: &Path, around: &Around) -> bool {
    around.home.starts_with(place) || SYSTEM.iter().any(|system| place.starts_with(system))
}

/// Where a word points. `/*` and `/.*` empty the folder they are in, so they
/// count as the folder.
fn place(word: &str, run: &Run, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let word = word.trim_end_matches("/*").trim_end_matches("/.*");
    places::of_word(if word.is_empty() { "/" } else { word }, run, call, around)
}

#[cfg(test)]
mod tests {
    use rv_core::{CallKind, Config, Host};

    use super::*;

    fn stops(command: &str) -> bool {
        let around = Around {
            config: Config::default(),
            home: "/Users/ann".into(),
            rv_root: "/Users/ann/.rv2".into(),
            project: None,
        };
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd: Some("/Users/ann/app".into()),
            kind: CallKind::Shell(command.to_owned()),
        };
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        reading.runs.iter().any(|run| !on_run(run, &call, &around).is_empty())
    }

    #[test]
    fn deleting_home_stops_however_it_is_spelled() {
        for command in [
            "rm -r ~",
            "rm -r $HOME/",
            "rm -r ..",
            "cd .. && rm -r .",
            "cd ~ && rm -r *//..",
            "rm -r /Users",
            "rm -r /*",
            "sudo rm /etc/hosts",
        ] {
            assert!(stops(command), "{command}");
        }
    }

    #[test]
    fn deleting_other_things_does_not() {
        for command in ["rm -r build", "rm -r ~/old", "cd /tmp && rm -r x", "rm -r $DIR", "ls ~"] {
            assert!(!stops(command), "{command}");
        }
    }
}
