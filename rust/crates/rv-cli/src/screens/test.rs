//! `rv test`: the answer an agent would get, without running anything.

use std::process::ExitCode;

use rv_core::{CallKind, Host, Judgement, Paths, ToolCall, Verdict};
use rv_guard::{DEADLINE, judge_in_time};
use serde_json::json;

use crate::{hook, look};

pub(super) fn show(command: &str, json: bool, paths: Option<&Paths>) -> ExitCode {
    let call = ToolCall {
        host: Host::Claude,
        session: None,
        cwd: std::env::current_dir().ok(),
        kind: CallKind::Shell(command.to_owned()),
    };
    let judgement = judge_in_time(&call, &hook::around(&call, paths), DEADLINE);
    if json {
        anstream::println!("{}", as_json(command, &judgement));
    } else {
        as_screen(&judgement);
    }
    if judgement.stops() { ExitCode::FAILURE } else { ExitCode::SUCCESS }
}

fn as_screen(judgement: &Judgement) {
    look::header("test");
    let Verdict::Stop(stop) = &judgement.verdict else {
        look::done("Runs");
        for hit in &judgement.hits {
            look::detail(&format!("{} matched, and is let go", hit.rule));
        }
        return;
    };
    look::stopped(&format!("Stopped · {}", stop.reason));
    look::detail(&look::plain(&stop.excerpt));
    if let Some(rule) = &stop.rule {
        look::detail(rule.as_str());
    }
    if let Some(instead) = &stop.instead {
        look::next("Safer:", instead);
    }
}

/// One line, the same words as the log's.
fn as_json(command: &str, judgement: &Judgement) -> serde_json::Value {
    let (rule, reason) = match &judgement.verdict {
        Verdict::Run => (None, None),
        Verdict::Stop(stop) => (stop.rule.as_ref(), Some(&stop.reason)),
    };
    let hits: Vec<_> = judgement
        .hits
        .iter()
        .map(|hit| json!({ "rule": hit.rule, "severity": hit.severity, "let_go": hit.let_go }))
        .collect();
    json!({
        "command": command,
        "stopped": judgement.stops(),
        "rule": rule,
        "reason": reason,
        "hits": hits,
        "unread": judgement.unread,
    })
}
