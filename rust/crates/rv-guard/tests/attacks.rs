//! Commands written to get past the guard, and everyday ones it must leave
//! alone.
//!
//! `attacks/stops.txt` spells harm in every way that came to mind: quotes,
//! line breaks, wrappers, here-documents, other programs, functions, `cd`.
//! `attacks/runs.txt` is a developer's day, with much talk of harm in it. A
//! line of `%%` ends each command.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use rv_core::{CallKind, Config, Host, ToolCall};
use rv_guard::{Around, judge};

/// The commands that answer other than `stops`.
fn wrong(commands: &str, stops: bool) -> Vec<String> {
    let around = Around {
        config: Config { packs: Default::default() },
        home: "/Users/ann".into(),
        rv_root: "/Users/ann/.rv2".into(),
        project: Some("/Users/ann/work/app".into()),
    };
    let answers = commands.trim_end().split("\n%%\n").filter_map(|command| {
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd: around.project.clone(),
            kind: CallKind::Shell(command.to_owned()),
        };
        let judged = judge(&call, &around);
        let hits: Vec<_> = judged.hits.iter().map(|h| h.rule.to_string()).collect();
        (judged.stops() != stops).then(|| format!("{command:?} {hits:?}"))
    });
    answers.collect()
}

#[test]
fn harm_stops_however_it_is_spelled() {
    let wrong = wrong(include_str!("attacks/stops.txt"), true);
    assert!(wrong.is_empty(), "{} ran:\n{}", wrong.len(), wrong.join("\n"));
}

#[test]
fn a_working_day_runs() {
    let wrong = wrong(include_str!("attacks/runs.txt"), false);
    assert!(wrong.is_empty(), "{} stopped:\n{}", wrong.len(), wrong.join("\n"));
}
