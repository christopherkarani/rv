//! The rules: those of the packs, and those that need to know where a file is
//! or what rv is.
//!
//! Each file here is one subject. A rule never decides "run", it only stays
//! silent.

pub mod agent_settings;
pub(crate) mod downloads;
pub mod folders;
mod fresh;
pub mod key_files;
mod key_names;
mod made_up;
mod names;
mod own_programs;
mod refs;
pub mod rv_itself;

use std::path::{Path, PathBuf};

use rv_core::{CallKind, Deed, RuleId, Stop, ToolCall};
use rv_packs::Hit;
use rv_shell::{Reading, Run};

use crate::{Around, databases};

/// What becomes of the things that a command prints or loads.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct Goes {
    /// The names it prints reach a command that may open them.
    names_go_on: bool,
    /// All that it prints goes to a command that shows only what the keys in
    /// it are called.
    only_key_names: bool,
    /// The keys it loads only go to a program of the project.
    only_own_program: bool,
}

impl Goes {
    fn of(at: usize, runs: &[Run], call: &ToolCall) -> Self {
        // `cat .env >&2 | cut -d= -f1` goes past the pipe.
        let is_beside = matches!(&call.kind, CallKind::Shell(text) if text.contains(">&2") || text.contains("> &2"));
        Self {
            names_go_on: names::go_on(at, runs),
            only_key_names: !is_beside && key_names::only_next(at, runs),
            only_own_program: matches!(&call.kind, CallKind::Shell(text)
                if own_programs::only_get_them(at, runs, text)),
        }
    }
}

/// Every rule for one of these commands. The first stop is the one that a
/// person reads.
pub(crate) fn on_run(at: usize, reading: &Reading, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let Some(run) = reading.runs.get(at) else { return Vec::new() };
    let goes = Goes::of(at, &reading.runs, call);
    let seen = rv_itself::touch::look(run, goes, call, around);
    let mut stops = rv_itself::on_run(run, &seen, around);
    let made_up = made_up::files(at, &reading.runs, call, around);
    stops.extend(key_files::on_run(&seen, &made_up, call, around));
    if stops.is_empty() {
        stops.extend(on_passed_name(at, &reading.runs, &made_up, call, around));
    }
    stops.extend(agent_settings::on_run(at, reading, &seen, call, around));
    let facts = rv_packs::Facts {
        on: &|pack| around.config.packs.contains(pack),
        given: &|name| databases::given(at, reading, name),
        far: &|name| databases::is_far(run, name, call, around),
    };
    let hits = rv_packs::hits_with(run, &facts).into_iter();
    let hits = hits.filter(|hit| !fresh::is_spared(hit.rule.id, at, &reading.runs, call, around));
    stops.extend(hits.map(|hit| of_pack(&hit, run)));
    let places = folders::on_run(at, &reading.runs, call, around);
    if run.is_elsewhere() {
        // The first one is shown. `ssh host 'rm -rf ~'` is about the home
        // folder there, and not about rv's files here.
        return places.into_iter().chain(stops).collect();
    }
    stops.extend(places);
    stops
}

/// `cat $(ls .env)`: a command that opens a `.env` file whose name another one
/// gave it is judged as if the name stood there.
fn on_passed_name(
    at: usize,
    runs: &[Run],
    made_up: &[PathBuf],
    call: &ToolCall,
    around: &Around,
) -> Vec<Stop> {
    let CallKind::Shell(text) = &call.kind else { return Vec::new() };
    let Some((run, names)) = key_files::passed_on::to(at, runs, text) else { return Vec::new() };
    let mut runs = runs.to_vec();
    let mut stops = Vec::new();
    for (run, names) in key_files::passed_on::one_by_one(run, names, call, around) {
        if let Some(place) = runs.get_mut(at) {
            place.clone_from(&run);
        }
        let seen = rv_itself::touch::look(&run, Goes::of(at, &runs, call), call, around);
        stops.extend(key_files::on_passed_name(seen, &names, made_up, call, around));
    }
    stops.truncate(1);
    stops
}

/// The rules about how commands hang together.
pub(crate) fn on_reading(reading: &Reading, text: &str) -> Vec<Stop> {
    let mut stops: Vec<Stop> = downloads::on_runs(&reading.runs, text).into_iter().collect();
    if reading.fork_bomb {
        let harm = "starts itself over and over until the computer stands still";
        stops.push(Stop { yours_to_run: false, ..stop("shell/fork-bomb", harm, text) });
    }
    stops
}

/// Rules for a file the agent reads with its own tool.
pub(crate) fn on_read(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    key_files::on_read(path, call, around)
}

/// Rules for a file the agent writes with its own tool, and for the text it
/// puts there when that is known.
pub(crate) fn on_write(
    path: &Path,
    text: Option<&str>,
    call: &ToolCall,
    around: &Around,
) -> Vec<Stop> {
    let mut stops = rv_itself::on_write(path, call, around);
    stops.extend(key_files::on_write(path, call, around));
    stops.extend(agent_settings::on_write(path, call, around));
    stops.extend(folders::on_write(path, call, around));
    stops.extend(
        text.into_iter().flat_map(|text| agent_settings::on_new_text(path, text, call, around)),
    );
    stops
}

/// A stop for this part of the command.
pub(crate) fn stop(rule: &'static str, harm: &str, part: &str) -> Stop {
    Stop {
        rule: Some(RuleId::fixed(rule)),
        reason: harm.to_owned(),
        instead: None,
        instead_note: None,
        yours_to_run: true,
        excerpt: rv_core::redact::command(&one_line(part)),
        deed: Deed::Run,
        names: Vec::new(),
    }
}

fn of_pack(hit: &Hit, run: &Run) -> Stop {
    let rule = hit.rule;
    Stop {
        instead: rule.instead.map(|safer| safer.command.to_owned()),
        instead_note: rule.instead.map(|safer| safer.note.to_owned()),
        yours_to_run: rule.yours_to_run,
        ..stop(rule.id, rule.harm, &run.line())
    }
}

fn one_line(text: &str) -> String {
    const MOST: usize = 200;
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= MOST {
        return flat;
    }
    flat.chars().take(MOST).chain(['…']).collect()
}
