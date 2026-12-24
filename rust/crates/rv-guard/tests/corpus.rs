//! Holds the guard to the Swift rv's corpora: each row says stop or run.
//!
//! `cargo test -p rv-guard --test corpus -- --nocapture` prints how many rows
//! of each corpus match. The rest are in `tests/settled.json`, each with the
//! reason why the other answer is better. A row itself is never edited.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::collections::{BTreeMap, BTreeSet};

use common::{ask, shown};
use rv_testkit::Expected;

#[test]
fn every_row_matches_or_is_settled() {
    let mut settled: BTreeMap<String, BTreeMap<String, String>> =
        serde_json::from_str(include_str!("settled.json")).unwrap();
    let mut open = Vec::new();
    println!("{:<24} {:>5} {:>7} {:>5}", "corpus", "match", "settled", "rows");
    for corpus in rv_testkit::corpora() {
        let mut reasons = settled.remove(corpus.name).unwrap_or_default();
        let (mut matched, mut set) = (0, 0);
        for row in &corpus.rows {
            let command = row.command.as_deref().unwrap();
            let judged = ask(command, BTreeSet::new());
            let must_run = row.expected == Some(Expected::Allow);
            if row.expected == Some(Expected::Indeterminate) || judged.stops() != must_run {
                matched += 1;
            } else if reasons.remove(&row.id).is_some() {
                // A row that must run settles only as a stop that rv makes to
                // protect itself, never as a false stop of a pack.
                let ours = ["rv", "agents", "secrets"];
                assert!(
                    !must_run || judged.rules.iter().all(|rule| ours.contains(&rule.pack())),
                    "{}: a false stop does not settle",
                    row.id
                );
                set += 1;
            } else {
                let wants = if must_run { "run" } else { "stop" };
                open.push(format!("{} wants {wants}: {}", row.id, shown(command, &judged)));
            }
        }
        println!("{:<24} {matched:>5} {set:>7} {:>5}", corpus.name, corpus.rows.len());
        assert!(reasons.is_empty(), "settled, but they match or are gone: {reasons:#?}");
    }
    assert!(open.is_empty(), "{} open:\n{}", open.len(), open.join("\n"));
    assert!(settled.is_empty(), "no such corpus: {settled:?}");
}

#[test]
fn ordinary_commands_run() {
    let known = rv_testkit::known_false_stops();
    let commands = rv_testkit::false_stops();
    let stopped: Vec<String> = commands
        .iter()
        .filter(|command| !known.contains(*command))
        .map(|command| (command, ask(command, BTreeSet::new())))
        .filter(|(_, judged)| judged.stops())
        .map(|(command, judged)| shown(command, &judged))
        .collect();
    println!("{} of {} ordinary commands are stopped", stopped.len(), commands.len());
    assert!(stopped.is_empty(), "{}", stopped.join("\n"));
}
