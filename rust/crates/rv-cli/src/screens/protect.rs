//! `rv protect`. Lane B.

use std::collections::{BTreeMap, BTreeSet};
use std::process::ExitCode;

use anstream::println;
use rv_core::config::ALWAYS_ON;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Error, Paths, Result};
use rv_guard::packs::{self, Pack};

use super::setup::{Mark, row};
use crate::{look, person};

/// Turns rule packs on or off. The three that are always on stay on.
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
    let mut chosen = Vec::new();
    for name in names {
        chosen.extend(called(name)?);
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
    let new: Vec<&&Pack> = chosen.iter().filter(|pack| !config.has_pack(pack.id)).collect();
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
    if let Some(pack) = chosen.iter().find(|pack| ALWAYS_ON.contains(&pack.id)) {
        return Err(Error::NotHere(format!("{} is always on.", pack.title)));
    }
    let on: Vec<&&Pack> = chosen.iter().filter(|pack| config.has_pack(pack.id)).collect();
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

/// The packs a name means: `cloud.aws`, `aws`, or `cloud` for all of them.
fn called(name: &str) -> Result<Vec<&'static Pack>> {
    let name = name.to_lowercase();
    let is_whole = |pack: &&Pack| pack.id == name || pack.title.to_lowercase() == name;
    if let Some(pack) = packs::all().iter().find(is_whole) {
        return Ok(vec![pack]);
    }
    let parts = |pack: &&Pack| pack.id.split('.').any(|part| part == name);
    let all: Vec<&Pack> = packs::all().iter().filter(parts).collect();
    if all.is_empty() {
        return Err(Error::NotFound {
            what: format!("No rule pack called {name}."),
            try_this: Some("rv2 protect"),
        });
    }
    Ok(all)
}

/// What is on, and what else there is.
fn list(paths: &Paths) -> Result<ExitCode> {
    let config = Config::load(&paths.config())?;
    look::header("protect");
    row(Mark::On, "Always on", "deleting files, losing Git work, erasing disks, keys, rv itself");
    let mut on = BTreeSet::new();
    let mut groups: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    for pack in packs::all().iter().filter(|pack| !ALWAYS_ON.contains(&pack.id)) {
        if config.has_pack(pack.id) {
            on.insert(pack.title);
        } else {
            let (group, name) = pack.id.split_once('.').unwrap_or(("more", pack.id));
            groups.entry(group).or_default().push(name);
        }
    }
    for title in on {
        row(Mark::On, title, "on");
    }
    println!();
    for (group, names) in groups {
        let mut letters = group.chars();
        let label: String = letters.next().map(|c| c.to_ascii_uppercase()).into_iter().collect();
        row(Mark::Off, &(label + letters.as_str()), &names.join(", "));
    }
    look::next("Turn one on:", &format!("{COMMAND_NAME} protect terraform"));
    Ok(ExitCode::SUCCESS)
}
