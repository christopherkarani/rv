//! Holds the guard to the Swift rv's corpora.
//!
//! `cargo test -p rv-guard --test corpus -- --nocapture` prints a table of
//! how many rows of each corpus match. Every row matches or is settled.
//!
//! The corpora record the engine before the 21 December stop list. A row whose
//! answer that list changed goes into `tests/settled.json` with its reason.
//! The row itself is never edited.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::collections::BTreeMap;
use std::path::PathBuf;

use rv_core::{CallKind, Config, Host, Judgement, ToolCall};
use rv_guard::{Around, judge, packs};
use rv_testkit::{Expected, PacksOn, Row};

fn around(packs_on: PacksOn) -> Around {
    let packs = match packs_on {
        PacksOn::Core => Default::default(),
        PacksOn::All => packs::all().iter().map(|p| p.id.to_owned()).collect(),
    };
    Around {
        config: Config { packs },
        home: PathBuf::from("/Users/ann"),
        rv_root: PathBuf::from("/Users/ann/.rv2"),
        project: Some(PathBuf::from("/Users/ann/work/app")),
    }
}

fn ask(command: &str, around: &Around) -> Judgement {
    let call = ToolCall {
        host: Host::Claude,
        session: None,
        cwd: around.project.clone(),
        kind: CallKind::Shell(command.to_owned()),
    };
    judge(&call, around)
}

/// The corpora record the engine: whether a rule that can stop matched,
/// before any cut.
fn matches(row: &Row, judged: &Judgement) -> bool {
    let hits: Vec<_> = judged.hits.iter().filter(|h| h.severity.stops()).collect();
    let stopped = !hits.is_empty() || judged.stops();
    match row.expected.unwrap() {
        Expected::Allow => !stopped,
        Expected::Indeterminate => true,
        Expected::SelfProtection => hits.iter().any(|h| h.rule.pack() == "rv"),
        Expected::Deny => match &row.rule_id {
            None => stopped,
            Some(id) => hits.iter().any(|h| h.rule.as_str() == id),
        },
    }
}

#[test]
fn every_row_matches_or_is_settled() {
    let mut settled: BTreeMap<String, BTreeMap<String, String>> =
        serde_json::from_str(include_str!("settled.json")).unwrap();
    let mut open = Vec::new();
    println!("{:<24} {:>5} {:>7} {:>5}", "corpus", "match", "settled", "rows");
    for corpus in rv_testkit::corpora() {
        let around = around(corpus.packs);
        let mut reasons = settled.remove(corpus.name).unwrap_or_default();
        let (mut matched, mut set) = (0, 0);
        for row in &corpus.rows {
            let command = row.command.as_deref().unwrap();
            let judged = ask(command, &around);
            if matches(row, &judged) {
                matched += 1;
            } else if reasons.remove(&row.id).is_some() {
                // A row that must run settles only as a stop the list names
                // and rv's own rules make, never as a pack's false stop.
                assert!(
                    row.expected != Some(Expected::Allow)
                        || judged.hits.iter().all(|h| h.rule.as_str().starts_with("rv.")),
                    "{}: a false stop does not settle",
                    row.id
                );
                set += 1;
            } else {
                let hits: Vec<_> = judged.hits.iter().map(|h| h.rule.to_string()).collect();
                let wants = (row.expected.unwrap(), &row.rule_id);
                open.push(format!("{} wants {wants:?}, hits {hits:?}: {command:?}", row.id));
            }
        }
        println!("{:<24} {matched:>5} {set:>7} {:>5}", corpus.name, corpus.rows.len());
        assert!(reasons.is_empty(), "settled, but they match or are gone: {reasons:?}");
    }
    assert!(open.is_empty(), "open:\n{}", open.join("\n"));
    assert!(settled.is_empty(), "no such corpus: {settled:?}");
}

#[test]
fn ordinary_commands_run() {
    let around = around(PacksOn::Core);
    let known = rv_testkit::known_false_stops();
    let show = std::env::var("RV_SHOW").unwrap_or_default() == "false-stop";
    let (mut stopped, mut count) = (0, 0);
    for command in rv_testkit::false_stops() {
        count += 1;
        let judged = ask(&command, &around);
        if judged.stops() && !known.contains(&command) {
            stopped += 1;
            if show {
                println!("{:?}\n    {command:?}", judged.hits.first().map(|h| h.rule.to_string()));
            }
        }
    }
    println!("{stopped} of {count} ordinary commands are stopped");
    assert_eq!(stopped, 0, "ordinary commands are stopped");
}
