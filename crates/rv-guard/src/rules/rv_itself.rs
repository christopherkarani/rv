//! Agents may not turn rv off, change its settings or take it apart.
//!
//! Three rules, all of them `rv/…`:
//!
//! - `rv/weakens`: an `rv` command that makes rv weaker (`verbs`).
//! - `rv/own-files`: a write, move or delete in rv's folder, of its program,
//!   or of what starts it.
//! - `rv/stays-on`: stopping rv's processes or taking the program out.
//!
//! What a command does to a file (`touch`), where a name points (`spots`) and
//! what a command starts (`inner`) are worked out here once, and the rules for
//! key files and for agents' settings use the same answers.

mod disk;
mod inner;
mod meanings;
mod mentions;
mod parts;
mod programs;
mod replaces;
pub(super) mod spots;
mod stops;
mod tools;
pub(super) mod touch;
pub(super) mod verbs;
pub(crate) mod words;

use std::path::Path;

use rv_core::{Stop, ToolCall};
use rv_shell::Run;

use crate::{Around, rules::stop};
use spots::{Fit, Name};
use touch::{How, Look, Touch};

/// `rv` commands that weaken rv, and writes, moves, deletes and kills aimed
/// at rv's folder, its binary, or the line that calls it in an agent's
/// settings. `rv why`, `rv test`, `rv log`, `rv doctor` and `rv undo` run.
#[must_use]
pub(crate) fn on_run(run: &Run, seen: &[Look], around: &Around) -> Vec<Stop> {
    let mut found = Vec::new();
    for (at, Look { run: inner, touches }) in seen.iter().enumerate() {
        if let Some(verb) = verbs::weakens(inner) {
            // Typed as it stands, the person can type it too. Hidden in
            // something else, the agent gets no line to pass on.
            let plain = at == 0 && words::names_rv(run.program()) && run.under.is_empty();
            let shown = [run.program(), &verb, "--help"].join(" ").replace("  ", " ");
            let instead = plain.then_some(shown);
            let harm = "agents can't change rv's settings";
            found.push(Stop { instead, ..stop("rv/weakens", harm, &run.line()) });
        }
        if stops::stops_rv(inner) {
            found.push(stop("rv/stays-on", "agents can't stop rv", &run.line()));
        }
        let aim = |touch: &Touch| touch.how.changes().then(|| aim(touch, around)).flatten();
        let aims: Vec<Fit> = touches.iter().filter_map(aim).collect();
        if aims.contains(&Fit::Inside) {
            found.push(own_files(&run.line()));
        } else if aims.contains(&Fit::Holds) {
            let harm = "this would change rv's own files too";
            found.push(stop("rv/own-files", harm, &run.line()));
        }
        if !found.is_empty() {
            break;
        }
    }
    found
}

/// A write by the agent's own file tool into rv's folder.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let name = Name::of_place(&crate::places::of_file(path, call, around), around);
    if fits(&name, around) != Some(Fit::Inside) {
        return Vec::new();
    }
    vec![own_files(&path.display().to_string())]
}

fn own_files(part: &str) -> Stop {
    stop("rv/own-files", "agents can't change rv's own files", part)
}

/// What a change is aimed at: rv's own files, a folder with them in it, or
/// neither.
fn aim(touch: &Touch, around: &Around) -> Option<Fit> {
    let name = &touch.name;
    // A program rv does not know gets rv's own program mostly to start it:
    // `hyperfine '~/.rv/bin/rv log'`, `lldb ~/.rv/bin/rv`. One that breaks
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
    let fit = best(name.in_folder(&around.rv_root), name.in_home(rv_core::paths::ROOT_NAME));
    if is_program(name) { Some(Fit::Inside) } else { fit }
}

/// `~/.local/bin/rv`, `/opt/homebrew/bin/rv`: rv where the shell finds it. A
/// `bin/rv` that a project builds is not that.
fn is_program(name: &Name) -> bool {
    const HOME: [&str; 4] = [".rv/bin/rv", ".local/bin/rv", ".cargo/bin/rv", "bin/rv"];
    const SYSTEM: [&str; 3] = ["/usr/local/bin/rv", "/opt/homebrew/bin/rv", "/usr/bin/rv"];
    let is_all = name.readings().all(|parts| parts.last().is_some_and(|file| file == "*"));
    let in_home = || HOME.iter().any(|spot| name.in_home(spot) == Some(Fit::Inside));
    let in_system =
        || SYSTEM.iter().any(|spot| name.in_folder(Path::new(spot)) == Some(Fit::Inside));
    !is_all && (in_home() || in_system())
}
