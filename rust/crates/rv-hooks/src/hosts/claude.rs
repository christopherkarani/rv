//! Claude Code's `PreToolUse` hook: JSON in; to stop, JSON out with exit 0.

use std::path::PathBuf;

use rv_core::{CallKind, Host, Stop, ToolCall};
use serde::Deserialize;
use serde_json::json;

use crate::{Codec, Reply, Request, card};

#[derive(Debug, Clone, Copy)]
pub(crate) struct Claude;

#[derive(Deserialize)]
struct Sent {
    session_id: Option<String>,
    cwd: Option<PathBuf>,
    tool_name: Option<String>,
    #[serde(default)]
    tool_input: Input,
}

#[derive(Default, Deserialize)]
struct Input {
    command: Option<String>,
    file_path: Option<PathBuf>,
    path: Option<PathBuf>,
    notebook_path: Option<PathBuf>,
}

impl Codec for Claude {
    fn host(&self) -> Host {
        Host::Claude
    }

    fn read(&self, input: &[u8]) -> Request {
        let Ok(sent) = serde_json::from_slice::<Sent>(input) else { return Request::Unreadable };
        let Some(tool) = sent.tool_name else { return Request::Unreadable };
        let Input { command, file_path, path, notebook_path } = sent.tool_input;
        let file = file_path.or(notebook_path).or(path);
        let kind = match (tool.as_str(), file) {
            ("Bash" | "PowerShell" | "Monitor", _) => match command {
                Some(command) if !command.is_empty() => CallKind::Shell(command),
                _ => return Request::Unreadable,
            },
            ("Read" | "Grep" | "Glob" | "LS", Some(file)) => CallKind::Read(file),
            ("Write" | "Edit" | "MultiEdit" | "NotebookEdit", Some(file)) => {
                CallKind::Write(vec![file])
            }
            _ => CallKind::Other(tool),
        };
        Request::Call(ToolCall {
            host: Host::Claude,
            session: sent.session_id,
            cwd: sent.cwd,
            kind,
        })
    }

    fn run(&self) -> Reply {
        Reply::default()
    }

    fn stop(&self, stop: &Stop, person: Option<&str>) -> Reply {
        let mut decision = json!({
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": card::for_agent(stop, person),
        });
        if let (Some(rule), Some(fields)) = (&stop.rule, decision.as_object_mut()) {
            fields.insert("ruleId".into(), json!(rule.as_str()));
            fields.insert("packId".into(), json!(rule.pack()));
            fields.insert("severity".into(), json!(stop.severity));
        }
        let answer = json!({
            "systemMessage": card::for_person(stop),
            "hookSpecificOutput": decision,
        });
        Reply { stdout: answer.to_string(), ..Reply::default() }
    }
}
