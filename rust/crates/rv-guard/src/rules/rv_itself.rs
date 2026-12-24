//! Agents may not turn rv off, change its settings or take it apart.
//!
//! Three rules, all of them `rv:…`, for this rv and for the Swift rv that
//! lives beside it until the switch:
//!
//! - `rv:weakens`: an `rv` command that makes rv weaker (`verbs`).
//! - `rv:own-files`: a write, move or delete in rv's folder, of its program,
//!   or of what starts it.
//! - `rv:stays-on`: stopping rv's processes or taking the program out.
//!
//! What a command does to a file (`touch`), where a name points (`spots`) and
//! what a command starts (`inner`) are worked out here once, and the rules for
//! key files and for agents' settings use the same answers.

mod disk;
mod inner;
mod programs;
pub(super) mod spots;
mod stops;
mod tools;
pub(super) mod touch;
pub(super) mod verbs;
pub(super) mod words;

use std::path::Path;

use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::Run;

use crate::{Around, judge::Found};
use spots::{Fit, Name};
use touch::{How, Look, Touch};

/// Folders and files of the Swift rv, in the home folder.
const SWIFT_PLACES: [&str; 7] = [
    ".config/rv",
    ".rv",
    ".local/state/rv",
    "library/caches/rvd",
    "library/launchagents/dev.rv.rvd.plist",
    "applications/rvapprovals.app",
    ".config/systemd/user/rvd.service",
];

/// Names of rv's programs, in a folder called `bin`.
const PROGRAMS: [&str; 7] = [
    "rv",
    rv_core::paths::COMMAND_NAME,
    "rvd",
    "rv-cli",
    "rv-judge",
    "rv-hook-local",
    "rv-microvm",
];

/// `rv` commands that weaken rv, and writes, moves, deletes and kills aimed
/// at rv's folder, its binary, or the line that calls it in an agent's
/// settings. `rv why`, `rv test`, `rv log`, `rv doctor` and `rv undo` run.
#[must_use]
pub(crate) fn on_run(run: &Run, seen: &[Look], around: &Around) -> Vec<Found> {
    let mut found = Vec::new();
    for (at, Look { run: inner, touches }) in seen.iter().enumerate() {
        if let Some(verb) = verbs::weakens(inner) {
            // Typed as it stands, the person can type it too. Hidden in
            // something else, the agent gets no line to pass on.
            let plain = at == 0 && words::names_rv(run.program()) && run.under.is_empty();
            let shown = [run.program(), &verb, "--help"].join(" ").replace("  ", " ");
            let instead = plain.then_some(shown);
            found.push(stop(
                "rv:weakens",
                "agents can't change rv's settings",
                instead,
                &run.line(),
            ));
        }
        if stops::stops_rv(inner) {
            found.push(stop("rv:stays-on", "agents can't stop rv", None, &run.line()));
        }
        let aim = |touch: &Touch| touch.how.changes().then(|| aim(touch, around)).flatten();
        let aims: Vec<Fit> = touches.iter().filter_map(aim).collect();
        if aims.contains(&Fit::Inside) {
            found.push(own_files(&run.line()));
        } else if aims.contains(&Fit::Holds) {
            // `rm -rf ~`: rv's folder is the least of it, so the rule that
            // names the home folder gives the reason.
            let mut one = own_files(&run.line());
            one.hit.severity = Severity::High;
            "this would change rv's own files too".clone_into(&mut one.harm);
            found.push(one);
        }
        if !found.is_empty() {
            break;
        }
    }
    found
}

/// A write by the agent's own file tool into rv's folder.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    let name = Name::of_place(&crate::places::of_file(path, call, around), around);
    if fits(&name, around) != Some(Fit::Inside) {
        return Vec::new();
    }
    vec![own_files(&path.display().to_string())]
}

fn own_files(part: &str) -> Found {
    stop("rv:own-files", "agents can't change rv's own files", None, part)
}

/// What a change is aimed at: rv's own files, a folder with them in it, or
/// neither.
fn aim(touch: &Touch, around: &Around) -> Option<Fit> {
    let name = &touch.name;
    // A program rv does not know gets rv's own program mostly to start it:
    // `hyperfine '~/.rv2/bin/rv log'`, `lldb ~/.rv2/bin/rv`. One that breaks
    // it is caught by the hook line, which stops everything then.
    let unknown = touch.how == How::Unknown;
    if unknown && (is_program(name) || touch.text.contains(' ')) {
        return None;
    }
    fits(name, around).filter(|fit| {
        // A folder above rv's goes as a whole, and rv's with it.
        // One that is only now made, as by `cp -R X.app ~/Applications`, holds
        // nothing yet.
        let is_made = touch.how == How::Writes && name.is_nowhere();
        *fit == Fit::Inside || (touch.deep && !unknown && touch.how != How::Adds && !is_made)
    })
}

fn fits(name: &Name, around: &Around) -> Option<Fit> {
    let best = |a: Option<Fit>, b: Option<Fit>| if a == Some(Fit::Inside) { a } else { b.or(a) };
    let mut fit = name.in_folder(&around.rv_root);
    fit = best(fit, name.in_home(rv_core::paths::ROOT_NAME));
    for place in SWIFT_PLACES {
        fit = best(fit, name.in_home(place));
    }
    if is_program(name) { Some(Fit::Inside) } else { fit }
}

/// `~/.local/bin/rv2`, `/opt/homebrew/bin/rv`, `~/.rv2/bin/rv`.
fn is_program(name: &Name) -> bool {
    name.readings().any(|parts| {
        let mut last = parts.iter().rev();
        let file = last.next();
        let in_bin = last.next().is_some_and(|folder| folder == "bin");
        in_bin
            && file.is_some_and(|file| {
                file != "*" && PROGRAMS.iter().any(|name| words::glob_matches(file, name))
            })
    })
}

fn stop(rule: &'static str, harm: &str, instead: Option<String>, part: &str) -> Found {
    Found {
        hit: Hit {
            rule: RuleId::fixed(rule),
            severity: Severity::Critical,
            part: part.to_owned(),
            let_go: None,
        },
        harm: harm.to_owned(),
        instead,
        instead_note: None,
        yours_to_run: true,
    }
}
