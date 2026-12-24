//! What each command does and shows. One file per screen, so that lanes do
//! not edit each other's (LANES.md).

mod boxed;
mod doctor;
mod home;
mod keys;
mod log;
mod protect;
mod run;
mod setup;
mod test;
mod undo;

use std::process::ExitCode;

use rv_core::{Error, Host, Paths, Result};

use crate::args::Command;

pub(crate) fn show(command: Option<Command>) -> Result<ExitCode> {
    // `rv test` answers from any folder, also a build folder.
    if let Some(Command::Test { command, json }) = command {
        return Ok(test::show(&command, json, Paths::installed().ok().as_ref()));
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
        Some(Command::Setup) => setup::show(paths),
        Some(Command::Doctor) => doctor::show(paths),
        Some(Command::Protect { packs, off }) => protect::show(&packs, off, paths),
        Some(Command::Log { n, stopped, json }) => log::show(n, stopped, json, paths),
        Some(Command::Test { command, json }) => Ok(test::show(&command, json, Some(paths))),
        Some(Command::Run { program }) => run::show(&program, paths),
        Some(Command::Uninstall) => setup::uninstall(paths),
    }
}

/// What a screen says until its lane has written it.
fn not_built() -> Result<ExitCode> {
    Err(Error::NotHere("This part of the new rv is not built yet.".to_owned()))
}
