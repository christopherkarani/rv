//! What each command does and shows. One file per screen.

mod analytics;
pub(crate) mod boxed;
mod boxes;
mod browser;
mod clipboard;
mod doctor;
mod held;
mod home;
mod keys;
mod log;
mod mcp;
mod off;
mod protect;
mod run;
mod setup;
mod term;
mod test;
mod undo;
mod upgrade;

use std::process::ExitCode;

use rv_box::terminal::Quiet;
use rv_core::{Host, Paths, Result};

use crate::args::{App, Boxes, Command, Inner};

pub(crate) fn show(command: Option<Command>) -> Result<ExitCode> {
    // `rv test` answers from any folder, also a build folder.
    if let Some(Command::Test { command, json }) = command {
        return Ok(test::show(&command, json, Paths::installed().ok().as_ref()));
    }
    // So does a new rv that is not in its place yet.
    if let Some(Command::Upgrade { inner: Some(Inner::Rehearse { root }), .. }) = &command {
        return upgrade::rehearse(root);
    }
    let paths = &Paths::installed()?;
    let _quiet =
        command.as_ref().filter(|command| works_here(command)).and_then(|_| Quiet::begin());
    match command {
        None => home::show(paths),
        Some(Command::Claude(agent)) => boxed::show(Host::Claude, &agent.arguments, paths),
        Some(Command::Codex(agent)) => boxed::show(Host::Codex, &agent.arguments, paths),
        Some(Command::Opencode(agent)) => boxed::show(Host::Opencode, &agent.arguments, paths),
        Some(Command::Pi(agent)) => boxed::show(Host::Pi, &agent.arguments, paths),
        Some(Command::Agy(agent)) => boxed::show(Host::Antigravity, &agent.arguments, paths),
        Some(Command::Undo { id, list, json }) => undo::show(id.as_deref(), list, json, paths),
        Some(Command::Why { id, json }) => log::why(id.as_deref(), json, paths),
        Some(Command::Keys { action, json }) => keys::show(action, json, paths),
        Some(Command::Mcp { action, json }) => mcp::show(action, json, paths),
        Some(Command::Browser { action }) => browser::show(action, paths),
        Some(Command::Setup { get_box: true, .. }) => setup::get_box(paths),
        Some(Command::Setup { installed, yes, .. }) => setup::show(installed, yes, paths),
        Some(Command::Doctor { json }) => doctor::show(json, paths),
        Some(Command::Protect { packs, off }) => protect::show(&packs, off, paths),
        Some(Command::Log { n, all, stopped, json }) => {
            log::show(log::Wanted { most: n, stopped, all, json }, paths)
        }
        Some(Command::Term) => term::show(paths),
        Some(Command::App { action: App::Feed }) => term::feed(paths),
        Some(Command::App { action: App::Browser }) => browser::for_app(paths),
        Some(Command::Held { json }) => held::show(json, paths),
        Some(
            Command::Boxes { action: None, json }
            | Command::Boxes { action: Some(Boxes::List { json }), .. },
        ) => boxes::show(None, json, paths),
        Some(Command::Boxes { action: Some(Boxes::Close { folder, all }), .. }) => {
            boxes::show(Some((folder, all)), false, paths)
        }
        Some(Command::Test { command, json }) => Ok(test::show(&command, json, Some(paths))),
        Some(Command::Run { program }) => run::show(&program, paths),
        Some(Command::Analytics { turn }) => analytics::show(turn, paths),
        Some(Command::Upgrade { undo, list, inner: None }) => upgrade::show(undo, list, paths),
        Some(Command::Upgrade { inner: Some(inner), .. }) => upgrade::inner(&inner, paths),
        Some(Command::Uninstall) => setup::uninstall(paths),
    }
}

/// Whether rv itself works in the terminal, with rows that move and questions,
/// and gives it to no other program.
const fn works_here(command: &Command) -> bool {
    matches!(
        command,
        Command::Undo { .. }
            | Command::Keys { .. }
            | Command::Mcp { .. }
            | Command::Browser { .. }
            | Command::Setup { get_box: false, .. }
            | Command::Doctor { .. }
            | Command::Upgrade { inner: None, .. }
            | Command::Uninstall
            | Command::Boxes { .. }
    )
}
