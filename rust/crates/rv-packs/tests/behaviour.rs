//! The owner's list: what stops today and what runs. Stops that depend on
//! which folder a path is in are left out, because they are judged elsewhere.

#![allow(clippy::unwrap_used)]

use rv_shell::{Limits, read};

const STOPS: &str = include_str!("behaviour/stops.txt");
const RUNS: &str = include_str!("behaviour/runs.txt");
/// Commands of an ordinary day, for all packs.
const EVERYDAY: &str = include_str!("behaviour/everyday.txt");

fn stopped_by(command: &str) -> Vec<&'static str> {
    let reading = read(command, &Limits::default());
    let hits = reading.runs.iter().flat_map(|run| rv_packs::hits(run, &|_| true));
    hits.map(|hit| hit.rule.id).collect()
}

#[test]
fn listed_stops_stop() {
    let run: Vec<&str> = STOPS.lines().filter(|c| stopped_by(c).is_empty()).collect();
    assert!(run.is_empty(), "these run: {run:#?}");
}

#[test]
fn listed_runs_run() {
    for command in RUNS.lines().chain(EVERYDAY.lines()) {
        assert_eq!(stopped_by(command), Vec::<&str>::new(), "{command}");
    }
}
