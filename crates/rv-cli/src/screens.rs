//! What each command does and shows. One file per screen.

mod analytics;
pub(crate) mod boxed;
mod browser;
mod doctor;
mod home;
mod keys;
mod log;
mod mcp;
mod off;
mod protect;
mod run;
mod setup;
mod test;
mod undo;
mod upgrade;

use std::process::ExitCode;

use rv_core::{Host, Paths, Result};

use crate::args::{Command, Inner};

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
    match command {
        None => home::show(paths),
        Some(Command::Claude(agent)) => boxed::show(Host::Claude, &agent.arguments, paths),
        Some(Command::Codex(agent)) => boxed::show(Host::Codex, &agent.arguments, paths),
        Some(Command::Opencode(agent)) => boxed::show(Host::Opencode, &agent.arguments, paths),
        Some(Command::Pi(agent)) => boxed::show(Host::Pi, &agent.arguments, paths),
        Some(Command::Agy(agent)) => boxed::show(Host::Antigravity, &agent.arguments, paths),
        Some(Command::Undo { id, list }) => undo::show(id.as_deref(), list, paths),
        Some(Command::Why { id }) => log::why(id.as_deref(), paths),
        Some(Command::Keys { action }) => keys::show(action, paths),
        Some(Command::Mcp { action }) => mcp::show(action, paths),
        Some(Command::Browser { action }) => browser::show(action, paths),
        Some(Command::Setup { installed }) => setup::show(installed, paths),
        Some(Command::Doctor) => doctor::show(paths),
        Some(Command::Protect { packs, off }) => protect::show(&packs, off, paths),
        Some(Command::Log { n, all, stopped, json }) => {
            log::show(log::Wanted { most: n, stopped, all, json }, paths)
        }
        Some(Command::Test { command, json }) => Ok(test::show(&command, json, Some(paths))),
        Some(Command::Run { program }) => run::show(&program, paths),
        Some(Command::Analytics { turn }) => analytics::show(turn, paths),
        Some(Command::Upgrade { undo, list, inner: None }) => upgrade::show(undo, list, paths),
        Some(Command::Upgrade { inner: Some(inner), .. }) => upgrade::inner(&inner, paths),
        Some(Command::Uninstall) => setup::uninstall(paths),
    }
}
