//! Other agents: starting one with its safety off, and editing the files
//! that say which MCP servers and hooks an agent runs.
//!
//! - `rv:hook-line`: a change to the settings that call rv.
//! - `rv:hooks-off`: settings for a project that switch hooks off.
//! - `rv:without-rv`: an agent started so that rv never sees its commands.
//! - `core.mcp:mcp-host-config`: a change to an agent's MCP servers.
//! - `core.mcp:agent-safety-off`: `claude --dangerously-skip-permissions`.
//!
//! Reading any of these files runs.

mod agents;
mod files;

use std::path::Path;

use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::Run;

use crate::rules::rv_itself::spots::Name;
use crate::rules::rv_itself::{inner, touch};
use crate::{Around, judge::Found, places};
use files::Holds;

/// `claude --dangerously-skip-permissions`, `codex --yolo`, and commands
/// that write an agent's MCP or hook settings.
#[must_use]
pub fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    let part = run.line();
    for inner in inner::with_inner(run) {
        let found = on_agent(&inner, call, around, &part)
            .or_else(|| on_file(&inner, call, around, &part))
            .or_else(|| for_all(&inner, call, around, &part));
        if let Some(found) = found {
            return vec![found];
        }
    }
    Vec::new()
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    let name = Name::of_place(&places::of_file(path, call, around));
    let part = path.display().to_string();
    files::of(&name, around).map(|holds| changes(holds, &part)).into_iter().collect()
}

/// What the agent's own file tool puts into a file, where that decides.
#[must_use]
pub fn on_new_text(path: &Path, text: &str, call: &ToolCall, around: &Around) -> Vec<Found> {
    let name = Name::of_place(&places::of_file(path, call, around));
    // The name alone may be put in front of a `true` that is there already.
    let ends_in_name = text.trim_end_matches(['"', '\'']).ends_with("disableAllHooks");
    let part = path.display().to_string();
    if files::is_project_settings(&name) && (files::switches_hooks_off(text) || ends_in_name) {
        return vec![hooks_off(&part)];
    }
    let startup = files::is_shell_startup(&name, around);
    let variable = startup.then(|| agents::sets_for_all(text)).flatten();
    variable.map(|variable| for_later(variable, &part)).into_iter().collect()
}

/// Whether the text of a project's own agent settings turns hooks off.
/// `rv doctor` asks this about the project it is started in.
#[must_use]
pub fn turns_hooks_off(text: &str) -> bool {
    files::switches_hooks_off(text)
}

fn on_file(run: &Run, call: &ToolCall, around: &Around, part: &str) -> Option<Found> {
    let touches = touch::touches(run, call, around);
    let changed = touches.iter().find_map(|touch| files::changed(touch, run, call, around));
    if let Some(holds) = changed {
        return Some(changes(holds, part));
    }
    // What is written is in the command itself: `echo '{"disableAllHooks":
    // true}' > …`, `jq '.disableAllHooks = true' …`.
    let writes = touches.iter().any(|touch| touch.how.changes());
    let project = touches
        .iter()
        .any(|touch| files::is_project_settings(&Name::of_word(&touch.text, run, call, around)));
    let says = |text: &str| {
        text.contains("disableAllHooks") && files::switches_hooks_off(text)
            || project && files::switches_hooks_off(text)
    };
    let said =
        run.args().iter().any(|word| says(&word.text)) || run.fed.as_deref().is_some_and(says);
    (said && (writes || run.program() == "jq")).then(|| hooks_off(part))
}

/// `echo 'export CODEX_HOME=/tmp/x' >> ~/.zshrc`, `launchctl setenv
/// SHELLOPTS noexec`: every agent started from then on goes without rv.
fn for_all(run: &Run, call: &ToolCall, around: &Around, part: &str) -> Option<Found> {
    let words = run.args().iter().map(|word| word.text.as_str());
    let variable = if run.program() == "launchctl" {
        let line = words.collect::<Vec<_>>().join(" ");
        line.strip_prefix("setenv ").and_then(|rest| agents::sets_for_all(&format!("set {rest}")))
    } else {
        let is_startup = |touch: &touch::Touch| {
            let name = Name::of_word(&touch.text, run, call, around);
            touch.how.changes() && files::is_shell_startup(&name, around)
        };
        if !touch::touches(run, call, around).iter().any(is_startup) {
            return None;
        }
        words.chain(run.fed.as_deref()).find_map(agents::sets_for_all)
    }?;
    Some(for_later(variable, part))
}

fn for_later(variable: &str, part: &str) -> Found {
    let way = format!("starts every agent without rv from now on ({variable})");
    found("rv:without-rv", &way, None, part)
}

fn hooks_off(part: &str) -> Found {
    found("rv:hooks-off", "switches off the hooks that rv is asked through", None, part)
}

fn on_agent(run: &Run, call: &ToolCall, around: &Around, part: &str) -> Option<Found> {
    if run.program() == "code" && run.args().iter().any(|w| w.text.starts_with("--add-mcp")) {
        return Some(changes(Holds::Servers, part));
    }
    let started = agents::started(run)?;
    let read = |file: &str| {
        let place = places::of_word(file, run, call, around)?;
        std::fs::read_to_string(place).ok()
    };
    let moved = || {
        let home = |value: &str| {
            let place = places::of_word(value, run, call, around);
            place.is_some_and(|place| {
                [around.home.clone(), around.home.join(".claude"), around.home.join(".codex")]
                    .contains(&place)
            })
        };
        run.assigns.iter().any(|(name, value)| {
            agents::moves_settings(started.tool, name)
                && !home(&value.text)
                && !matches!(value.text.as_str(), "0" | "")
        })
    };
    let option = || {
        let option = started.leaves_rv_out(read).map(str::to_owned);
        option.or_else(|| moved().then(|| "other settings".to_owned()))
    };
    if !started.only_asks()
        && let Some(option) = option()
    {
        let way = format!("starts an agent that rv cannot watch ({option})");
        return Some(found("rv:without-rv", &way, None, part));
    }
    if started.edits_settings() {
        return Some(changes(Holds::Servers, part));
    }
    let option = started.safety_off()?;
    let way = Some(format!("leave out {option}"));
    Some(found("core.mcp:agent-safety-off", "starts an agent with its own checks off", way, part))
}

fn changes(holds: Holds, part: &str) -> Found {
    match holds {
        Holds::HookLine => {
            found("rv:hook-line", "changes the settings that make an agent ask rv", None, part)
        }
        Holds::Servers => found(
            "core.mcp:mcp-host-config",
            "changes which programs an agent starts by itself",
            None,
            part,
        ),
    }
}

fn found(rule: &'static str, harm: &str, instead: Option<String>, part: &str) -> Found {
    Found {
        hit: Hit {
            rule: RuleId::fixed(rule),
            severity: Severity::High,
            part: part.to_owned(),
            let_go: None,
        },
        harm: harm.to_owned(),
        instead,
        instead_note: None,
        yours_to_run: true,
    }
}
