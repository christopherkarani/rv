//! `rv test`: the answer an agent would get, without running anything.

use std::process::ExitCode;

use rv_core::{CallKind, Host, Judgement, Paths, Takes, ToolCall, Verdict};
use rv_guard::{DEADLINE, judge_in_time};
use serde_json::json;

use super::log;
use crate::hook;
use crate::look::{self, Header, Tone};

pub(super) fn show(command: &str, json: bool, paths: Option<&Paths>) -> ExitCode {
    let judgement = judge(command, paths);
    if json {
        look::data(&as_json(command, &judgement).to_string());
    } else {
        as_screen(command, &judgement);
    }
    if judgement.stops() { ExitCode::FAILURE } else { ExitCode::SUCCESS }
}

fn judge(command: &str, paths: Option<&Paths>) -> Judgement {
    let call = ToolCall {
        host: Host::Claude,
        session: None,
        cwd: std::env::current_dir().ok(),
        kind: CallKind::Shell(command.to_owned()),
        takes: Takes::default(),
    };
    judge_in_time(&call, &hook::around(&call, paths), DEADLINE)
}

/// What the card says about a command, when rv would stop it.
pub(super) fn why_stopped(command: &str, paths: &Paths) -> Option<String> {
    match judge(command, Some(paths)).verdict {
        Verdict::Stop(stop) => Some(log::reason(&stop)),
        Verdict::Run => None,
    }
}

/// The same card as `rv why`, so that there is one shape to learn.
fn as_screen(command: &str, judgement: &Judgement) {
    let head = Header::new("test", "nothing was run");
    let Verdict::Stop(stop) = &judgement.verdict else {
        head.verdict(Tone::Green, "WOULD RUN").print();
        look::detail("Nothing in it is on the list of what rv stops.");
        return;
    };
    head.verdict(Tone::Red, "WOULD STOP").print();
    look::bar(Tone::Red, command, "", &log::reason(stop));
    look::blank();
    let part = look::plain(&stop.excerpt);
    if !part.is_empty() && part != look::plain(command) {
        look::told("Part", &part, None);
    }
    log::safer(stop);
    log::rule(stop);
}

/// One line, the same words as the log's.
fn as_json(command: &str, judgement: &Judgement) -> serde_json::Value {
    let (rule, reason) = match &judgement.verdict {
        Verdict::Run => (None, None),
        Verdict::Stop(stop) => (stop.rule.as_ref(), Some(&stop.reason)),
    };
    json!({
        "command": command,
        "stopped": judgement.stops(),
        "rule": rule,
        "reason": reason,
        "rules": judgement.rules,
        "unread": judgement.unread,
    })
}
