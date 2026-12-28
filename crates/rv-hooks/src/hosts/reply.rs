//! What each agent wants to hear.

use std::path::Path;

use rv_core::{Host, Stop};
use serde_json::{Value, json};

use crate::{Reply, card};

/// The answer that lets a call run. Silence, except where silence is taken
/// for a broken hook.
pub(super) fn run(host: Host) -> Reply {
    let stdout = match host {
        Host::Cursor => r#"{"permission":"allow"}"#,
        Host::Antigravity => r#"{"decision":"allow"}"#,
        _ => "",
    };
    Reply { stdout: stdout.to_owned(), ..Reply::default() }
}

/// The answer that lets a call run and shows the person a line.
pub(super) fn run_and_tell(host: Host, line: &str) -> Reply {
    match host {
        Host::Claude | Host::Codex => say(&json!({ "systemMessage": line }), 0),
        // On standard output, rv's scripts take every word for a stop, and
        // older ones close standard error.
        Host::Opencode | Host::Pi => Reply { stderr: line.to_owned(), ..run(host) },
        _ => run(host),
    }
}

/// The answer that stops a call.
pub(super) fn stop(host: Host, stop: &Stop, person: Option<&str>) -> Reply {
    let text = card::for_agent(stop, person);
    match host {
        Host::Claude => {
            let mut decision = decided(&text);
            if let (Some(rule), Some(fields)) = (pack_rule(stop), decision.as_object_mut()) {
                fields.insert("ruleId".into(), json!(rule.as_str()));
                fields.insert("packId".into(), json!(rule.pack()));
            }
            say(
                &json!({
                    "systemMessage": card::for_person(stop),
                    "hookSpecificOutput": decision,
                }),
                0,
            )
        }
        Host::Muse => say(&json!({ "hookSpecificOutput": decided(&text) }), 0),
        // Exit 2 alone is enough for Codex, which then shows what is on
        // standard error. The JSON says the same for a version that reads it.
        Host::Codex => Reply {
            stderr: text.clone(),
            ..say(&json!({ "decision": "block", "reason": text }), 2)
        },
        Host::Cursor => say(
            &json!({
                "permission": "deny",
                "user_message": card::for_person(stop),
                "agent_message": text,
            }),
            0,
        ),
        Host::Grok => say(&denied(&text, stop), 0),
        // Only what its manual names. It may throw away an answer with more.
        Host::Antigravity => say(&json!({ "decision": "deny", "reason": text }), 0),
        // rv's own script in these four reads the answer, and lets a call run
        // only on exit 0 and silence.
        Host::Opencode | Host::Pi | Host::Hermes | Host::Openclaw => say(&denied(&text, stop), 1),
    }
}

/// The answer that keeps changed settings out. Only Claude asks.
pub(super) fn keep_out(stop: &Stop, file: &Path) -> Reply {
    let text = card::kept_out(stop, file);
    say(&json!({ "decision": "block", "reason": text, "systemMessage": text }), 0)
}

fn say(answer: &Value, exit: u8) -> Reply {
    Reply { stdout: answer.to_string(), stderr: String::new(), exit }
}

/// Claude's shape, which Muse copies.
fn decided(text: &str) -> Value {
    json!({
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": text,
    })
}

fn denied(text: &str, stop: &Stop) -> Value {
    let mut answer = json!({ "decision": "deny", "reason": text });
    if let Some(fields) = answer.as_object_mut() {
        if let Some(rule) = pack_rule(stop) {
            fields.insert("rule".into(), json!(rule.as_str()));
        }
        fields.insert("next".into(), json!(card::next(stop)));
    }
    answer
}

/// The rule, unless it is one of rv's own. There is no pack to look up then.
fn pack_rule(stop: &Stop) -> Option<&rv_core::RuleId> {
    stop.rule.as_ref().filter(|rule| rule.pack() != "rv")
}
