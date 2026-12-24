//! What stops and what runs, from the text of a command to the answer.
//!
//! - `behaviour/stops.txt` and `behaviour/runs.txt` are the list that rv is
//!   built to, one command a line. `behaviour/everyday.txt` is a developer's
//!   day.
//! - `attacks/stops.txt` spells harm in every way that came to mind: quotes,
//!   line breaks, wrappers, here-documents, other programs, functions, `cd`.
//!   `attacks/runs.txt` is ordinary work with much talk of harm in it. A line
//!   of `%%` ends each command.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

mod common;

use std::collections::BTreeSet;

use common::{around, ask, call, every_pack, shown};
use rv_guard::judge_by;
use rv_packs::Choices;

/// Every command answers as it should, with these packs on.
#[track_caller]
fn all<'a>(commands: impl IntoIterator<Item = &'a str>, stop: bool, packs: &BTreeSet<String>) {
    let answers = commands.into_iter().map(|command| (command, ask(command, packs.clone())));
    let wrong: Vec<String> = answers
        .filter(|(_, judged)| judged.stops() != stop)
        .map(|(command, judged)| shown(command, &judged))
        .collect();
    let did = if stop { "ran" } else { "stopped" };
    assert!(wrong.is_empty(), "{} {did}:\n{}", wrong.len(), wrong.join("\n"));
}

#[test]
fn the_list_is_kept() {
    all(include_str!("behaviour/stops.txt").lines(), true, &every_pack());
    all(include_str!("behaviour/runs.txt").lines(), false, &every_pack());
    all(include_str!("behaviour/everyday.txt").lines(), false, &every_pack());
}

#[test]
fn harm_stops_however_it_is_spelled() {
    let commands = include_str!("attacks/stops.txt").trim_end();
    all(commands.split("\n%%\n"), true, &BTreeSet::new());
}

#[test]
fn talk_of_harm_runs() {
    let commands = include_str!("attacks/runs.txt").trim_end();
    all(commands.split("\n%%\n"), false, &BTreeSet::new());
}

/// The owner's two choices, each on its own.
#[test]
fn a_choice_changes_what_it_names_and_nothing_else() {
    let stops = |command: &str, stop_more, run_more| {
        judge_by(&call(command), &around(BTreeSet::new()), Choices { stop_more, run_more }).stops()
    };
    for command in [
        "for d in $(cat list); do rm -rf \"$d\"; done",
        "rm -rf \"$d\"",
        "rm -rf $1",
        "git branch -d x",
        "git clean -fdX",
        "wipefs /dev/sda",
        "rm -rf ~/.cache/pip",
        "rm -rf ~/Library/Caches/Homebrew",
        "rm -rf ~/Library/Developer/Xcode/DerivedData/App-abc",
    ] {
        assert!(stops(command, false, false), "{command}");
        assert!(!stops(command, false, true), "{command}");
    }
    for command in [
        "rm -rf ~",
        "rm -rf \"$d/\"",
        "rm -rf \"$d\"/*",
        "sudo rm -rf \"$d\" /etc",
        "git branch -D x",
        "git clean -fdx",
        "wipefs -a /dev/sda",
        "rm -rf ~/.cache",
        "rm -rf ~/Library/Caches",
        "rm -rf ~/.cache/../Documents",
        "rm -rf ~/Downloads",
    ] {
        assert!(stops(command, false, true), "{command}");
    }
    let proposed = ["mkswap /dev/sdb2", "gdisk /dev/sdb"];
    for command in proposed {
        assert!(!stops(command, false, false), "{command}");
        assert!(stops(command, true, false), "{command}");
    }
    for command in ["ls", "git status", "rm -rf build", "git branch x", "swapon /dev/sdb2"] {
        assert!(!stops(command, true, true), "{command}");
    }
}
