//! `rv protect`. Lane B.

use std::process::ExitCode;

use anstream::println;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Error, Paths, Result};
use rv_packs::{PACKS, Pack, called};

use super::setup::{Mark, row};
use crate::{look, person};

/// Turns rule packs on or off. Those that are always on stay on.
pub(super) fn show(names: &[String], off: bool, paths: &Paths) -> Result<ExitCode> {
    if names.is_empty() {
        if off {
            return Err(Error::Usage {
                what: "Say which pack to turn off.".to_owned(),
                try_this: Some("rv2 protect --off terraform"),
            });
        }
        return list(paths);
    }
    let mut chosen: Vec<&Pack> = Vec::new();
    for name in names {
        let pack = called(name).ok_or_else(|| Error::NotFound {
            what: format!("No rule pack called {name}."),
            try_this: Some("rv2 protect"),
        })?;
        if !chosen.iter().any(|other| other.id == pack.id) {
            chosen.push(pack);
        }
    }
    // A damaged file has no packs in it that count, so a new one loses none.
    let mut config = match Config::load(&paths.config()) {
        Ok(config) => config,
        Err(Error::Damaged { .. }) => Config::default(),
        Err(other) => return Err(other),
    };
    if off { turn_off(&chosen, &mut config, paths) } else { turn_on(&chosen, &mut config, paths) }
}

fn turn_on(chosen: &[&Pack], config: &mut Config, paths: &Paths) -> Result<ExitCode> {
    let new: Vec<&&Pack> =
        chosen.iter().filter(|pack| !pack.always_on && !config.packs.contains(pack.id)).collect();
    config.packs.extend(new.iter().map(|pack| pack.id.to_owned()));
    if !new.is_empty() {
        config.save(&paths.config())?;
    }
    look::header("protect");
    for pack in chosen {
        let was = !new.iter().any(|new| new.id == pack.id);
        let text = if was { "was on already" } else { "is on, from the next command" };
        row(Mark::On, pack.title, text);
    }
    look::next("Try it:", &format!("{COMMAND_NAME} test \"the command\""));
    Ok(ExitCode::SUCCESS)
}

fn turn_off(chosen: &[&Pack], config: &mut Config, paths: &Paths) -> Result<ExitCode> {
    if let Some(pack) = chosen.iter().find(|pack| pack.always_on) {
        return Err(Error::NotHere(format!("{} is always on.", pack.title)));
    }
    let on: Vec<&&Pack> = chosen.iter().filter(|pack| config.packs.contains(pack.id)).collect();
    if on.is_empty() {
        look::header("protect");
        chosen.iter().for_each(|pack| row(Mark::Off, pack.title, "was off already"));
        return Ok(ExitCode::SUCCESS);
    }
    let titles: Vec<&str> = on.iter().map(|pack| pack.title).collect();
    let question = format!("Stop guarding {}?", titles.join(", "));
    if !person::agrees(&question)? {
        println!("\nNothing was changed.");
        return Ok(ExitCode::SUCCESS);
    }
    config.packs.retain(|id| !on.iter().any(|pack| pack.id == id));
    config.save(&paths.config())?;
    println!();
    look::header("protect");
    on.iter().for_each(|pack| row(Mark::Off, pack.title, "is off, from the next command"));
    Ok(ExitCode::SUCCESS)
}

/// What is on, and what else there is. Each word on the left can be typed
/// after `rv protect`.
fn list(paths: &Paths) -> Result<ExitCode> {
    let config = Config::load(&paths.config())?;
    look::header("protect");
    row(Mark::On, "always on", "deleting folders, losing Git work, erasing disks, keys, rv itself");
    let (on, off): (Vec<&Pack>, Vec<&Pack>) = PACKS
        .iter()
        .filter(|pack| !pack.always_on)
        .partition(|pack| config.packs.contains(pack.id));
    on.iter().for_each(|pack| row(Mark::On, pack.id, pack.title));
    println!();
    off.iter().for_each(|pack| row(Mark::Off, pack.id, pack.title));
    if let Some(pack) = off.first() {
        look::next("Turn one on:", &format!("{COMMAND_NAME} protect {}", pack.id));
    }
    Ok(ExitCode::SUCCESS)
}
