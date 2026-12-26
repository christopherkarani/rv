//! The box's download, started by setup and left running, so that the first
//! `rv claude` does not begin with a wait.
//!
//! It takes the same turn as a box start does. A box that starts meanwhile
//! waits for it and shows how far it is.

use std::process::{Command, Stdio};

use rv_box::engine::Engine;
use rv_box::{IMAGE_SIZE, Readiness, fetch, readiness, run};
use rv_core::Paths;

/// How much there is to get, when a box could start here and something of it
/// is missing.
pub(super) fn wanted(paths: &Paths) -> Option<u64> {
    let Readiness::Ready { has_engine, .. } = readiness(paths) else { return None };
    let has_image = Engine::installed(paths).has_image();
    (!has_engine || !has_image).then_some(if has_image { 0 } else { IMAGE_SIZE })
}

/// Whether a box could start here and has all it needs.
pub(super) fn is_ready(paths: &Paths) -> bool {
    matches!(readiness(paths), Readiness::Ready { has_engine: true, .. })
        && Engine::installed(paths).has_image()
}

/// Starts the download in a process of its own, which outlives setup and the
/// script that ran it. Whether it started.
pub(super) fn start() -> bool {
    let Ok(rv) = std::env::current_exe() else { return false };
    let mut command = Command::new(rv);
    command.args(["setup", "--get-box"]);
    command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    // Its own group: the terminal's Ctrl-C and hang-up are not for it.
    std::os::unix::process::CommandExt::process_group(&mut command, 0);
    command.spawn().is_ok()
}

/// The download itself. Another rv that has the turn gets it already.
pub(super) fn get(paths: &Paths) {
    let Ok(Some(_turn)) = run::try_turn(paths, "engine") else { return };
    if !matches!(readiness(paths), Readiness::Ready { has_engine: true, .. })
        && !matches!(fetch::fetch(paths, &mut |_, _| true), Ok(true))
    {
        return;
    }
    let engine = Engine::installed(paths);
    if !engine.has_image() {
        let _ = engine.pull(&mut |_, _| true);
    }
}
