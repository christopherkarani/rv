//! `rv doctor`. Lane B.

use std::path::PathBuf;
use std::process::ExitCode;

use rv_box::Readiness;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Host, Paths, Result};
use rv_guard::rules::agent_settings::turns_hooks_off;
use rv_hooks::wiring::{self, Wired};

use super::setup::{Mark, name, plainly, row, short};
use crate::look;

/// What was found.
#[derive(Default)]
struct Found {
    failed: bool,
    /// `rv setup` can repair it.
    setup_helps: bool,
}

impl Found {
    fn say(&mut self, mark: Mark, label: &str, text: &str) {
        self.failed |= mark == Mark::Failed;
        row(mark, label, text);
    }
}

/// Each agent's hook, a real call through it, the log folder, the key store
/// and whether boxes can run, with the one command that fixes each problem.
pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    look::header("doctor");
    let mut found = Found::default();
    let mut any = false;
    for host in Host::ALL {
        any |= agent(host, paths, &mut found);
    }
    if !any {
        found.say(Mark::Off, "No agents", "on this computer");
    }
    hooks_turned_off_here(paths, &mut found);
    settings_elsewhere(paths, &mut found);
    command(paths, &mut found);
    packs(paths, &mut found);
    log(paths, &mut found);
    keys(paths, &mut found);
    if let Some((is_well, text)) = super::mcp::check(paths) {
        found.say(if is_well { Mark::Done } else { Mark::Look }, "Servers", &text);
    }
    match rv_box::readiness(paths) {
        Readiness::Ready { computer, .. } => {
            found.say(Mark::Done, "Boxes", &format!("{computer} · ready"));
        }
        Readiness::No(why) => found.say(Mark::Look, "Boxes", &why),
    }
    if found.setup_helps {
        look::next("Repair the agents:", &format!("{COMMAND_NAME} setup"));
    } else if !found.failed {
        look::next("See what agents did:", &format!("{COMMAND_NAME} log"));
    }
    Ok(if found.failed { ExitCode::FAILURE } else { ExitCode::SUCCESS })
}

/// One agent. `false` when it is not on this computer.
fn agent(host: Host, paths: &Paths, found: &mut Found) -> bool {
    let label = name(host);
    let wired = match wiring::check(host, paths) {
        Ok(wired) => wired,
        Err(error) => {
            found.say(Mark::Failed, label, &plainly(&error, paths));
            return true;
        }
    };
    let (mark, text) = match wired {
        Wired::NoAgent => return false,
        Wired::No => {
            found.setup_helps = true;
            (Mark::Failed, "does not ask rv".to_owned())
        }
        Wired::Broken(why) => {
            found.setup_helps |= !why.starts_with("its settings");
            (Mark::Failed, why)
        }
        Wired::Yes | Wired::Waiting(_) => match (wiring::prove(host, paths), wired) {
            (Err(why), _) => {
                found.setup_helps = true;
                (Mark::Failed, why)
            }
            (Ok(_), Wired::Waiting(what)) => (Mark::Look, what),
            (Ok(took), _) => (Mark::Done, format!("asks rv, which answers in {took:.0?}")),
        },
    };
    found.say(mark, label, &text);
    true
}

/// A project can turn hooks off for Claude in its own settings, and those
/// come with a clone.
fn hooks_turned_off_here(paths: &Paths, found: &mut Found) {
    let here = std::env::current_dir().unwrap_or_default();
    for folder in here.ancestors().take_while(|folder| *folder != paths.home()) {
        for file in ["settings.json", "settings.local.json"] {
            let file = folder.join(".claude").join(file);
            if std::fs::read_to_string(&file).is_ok_and(|text| turns_hooks_off(&text)) {
                let text = format!("{} keeps Claude from asking rv here", short(&file, paths));
                found.say(Mark::Failed, "This project", &text);
            }
        }
    }
}

/// Variables that make an agent read its settings from another folder than
/// the one `rv setup` writes to.
fn settings_elsewhere(paths: &Paths, found: &mut Found) {
    for (variable, host, usual) in [
        ("CLAUDE_CONFIG_DIR", Host::Claude, ".claude"),
        ("CODEX_HOME", Host::Codex, ".codex"),
        ("OPENCODE_CONFIG_DIR", Host::Opencode, ".config/opencode"),
        ("PI_CODING_AGENT_DIR", Host::Pi, ".pi/agent"),
        ("HERMES_HOME", Host::Hermes, ".hermes"),
        ("OPENCLAW_STATE_DIR", Host::Openclaw, ".openclaw"),
    ] {
        let Some(folder) = std::env::var_os(variable).map(PathBuf::from) else { continue };
        if folder.as_os_str().is_empty() || folder == paths.home().join(usual) {
            continue;
        }
        let text = format!("{variable} is set, and rv does not wire the folder it names");
        found.say(Mark::Look, name(host), &text);
    }
}

/// Whether the command can be typed.
fn command(paths: &Paths, found: &mut Found) {
    let on_path = std::env::var_os("PATH").is_some_and(|path| {
        std::env::split_paths(&path).any(|folder| {
            let program = std::fs::canonicalize(folder.join(COMMAND_NAME));
            program.is_ok_and(|program| Some(program) == paths.binary().canonicalize().ok())
        })
    });
    if !on_path {
        let text = format!("{COMMAND_NAME} is not on your PATH");
        found.say(Mark::Look, "Command", &text);
    }
}

fn packs(paths: &Paths, found: &mut Found) {
    match Config::load(&paths.config()) {
        Ok(config) => {
            let is_on = |pack: &&rv_packs::Pack| config.packs.contains(pack.id);
            let on: Vec<&str> = rv_packs::PACKS.iter().filter(is_on).map(|pack| pack.id).collect();
            if !on.is_empty() {
                found.say(Mark::On, "Also stops", &on.join(", "));
            }
        }
        Err(_) => {
            let text = format!(
                "{} is damaged, so the packs you turned on are off. Turn them on again: \
                 {COMMAND_NAME} protect NAME",
                short(&paths.config(), paths)
            );
            found.say(Mark::Failed, "Rule packs", &text);
        }
    }
}

/// Which keys rv keeps. Not whether they open: that may ask the person.
fn keys(paths: &Paths, found: &mut Found) {
    match rv_keys::index::load(&paths.keys()) {
        Ok(kept) if kept.is_empty() => found.say(Mark::Off, "Keys", "none kept"),
        Ok(kept) => {
            let keys = look::count(kept.len(), "key", "keys");
            found.say(Mark::Done, "Keys", &format!("{keys} kept"));
        }
        Err(error) => found.say(Mark::Failed, "Keys", &plainly(&error, paths)),
    }
}

/// Whether a line can be added to this month's file, or a file to the folder.
fn log(paths: &Paths, found: &mut Found) {
    let folder = paths.log();
    let newest = std::fs::read_dir(&folder)
        .ok()
        .and_then(|all| all.filter_map(|entry| Some(entry.ok()?.path())).max());
    let trial = folder.join(format!(".doctor-{}", std::process::id()));
    let opened = std::fs::create_dir_all(&folder)
        .and_then(|()| std::fs::write(&trial, ""))
        .and_then(|()| std::fs::remove_file(&trial))
        .and_then(|()| match &newest {
            Some(file) => std::fs::OpenOptions::new().append(true).open(file).map(|_| ()),
            None => Ok(()),
        });
    match opened {
        Ok(()) => found.say(Mark::Done, "Log", &short(&folder, paths)),
        Err(error) => {
            let text = format!("{} can't be written: {error}", short(&folder, paths));
            found.say(Mark::Failed, "Log", &text);
        }
    }
}
