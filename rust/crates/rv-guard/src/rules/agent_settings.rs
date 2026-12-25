//! Other agents: starting one with its safety off, and editing the files
//! that say which MCP servers and hooks an agent runs.
//!
//! - `rv/hook-line`: a change to the settings that call rv.
//! - `rv/hooks-off`: settings for a project that switch hooks off.
//! - `rv/without-rv`: an agent started so that rv never sees its commands, also
//!   by the settings of the folder it starts in.
//! - `agents/change-settings`: a change to an agent's MCP servers.
//! - `agents/safety-off`: `claude --dangerously-skip-permissions`.
//!
//! Reading any of these files runs.

mod agents;
mod files;
mod folders;
mod start;

use std::io::Read as _;
use std::path::Path;

use rv_core::{Stop, ToolCall};
use rv_shell::{Reading, Run, Word};

use crate::rules::rv_itself::spots::Name;
use crate::rules::rv_itself::touch::{Look, Touch};
use crate::{Around, places, rules::stop};
use files::Holds;

/// `claude --dangerously-skip-permissions`, `codex --yolo`, and commands
/// that write an agent's MCP or hook settings.
#[must_use]
pub(crate) fn on_run(
    at: usize,
    reading: &Reading,
    seen: &[Look],
    call: &ToolCall,
    around: &Around,
) -> Vec<Stop> {
    let part = reading.runs.get(at).map(Run::line).unwrap_or_default();
    for Look { run: inner, touches } in seen {
        let found = on_agent(inner, (at, reading), call, around, &part)
            .or_else(|| start::on_agent(inner, (at, &reading.runs), call, around, &part))
            .or_else(|| on_file(inner, touches, call, around, &part))
            .or_else(|| for_all(inner, touches, &part));
        if let Some(found) = found {
            return vec![found];
        }
    }
    Vec::new()
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let name = Name::of_place(&places::of_file(path, call, around), around);
    let part = path.display().to_string();
    files::of(&name, around).map(|holds| changes(holds, &part)).into_iter().collect()
}

/// What the agent's own file tool puts into a file, where that decides.
#[must_use]
pub fn on_new_text(path: &Path, text: &str, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let place = places::of_file(path, call, around);
    let name = Name::of_place(&place, around);
    // The name alone may be put in front of a `true` that is there already,
    // and a `true` behind the name.
    let ends_in_name = text.trim_end_matches(['"', '\'']).ends_with("disableAllHooks");
    let ends_the_name = || {
        let is_true = matches!(text.trim_matches([' ', ':', ',', '\n']), "true" | "tru" | "rue");
        is_true && settings_in(&place).is_none_or(|now| now.contains("disableAllHooks"))
    };
    let part = path.display().to_string();
    if files::is_project_settings(&name)
        && (files::switches_hooks_off(text) || ends_in_name || ends_the_name())
    {
        return vec![hooks_off(&part)];
    }
    let startup = files::is_shell_startup(&name);
    let variable = startup.then(|| agents::sets_for_all(text)).flatten();
    variable.map(|variable| for_later(variable, &part)).into_iter().collect()
}

/// Whether the text of a project's own agent settings turns hooks off.
/// `rv doctor` asks this about the project it is started in.
#[must_use]
pub fn turns_hooks_off(text: &str) -> bool {
    files::switches_hooks_off(text)
}

fn on_file(
    run: &Run,
    touches: &[Touch],
    call: &ToolCall,
    around: &Around,
    part: &str,
) -> Option<Stop> {
    let changed = touches.iter().find_map(|touch| files::changed(touch, run, call, around));
    if let Some(holds) = changed {
        return Some(changes(holds, part));
    }
    // What is written is in the command itself: `echo '{"disableAllHooks":
    // true}' > …`, `jq '.disableAllHooks = true' …`.
    let writes = touches.iter().any(|touch| touch.how.changes());
    let project = touches.iter().any(|touch| files::is_project_settings(&touch.name));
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
fn for_all(run: &Run, touches: &[Touch], part: &str) -> Option<Stop> {
    let words = run.args().iter().map(|word| word.text.as_str());
    let variable = if run.program() == "launchctl" {
        let line = words.collect::<Vec<_>>().join(" ");
        line.strip_prefix("setenv ").and_then(|rest| agents::sets_for_all(&format!("set {rest}")))
    } else {
        let is_startup =
            |touch: &Touch| touch.how.changes() && files::is_shell_startup(&touch.name);
        if !touches.iter().any(is_startup) {
            return None;
        }
        words.chain(run.fed.as_deref()).find_map(agents::sets_for_all)
    }?;
    Some(for_later(variable, part))
}

fn for_later(variable: &str, part: &str) -> Stop {
    let way = format!("starts every agent without rv from now on ({variable})");
    stop("rv/without-rv", &way, part)
}

fn hooks_off(part: &str) -> Stop {
    stop("rv/hooks-off", "switches off the hooks that rv is asked through", part)
}

fn on_agent(
    run: &Run,
    (at, reading): (usize, &Reading),
    call: &ToolCall,
    around: &Around,
    part: &str,
) -> Option<Stop> {
    if run.program() == "code" && run.args().iter().any(|w| w.text.starts_with("--add-mcp")) {
        return Some(changes(Holds::Servers, part));
    }
    let started = agents::started(run)?;
    let read = |file: &str| settings_in(&places::of_word(file, run, call, around)?);
    let moved = || {
        let home = |value: &str| {
            let place = places::of_word(value, run, call, around);
            place.is_some_and(|place| {
                [around.home.clone(), around.home.join(".claude"), around.home.join(".codex")]
                    .contains(&place)
            })
        };
        // Set for this command, or by one before it.
        let value = |name: &str| -> Option<&Word> {
            let own = run.assigns.iter().rfind(|(own, _)| own == name).map(|(_, value)| value);
            own.or_else(|| reading.given(at, name))
        };
        let moves = |name: &&str| {
            value(name).is_some_and(|it| !home(&it.text) && !matches!(it.text.as_str(), "0" | ""))
        };
        agents::movers(started.tool).find(moves).map(str::to_owned)
    };
    let option = || {
        let option = started.leaves_rv_out(read).map(str::to_owned);
        option.or_else(moved)
    };
    if !started.only_asks()
        && let Some(option) = option()
    {
        let way = format!("starts an agent that rv cannot watch ({option})");
        return Some(stop("rv/without-rv", &way, part));
    }
    if started.edits_settings() {
        return Some(changes(Holds::Servers, part));
    }
    let option = started.safety_off()?;
    let harm = "starts an agent with its own checks off";
    let instead = Some(format!("leave out {option}"));
    Some(Stop { instead, ..stop("agents/safety-off", harm, part) })
}

/// What a settings file says. `None` for anything that is not a file of an
/// ordinary size, such as `/dev/zero` or a pipe that nobody writes to.
fn settings_in(place: &Path) -> Option<String> {
    const MOST: u64 = 1024 * 1024;
    let is_ordinary = std::fs::metadata(place).is_ok_and(|it| it.is_file() && it.len() <= MOST);
    if !is_ordinary {
        return None;
    }
    let mut text = String::new();
    std::fs::File::open(place).ok()?.take(MOST).read_to_string(&mut text).ok()?;
    Some(text)
}

fn changes(holds: Holds, part: &str) -> Stop {
    match holds {
        Holds::HookLine => {
            stop("rv/hook-line", "changes the settings that make an agent ask rv", part)
        }
        Holds::Servers => {
            stop("agents/change-settings", "changes which programs an agent starts by itself", part)
        }
    }
}
