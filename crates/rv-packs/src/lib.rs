//! The commands rv stops, one file per tool, written from the tool's manual.
//!
//! The guard reads a command with `rv-shell` and asks about each of its runs:
//!
//! ```
//! use rv_packs::hits;
//!
//! let reading = rv_shell::read("sudo git -C app reset --har", &rv_shell::Limits::default());
//! let hits: Vec<_> = reading.runs.iter().flat_map(|run| hits(run, &|_| false)).collect();
//! assert_eq!(hits[0].rule.id, "git/discard-changes");
//! assert_eq!(hits[0].rule.harm, "throws away changes you haven't committed");
//! ```
//!
//! `on` says which optional packs the person turned on; packs that are
//! [`always_on`](Pack::always_on) are never asked about. A run is judged by
//! itself: no rule needs the runs around it.
//!
//! Files and folders are judged by the guard. No rule here asks where a path
//! is, so there is none for `rm`, `mv` or `find`.
//!
//! # Adding a rule
//!
//! A pack is a list of [`Tool`]s. A tool has its names, a [`Grammar`] that
//! lists its options the way the manual does, and its [`Rule`]s:
//!
//! ```
//! use rv_packs::{Grammar, Rule, Style, Tool, on, rule};
//!
//! const DOCKER: Tool = Tool::new(&["docker"], GRAMMAR, RULES);
//!
//! const GRAMMAR: Grammar = Grammar::new(Style::Go, "-H|--host= --context=")
//!     .commands(&[("volume rm|remove", "-f|--force")]);
//!
//! const RULES: &[Rule] = &[rule("docker/delete-volume", "deletes a volume and the data in it")
//!     .on(&[on("volume rm|remove")])
//!     .source("docker volume rm, https://docs.docker.com/reference/cli/docker/volume/rm/")
//!     .stops(&["docker volume rm db"])
//!     .runs(&["docker volume ls", "docker run --name 'volume rm' app"])];
//! # assert_eq!(DOCKER.rules.len(), 1);
//! ```
//!
//! The crate's tests run every rule's examples, and check that each option a
//! rule asks for is one that the grammar knows.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod address;
mod call;
mod grammar;
mod index;
mod packs;
mod rule;
mod sql;

use rv_shell::Run;

pub use address::{Facts, far_databases};
pub use call::Call;
pub use grammar::{Grammar, Style};
pub use packs::orm::{may_wipe, schema, wipes};
pub use rule::{Instead, Pack, Rule, Shape, Tool, on, rule};

/// Every pack there is, in the order a person sees them.
pub static PACKS: &[Pack] = &[
    packs::git::PACK,
    packs::disk::PACK,
    packs::computer::PACK,
    packs::docker::PACK,
    packs::terraform::PACK,
    packs::pulumi::PACK,
    packs::kubernetes::PACK,
    packs::aws::PACK,
    packs::google::PACK,
    packs::azure::PACK,
    packs::databases::PACK,
    packs::hosted::PACK,
    packs::orm::PACK,
    packs::github::PACK,
    packs::gitlab::PACK,
];

/// A rule that a command matches.
#[derive(Debug, Clone, Copy)]
pub struct Hit {
    /// The pack it is from.
    pub pack: &'static Pack,
    /// The rule, with what to tell the person.
    pub rule: &'static Rule,
}

/// The rules that stop this command. Empty for nearly all.
#[must_use]
pub fn hits(run: &Run, on: &dyn Fn(&str) -> bool) -> Vec<Hit> {
    hits_with(run, &Facts { on, given: &|name| set_by(run, name), far: &|_| false })
}

/// What stands in front of a run for a variable: `RAILS_ENV=test rake`.
#[must_use]
pub fn set_by(run: &Run, name: &str) -> Option<String> {
    run.assigns.iter().rfind(|(set, _)| set == name).map(|(_, value)| value.text.clone())
}

/// The same, with what is known about the run from around it.
#[must_use]
pub fn hits_with(run: &Run, facts: &Facts<'_>) -> Vec<Hit> {
    let mut hits = Vec::new();
    let mut ask = |name: &str| {
        for entry in index::find(name) {
            if entry.tool.is_common_word && run.is_function {
                continue;
            }
            if entry.pack.always_on || (facts.on)(entry.pack.id) {
                let mut call = Call::read(run, &entry.tool.grammar, entry.means, facts);
                let rules = entry.tool.rules.iter().filter(|rule| rule.matches(&mut call));
                hits.extend(rules.map(|rule| Hit { pack: entry.pack, rule }));
            }
        }
    };
    ask(run.program());
    if !run.redirects.is_empty() {
        ask(index::REDIRECT);
    }
    hits
}

/// Whether a rule is about this program, wherever its name stands. `shutdown`
/// among the words of another program is something else.
#[must_use]
pub fn knows(program: &str) -> bool {
    index::find(program).iter().any(|entry| !entry.tool.is_common_word)
}

/// The pack a person means by a word: `databases`, `postgres` or `psql`.
#[must_use]
pub fn called(word: &str) -> Option<&'static Pack> {
    let is = |name: &&str| name.eq_ignore_ascii_case(word);
    PACKS
        .iter()
        .find(|pack| is(&pack.id) || pack.also.iter().any(is))
        .or_else(|| PACKS.iter().find(|pack| pack.tools.iter().flat_map(|tool| tool.names).any(is)))
}
