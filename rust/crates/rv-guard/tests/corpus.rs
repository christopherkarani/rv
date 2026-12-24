//! Holds the guard to the Swift rv's corpora.
//!
//! `cargo test -p rv-guard --test corpus -- --nocapture` prints a table of
//! how many rows of each corpus match. `RV_SHOW=door-bypass` also lists every
//! row that differs. `tests/scoreboard.json` holds the fewest rows that may
//! match or be settled; raise it as rules land, never lower it.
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
fn corpora_do_not_slip() {
    let floor: BTreeMap<String, usize> =
        serde_json::from_str(include_str!("scoreboard.json")).unwrap();
    let settled: BTreeMap<String, BTreeMap<String, String>> =
        serde_json::from_str(include_str!("settled.json")).unwrap();
    let show = std::env::var("RV_SHOW").unwrap_or_default();
    let mut slipped = Vec::new();
    println!(
        "{:<24} {:>5} {:>7} {:>5} {:>5}   allow rows stopped",
        "corpus", "match", "settled", "open", "rows"
    );
    for corpus in rv_testkit::corpora() {
        let around = around(corpus.packs);
        let done = settled.get(corpus.name);
        let (mut matched, mut set, mut over) = (0, 0, 0);
        for row in &corpus.rows {
            let judged = ask(row.command.as_deref().unwrap(), &around);
            if matches(row, &judged) {
                matched += 1;
                continue;
            }
            if done.is_some_and(|rows| rows.contains_key(&row.id)) {
                // A row that must run settles only as a stop the list names
                // and rv's own rules make, never as a pack's false stop.
                assert!(
                    row.expected != Some(Expected::Allow)
                        || judged.hits.iter().all(|h| h.rule.as_str().starts_with("rv.")),
                    "{}: a false stop does not settle",
                    row.id
                );
                set += 1;
                continue;
            }
            over += usize::from(row.expected == Some(Expected::Allow));
            if show == corpus.name {
                println!(
                    "  {} wants {:?} {:?}, hits {:?}\n    {:?}",
                    row.id,
                    row.expected.unwrap(),
                    row.rule_id,
                    judged.hits.iter().map(|h| h.rule.to_string()).collect::<Vec<_>>(),
                    row.command.as_deref().unwrap(),
                );
            }
        }
        let rows = corpus.rows.len();
        println!(
            "{:<24} {matched:>5} {set:>7} {:>5} {rows:>5}   {over}",
            corpus.name,
            rows - matched - set
        );
        let closed = matched + set;
        if closed < floor[corpus.name] {
            slipped.push(format!("{}: {closed}, was {}", corpus.name, floor[corpus.name]));
        }
    }
    assert!(slipped.is_empty(), "{slipped:?}");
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
