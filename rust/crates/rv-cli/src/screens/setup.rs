//! `rv setup` and `rv uninstall`. Lane B.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use anstream::println;
use anstyle::{AnsiColor, Style};
use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Host, Paths, Result};
use rv_hooks::wiring::{self, Wired};

use crate::{look, person};

/// The mark in front of a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Mark {
    /// ✓ It works.
    Done,
    /// ◐ The person has something to do.
    Look,
    /// ✕ It does not work.
    Failed,
    /// ○ Not there, or not looked at.
    Off,
    /// ● On.
    On,
}

/// `✓ Claude        asks rv first`
pub(super) fn row(mark: Mark, label: &str, text: &str) {
    let (sign, colour) = match mark {
        Mark::Done => ("✓", AnsiColor::Green.on_default()),
        Mark::Look => ("◐", AnsiColor::Yellow.on_default()),
        Mark::Failed => ("✕", AnsiColor::Red.on_default()),
        Mark::Off => ("○", look::GREY),
        Mark::On => ("●", AnsiColor::Green.on_default()),
    };
    let (bold, grey) = (look::BOLD, look::GREY);
    let name = if mark == Mark::Off { Style::new() } else { bold };
    println!("{colour}{sign}{colour:#} {name}{label:<13}{name:#} {grey}{text}{grey:#}");
}

/// What people call the agent.
pub(super) const fn name(host: Host) -> &'static str {
    match host {
        Host::Claude => "Claude",
        Host::Codex => "Codex",
        Host::Cursor => "Cursor",
        Host::Grok => "Grok",
        Host::Opencode => "OpenCode",
        Host::Pi => "Pi",
        Host::Hermes => "Hermes",
        Host::Openclaw => "OpenClaw",
        Host::Antigravity => "Antigravity",
        Host::Muse => "Muse",
    }
}

/// A path the way a person writes it.
pub(super) fn short(path: &Path, paths: &Paths) -> String {
    match path.strip_prefix(paths.home()) {
        Ok(rest) => format!("~/{}", rest.display()),
        Err(_) => path.display().to_string(),
    }
}

/// An error without the home folder in it.
pub(super) fn plainly(error: &Error, paths: &Paths) -> String {
    let home = format!("{}/", paths.home().display());
    error.to_string().replace(&home, "~/")
}

/// Finds the agents on this computer and puts rv's hook into each.
pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    look::header("setup");
    let mut failed = false;
    let mut found = false;
    for host in Host::ALL {
        let (mark, text) = match set_up(host, paths) {
            Ok(None) => continue,
            Ok(Some(row)) => row,
            Err(why) => (Mark::Failed, why),
        };
        found = true;
        failed |= mark == Mark::Failed;
        row(mark, name(host), &text);
    }
    if !found {
        row(Mark::Off, "No agents", "found on this computer");
        look::next("Install one, such as Claude Code, then run", &format!("{COMMAND_NAME} setup"));
        return Ok(ExitCode::SUCCESS);
    }
    if let Some((is_well, text)) = super::mcp::put_back(paths) {
        failed |= !is_well;
        row(if is_well { Mark::Done } else { Mark::Failed }, "Servers", &text);
    }
    if failed {
        look::next("See what is wrong:", &format!("{COMMAND_NAME} doctor"));
        return Ok(ExitCode::FAILURE);
    }
    println!();
    look::detail("Restart the agents that are open now. They ask rv from their next start on.");
    look::next("Check it at any time:", &format!("{COMMAND_NAME} doctor"));
    Ok(ExitCode::SUCCESS)
}

/// Wires one agent and asks its hook. `None` when the agent is not here.
fn set_up(host: Host, paths: &Paths) -> Result<Option<(Mark, String)>, String> {
    let plain = |error: Error| plainly(&error, paths);
    let before = wiring::check(host, paths);
    if matches!(before, Ok(Wired::NoAgent)) {
        return Ok(None);
    }
    wiring::install(host, paths).map_err(plain)?;
    let now = wiring::check(host, paths).map_err(plain)?;
    if let Wired::Broken(why) = now {
        return Err(why);
    }
    wiring::prove(host, paths)?;
    Ok(Some(match now {
        Wired::Waiting(what) => (Mark::Look, what),
        _ if matches!(before, Ok(Wired::Yes)) => {
            (Mark::Done, "asks rv first, as before".to_owned())
        }
        _ => (Mark::Done, "asks rv first".to_owned()),
    }))
}

/// Takes the hooks out, then rv's folder, after asking about kept copies.
///
/// The hooks go first. A hook that calls an rv that is gone stops every
/// command of its agent, so when one cannot be taken out, rv stays.
pub(super) fn uninstall(paths: &Paths) -> Result<ExitCode> {
    if rv_box::run::has_work(paths)? {
        return Err(Error::NotHere(
            "A box still runs, or its work has not come home yet. End it, or start the agent \
             once more, and then uninstall."
                .to_owned(),
        ));
    }
    let question = "Take rv off this computer? Agents then run commands without asking it.";
    if !person::agrees(question)? {
        println!("\nNothing was changed.");
        return Ok(ExitCode::SUCCESS);
    }
    let copies = count(&paths.undo());
    let keep_copies = copies > 0
        && !person::agrees(&format!(
            "Also delete the {} for {COMMAND_NAME} undo?",
            many(copies, "kept copy")
        ))?;
    println!();
    take_off(paths, keep_copies, &rv_mcp::Vault::new(paths))
}

/// What `rv uninstall` does once the person has answered.
fn take_off(paths: &Paths, keep_copies: bool, vault: &rv_mcp::Vault) -> Result<ExitCode> {
    look::header("uninstall");
    let mut failed = false;
    // An app that starts an rv that is gone only misses its servers, but they
    // are in rv's folder, and so is what it takes to give them back.
    let gave_back = super::mcp::give_back(paths, vault)?;
    for app in gave_back.already {
        row(Mark::Done, app.name(), "starts its servers itself again");
    }
    for (app, why) in gave_back.failed {
        failed = true;
        row(Mark::Failed, app.name(), &why);
    }
    for host in Host::ALL {
        let was = wiring::check(host, paths);
        let result = wiring::remove(host, paths);
        match (was, result) {
            (_, Err(error)) => {
                failed = true;
                row(Mark::Failed, name(host), &plainly(&error, paths));
            }
            (Ok(Wired::NoAgent | Wired::No), Ok(())) => {}
            (_, Ok(())) => row(Mark::Done, name(host), "no longer asks rv"),
        }
    }
    if failed {
        println!();
        look::detail(
            "rv itself stays, because a hook that calls a missing rv stops every command.",
        );
        look::next("Repair those settings, then run", &format!("{COMMAND_NAME} uninstall"));
        return Ok(ExitCode::FAILURE);
    }
    let has_keys = paths.keys().join("index.json").exists();
    let held = rv_box::run::held(paths);
    let has_held = held.exists();
    let kept = [(keep_copies, paths.undo()), (has_keys, paths.keys()), (has_held, held.clone())];
    let kept: Vec<PathBuf> =
        kept.into_iter().filter_map(|(keep, folder)| keep.then_some(folder)).collect();
    take_away(paths, &kept)?;
    row(Mark::Done, "rv", "is off this computer");
    if keep_copies {
        row(Mark::Off, "Kept copies", &format!("stay in {}", short(&paths.undo(), paths)));
    }
    if has_held {
        row(Mark::Off, "Held files", &format!("from boxes stay in {}", short(&held, paths)));
    }
    if has_keys {
        // The values are in the keychain, and only rv knows under which names.
        row(
            Mark::Off,
            "Keys",
            &format!("stay in {} and the keychain", short(&paths.keys(), paths)),
        );
    }
    println!();
    look::detail("Restart the agents that are open now, or they will miss rv.");
    Ok(ExitCode::SUCCESS)
}

/// Deletes rv's folder but for what is kept, and the command's name on the
/// path when it leads here.
fn take_away(paths: &Paths, kept: &[PathBuf]) -> Result<()> {
    let link = paths.home().join(".local/bin").join(COMMAND_NAME);
    if std::fs::read_link(&link).is_ok_and(|to| to.starts_with(paths.root())) {
        std::fs::remove_file(&link).map_err(Error::file("Deleting", &link))?;
    }
    let root = paths.root();
    let entries = std::fs::read_dir(root).map_err(Error::file("Reading", root))?;
    for entry in entries {
        let at = entry.map_err(Error::file("Reading", root))?.path();
        if kept.contains(&at) {
            continue;
        }
        let is_folder = std::fs::symlink_metadata(&at).is_ok_and(|what| what.is_dir());
        let gone = if is_folder { std::fs::remove_dir_all(&at) } else { std::fs::remove_file(&at) };
        gone.map_err(Error::file("Deleting", &at))?;
    }
    if kept.is_empty() {
        std::fs::remove_dir(root).map_err(Error::file("Deleting", root))?;
    }
    Ok(())
}

/// How many things are in a folder.
fn count(folder: &Path) -> usize {
    std::fs::read_dir(folder).map_or(0, Iterator::count)
}

/// `1 kept copy`, `3 kept copies`.
fn many(count: usize, one: &str) -> String {
    match (count, one.strip_suffix('y')) {
        (1, _) => format!("1 {one}"),
        (_, Some(start)) => format!("{count} {start}ies"),
        (_, None) => format!("{count} {one}s"),
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use std::fs;

    use super::*;

    /// A home folder with an rv that answers, and agents that ask it.
    fn wired() -> (tempfile::TempDir, Paths) {
        let home = tempfile::tempdir().unwrap();
        let at = |file: &str| home.path().join(file);
        fs::create_dir_all(at(".rv2/bin")).unwrap();
        fs::write(at(".rv2/bin/rv"), "").unwrap();
        fs::create_dir_all(at(".local/bin")).unwrap();
        std::os::unix::fs::symlink(at(".rv2/bin/rv"), at(".local/bin/rv2")).unwrap();
        fs::create_dir_all(at(".claude")).unwrap();
        fs::write(at(".claude/settings.json"), "{\"model\": \"x\"}").unwrap();
        fs::create_dir_all(at(".pi")).unwrap();
        fs::create_dir_all(at(".rv2/undo/one")).unwrap();
        let paths = Paths::at(at(".rv2"), home.path());
        wiring::install(Host::Claude, &paths).unwrap();
        wiring::install(Host::Pi, &paths).unwrap();
        (home, paths)
    }

    #[test]
    fn rv_goes_and_the_agents_stay() {
        let (home, paths) = wired();
        take_off(&paths, false, &rv_mcp::Vault::quiet(&paths)).unwrap();
        assert!(!paths.root().exists());
        assert!(!home.path().join(".local/bin/rv2").is_symlink());
        assert!(!home.path().join(".pi/agent").exists());
        let settings = fs::read_to_string(home.path().join(".claude/settings.json")).unwrap();
        assert_eq!(settings, "{\"model\": \"x\"}");
    }

    #[test]
    fn kept_copies_stay_when_asked() {
        let (_home, paths) = wired();
        take_off(&paths, true, &rv_mcp::Vault::quiet(&paths)).unwrap();
        assert!(paths.undo().join("one").exists());
        assert!(!paths.binary().exists());
    }

    /// Without rv, a hook that is left behind stops every command.
    #[test]
    fn rv_stays_when_a_hook_stays() {
        let (home, paths) = wired();
        let settings = home.path().join(".claude/settings.json");
        let broken = fs::read_to_string(&settings).unwrap() + "}";
        fs::write(&settings, &broken).unwrap();
        take_off(&paths, false, &rv_mcp::Vault::quiet(&paths)).unwrap();
        assert!(paths.binary().exists());
        assert_eq!(fs::read_to_string(&settings).unwrap(), broken);
    }

    #[test]
    fn counts_read_well() {
        assert_eq!(many(1, "kept copy"), "1 kept copy");
        assert_eq!(many(3, "kept copy"), "3 kept copies");
    }
}
