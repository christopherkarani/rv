//! Asks the hook, the way the agent asks it.

use std::io::{Read as _, Write as _};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use rv_core::paths::COMMAND_NAME;
use rv_core::{CallKind, Host, Paths, ToolCall};
use serde_json::{Value, json};

use super::shell_line;

/// The session of a call that is only a test. Nobody runs its command.
const SESSION: &str = "rv doctor";

/// A command that rv must let run.
const HARMLESS: &str = "git status";

/// Longer than an agent would wait for a command it wants to run.
const PATIENCE: Duration = Duration::from_secs(10);

/// A command that rv must stop, whatever packs are on.
fn harmful() -> String {
    format!("{COMMAND_NAME} uninstall")
}

/// Whether a call is one of [`prove`]'s own. Such a call is not in the log,
/// or `rv why` would explain the doctor's question instead of the last stop.
#[must_use]
pub fn is_proof(call: &ToolCall) -> bool {
    let CallKind::Shell(command) = &call.kind else { return false };
    call.session.as_deref() == Some(SESSION) && (command == HARMLESS || *command == harmful())
}

/// Asks rv twice through the agent's own hook line: about a command it must
/// stop and one it must not. Returns how long an answer took.
///
/// In OpenCode, Pi, Hermes and OpenClaw a script asks rv; `check` has seen
/// that it is the one rv wrote, so rv is asked here directly.
///
/// # Errors
///
/// With what went wrong, in words that follow the agent's name.
pub fn prove(host: Host, paths: &Paths) -> Result<Duration, String> {
    let start = Instant::now();
    let runs = ask(host, paths, HARMLESS)?;
    let took = start.elapsed();
    if !runs {
        return Err("its hook stops a harmless command".to_owned());
    }
    if ask(host, paths, &harmful())? {
        return Err("its hook lets a command run that rv stops".to_owned());
    }
    Ok(took)
}

/// Whether the agent would run the command after this answer.
fn ask(host: Host, paths: &Paths, command: &str) -> Result<bool, String> {
    let mut hook = match host {
        Host::Opencode | Host::Pi | Host::Hermes | Host::Openclaw => {
            let mut rv = Command::new(paths.binary());
            rv.args(["hook", host.word()]);
            rv
        }
        _ => {
            let mut shell = Command::new("/bin/sh");
            shell.args(["-c", &shell_line(host, paths)]);
            shell
        }
    };
    let no_answer = |_| "its hook can't be started".to_owned();
    hook.current_dir("/").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    let mut child = hook.spawn().map_err(no_answer)?;
    let sent = request(host, command, paths).to_string();
    if let Some(mut input) = child.stdin.take() {
        // A hook that ends without reading shows itself in how it ends.
        let _ = input.write_all(sent.as_bytes());
    }
    let start = Instant::now();
    let exit = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.code(),
            Ok(None) if start.elapsed() < PATIENCE => std::thread::sleep(Duration::from_millis(1)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("its hook doesn't answer".to_owned());
            }
        }
    };
    let mut said = String::new();
    if let Some(mut output) = child.stdout.take() {
        let _ = output.read_to_string(&mut said);
    }
    understood(host, exit, said.trim()).ok_or_else(|| {
        if paths.binary().is_file() {
            "its hook gives an answer the agent can't use".to_owned()
        } else {
            "its hook calls an rv that is not there".to_owned()
        }
    })
}

/// The call as this agent sends it.
fn request(host: Host, command: &str, paths: &Paths) -> Value {
    let cwd = paths.home().display().to_string();
    match host {
        Host::Claude | Host::Codex | Host::Muse => json!({
            "hook_event_name": "PreToolUse", "session_id": SESSION, "cwd": cwd,
            "tool_name": "Bash", "tool_input": {"command": command},
        }),
        Host::Cursor => json!({
            "hook_event_name": "beforeShellExecution", "conversation_id": SESSION, "cwd": cwd,
            "command": command,
        }),
        Host::Grok => json!({
            "hookEventName": "pre_tool_use", "sessionId": SESSION, "cwd": cwd,
            "toolName": "run_terminal_command", "toolInput": {"command": command},
        }),
        Host::Antigravity => json!({
            "conversationId": SESSION, "workspacePaths": [cwd],
            "toolCall": {"name": "run_command", "args": {"CommandLine": command, "Cwd": cwd}},
        }),
        Host::Opencode => json!({
            "tool": "bash", "sessionID": SESSION, "cwd": cwd, "args": {"command": command},
        }),
        Host::Pi => json!({
            "toolName": "bash", "sessionId": SESSION, "cwd": cwd, "input": {"command": command},
        }),
        Host::Hermes => json!({
            "toolName": "terminal", "sessionId": SESSION, "cwd": cwd, "args": {"command": command},
        }),
        Host::Openclaw => json!({
            "toolName": "exec", "sessionId": SESSION, "cwd": cwd, "params": {"command": command},
        }),
    }
}

/// What the agent makes of the answer: `true` runs, `false` stops, `None` is
/// an answer rv never gives.
fn understood(host: Host, exit: Option<i32>, said: &str) -> Option<bool> {
    let answer = || serde_json::from_str::<Value>(said).ok();
    let word = |at: &str| {
        let answer = answer()?;
        Some(answer.pointer(at)?.as_str()?.to_owned())
    };
    let silent = said.is_empty();
    match host {
        Host::Claude | Host::Muse => match exit? {
            0 if silent => Some(true),
            0 => (word("/hookSpecificOutput/permissionDecision")? == "deny").then_some(false),
            _ => None,
        },
        Host::Codex => match exit? {
            0 if silent => Some(true),
            2 => (word("/decision")? == "block").then_some(false),
            _ => None,
        },
        Host::Cursor | Host::Antigravity => {
            let at = if host == Host::Cursor { "/permission" } else { "/decision" };
            match (exit?, word(at)?.as_str()) {
                (0, "allow") => Some(true),
                (0, "deny") => Some(false),
                _ => None,
            }
        }
        Host::Grok => match exit? {
            0 if silent => Some(true),
            0 => (word("/decision")? == "deny").then_some(false),
            _ => None,
        },
        Host::Opencode | Host::Pi | Host::Hermes | Host::Openclaw => match exit? {
            0 if silent => Some(true),
            1 => (word("/decision")? == "deny").then_some(false),
            _ => None,
        },
    }
}
