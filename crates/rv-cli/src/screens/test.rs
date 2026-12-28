//! `rv test`: the answer an agent would get, without running anything.

use std::process::ExitCode;

use rv_core::paths::ROOT_NAME;
use rv_core::{CallKind, Host, Judgement, Paths, Takes, ToolCall, Verdict};
use rv_guard::{Around, DEADLINE, judge_in_time};
use rv_packs::{PACKS, Pack};
use serde_json::json;

use super::log;
use crate::hook;
use crate::look::{self, Header, Tone};

pub(super) fn show(command: &str, json: bool, paths: Option<&Paths>) -> ExitCode {
    let call = typed(command);
    // From a build folder it still answers for the home folder of whoever
    // asks, as it would once it is installed.
    let there = std::env::home_dir().map(|home| Paths::at(home.join(ROOT_NAME), home));
    let around = hook::around(&call, paths.or(there.as_ref()));
    let judgement = judge_in_time(&call, &around, DEADLINE);
    let off = if judgement.stops() { None } else { would_stop(&call, &around) };
    if json {
        look::data(&as_json(command, &judgement, off).to_string());
    } else {
        as_screen(command, &judgement, off);
    }
    if judgement.stops() { ExitCode::FAILURE } else { ExitCode::SUCCESS }
}

/// The command as Claude would send it from here.
fn typed(command: &str) -> ToolCall {
    ToolCall {
        host: Host::Claude,
        session: None,
        cwd: std::env::current_dir().ok(),
        kind: CallKind::Shell(command.to_owned()),
        takes: Takes::default(),
    }
}

/// What the card says about a command, when rv would stop it.
pub(super) fn why_stopped(command: &str, paths: &Paths) -> Option<String> {
    let call = typed(command);
    match judge_in_time(&call, &hook::around(&call, Some(paths)), DEADLINE).verdict {
        Verdict::Stop(stop) => Some(log::reason(&stop)),
        Verdict::Run => None,
    }
}

/// The tool whose rules would stop it, if somebody turned them on.
fn would_stop(call: &ToolCall, around: &Around) -> Option<&'static Pack> {
    let is_off = |pack: &&Pack| !pack.always_on && !around.config.packs.contains(pack.id);
    let stops = |packs: &[&Pack]| {
        let mut around = around.clone();
        around.config.packs.extend(packs.iter().map(|pack| pack.id.to_owned()));
        judge_in_time(call, &around, DEADLINE).stops()
    };
    let off: Vec<&Pack> = PACKS.iter().filter(is_off).collect();
    if !stops(&off) {
        return None;
    }
    off.into_iter().find(|pack| stops(&[pack]))
}

/// The same card as `rv why`, so that there is one shape to learn.
fn as_screen(command: &str, judgement: &Judgement, off: Option<&Pack>) {
    let head = Header::new("test", "nothing was run");
    let Verdict::Stop(stop) = &judgement.verdict else {
        head.verdict(Tone::Green, "WOULD RUN").print();
        let Some(off) = off else {
            look::detail("Nothing in it is on the list of what rv stops.");
            return;
        };
        look::detail(&format!("rv has rules for {} that stop it. They are off.", off.title));
        look::next("Turn them on", &format!("rv protect {}", off.id));
        return;
    };
    head.verdict(Tone::Red, "WOULD STOP").print();
    look::bar(Tone::Red, command, "", &log::reason(stop));
    look::blank();
    let part = look::plain(&stop.excerpt);
    if !part.is_empty() && part != look::plain(command) {
        look::told("Part", &part, None);
    }
    log::names(stop);
    log::safer(stop);
    log::rule(stop);
}

/// One line, the same words as the log's.
fn as_json(command: &str, judgement: &Judgement, off: Option<&Pack>) -> serde_json::Value {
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
        "stops_with": off.map(|pack| pack.id),
    })
}
