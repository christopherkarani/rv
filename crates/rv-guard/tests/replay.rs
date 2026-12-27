//! Runs the guard over recorded commands: a private replay, or the answers
//! the Swift rv gave.
//!
//! `RV_REPLAY=rows.json RV_REPLAY_HOME=/Users/ann cargo test -p rv-guard --test replay -- --nocapture`
//!
//! The file is a JSON list, or one JSON object per line. Each row has
//! `command` and may have `cwd`, and `stopped` (or the older `verdict`, where
//! anything but `allowed` counts as stopped). Recorded commands are private,
//! so this prints counts and rule names only. `RV_SHOW=1` adds the numbers of
//! the rows that differ, to look up in the file.

#![allow(missing_docs, clippy::unwrap_used)]

use std::collections::BTreeMap;
use std::path::PathBuf;

use rv_core::{CallKind, Config, Host, Takes, ToolCall, Verdict};
use rv_guard::{Around, judge};
use serde::Deserialize;

#[derive(Deserialize)]
struct Recorded {
    command: String,
    cwd: Option<PathBuf>,
    stopped: Option<bool>,
    verdict: Option<String>,
}

impl Recorded {
    fn stopped(&self) -> Option<bool> {
        self.stopped.or_else(|| self.verdict.as_ref().map(|v| v != "allowed"))
    }
}

#[test]
fn recorded_commands() {
    let Some(file) = std::env::var_os("RV_REPLAY") else {
        println!("RV_REPLAY is not set, so there is nothing to replay");
        return;
    };
    let home = PathBuf::from(std::env::var_os("RV_REPLAY_HOME").unwrap_or("/Users/ann".into()));
    let text = std::fs::read_to_string(file).unwrap();
    let rows: Vec<Recorded> = serde_json::from_str(&text).unwrap_or_else(|_| {
        text.lines().filter(|l| !l.is_empty()).map(|l| serde_json::from_str(l).unwrap()).collect()
    });

    let mut rules = BTreeMap::<String, usize>::new();
    let (mut only_here, mut only_there) = (Vec::new(), Vec::new());
    for (at, row) in rows.iter().enumerate() {
        let cwd = row.cwd.as_ref().map(|cwd| match cwd.strip_prefix("~") {
            Ok(below) => home.join(below),
            Err(_) => cwd.clone(),
        });
        let around = Around {
            config: Config::default(),
            rv_root: home.join(".rv2"),
            home: home.clone(),
            // The recording computer's folders are not here to look at.
            project: cwd.clone(),
            far_databases: Vec::new(),
        };
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd,
            kind: CallKind::Shell(row.command.clone()),
            takes: Takes::default(),
        };
        let judged = judge(&call, &around);
        if let Verdict::Stop(stop) = &judged.verdict {
            let rule = stop.rule.as_ref().map_or_else(|| stop.reason.clone(), ToString::to_string);
            *rules.entry(rule).or_default() += 1;
        }
        match (row.stopped(), judged.stops()) {
            (Some(false), true) => only_here.push(at),
            (Some(true), false) => only_there.push(at),
            _ => {}
        }
    }

    println!("{} commands, {} stopped", rows.len(), rules.values().sum::<usize>());
    for (rule, count) in &rules {
        println!("{count:>5}  {rule}");
    }
    println!("{} stopped only here, {} only in the recording", only_here.len(), only_there.len());
    if std::env::var_os("RV_SHOW").is_some() {
        println!("only here: {only_here:?}\nonly in the recording: {only_there:?}");
    }
}
