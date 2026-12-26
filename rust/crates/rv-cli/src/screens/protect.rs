//! `rv protect`: what else rv stops, tool by tool.

use std::process::ExitCode;

use rv_core::{Config, Error, Paths, Result};
use rv_packs::{PACKS, Pack, called};

use crate::look::{self, Key, List, Mark, Question, Row, Tone, beside, grey, pad};
use crate::person;

/// Turns tools on or off. What is always on stays on.
pub(super) fn show(names: &[String], off: bool, paths: &Paths) -> Result<ExitCode> {
    // `rv protect terraform off`, in the order of `rv mcp linear off`.
    let (names, off) = match names {
        [names @ .., last] if last == "off" => (names, true),
        [names @ .., last] if last == "on" && !names.is_empty() => (names, off),
        _ => (names, off),
    };
    if names.is_empty() {
        if off {
            return Err(Error::Usage {
                what: "Say which tool to turn off.".to_owned(),
                try_this: Some("rv protect terraform off"),
            });
        }
        return list(paths);
    }
    let mut chosen: Vec<&Pack> = Vec::new();
    for name in names {
        let pack = called(name).ok_or_else(|| Error::NotFound {
            what: format!("rv has no rules for {name}.\nIt knows {}.", known()),
            try_this: Some("rv protect"),
        })?;
        if !chosen.iter().any(|other| other.id == pack.id) {
            chosen.push(pack);
        }
    }
    let mut config = as_it_was(paths)?;
    if off { turn_off(&chosen, &mut config, paths) } else { turn_on(&chosen, &mut config, paths) }
}

/// What is on. A damaged file is written anew from what rv saved last.
fn as_it_was(paths: &Paths) -> Result<Config> {
    match Config::load(&paths.config()) {
        Err(Error::Damaged { .. }) => {
            let config = Config::load_or_last(&paths.config());
            config.save(&paths.config())?;
            Ok(config)
        }
        read => read,
    }
}

/// The words that can be typed after `rv protect`.
fn known() -> String {
    let words: Vec<String> = choices().map(|pack| pack.id.to_owned()).collect();
    look::and(&words)
}

fn choices() -> impl Iterator<Item = &'static Pack> {
    PACKS.iter().filter(|pack| !pack.always_on)
}

/// `Docker and Podman` are two.
fn either<'a>(pack: &Pack, one: &'a str, many: &'a str) -> &'a str {
    if pack.title.contains(" and ") { many } else { one }
}

/// `terraform destroy · terraform state rm aws_instance.web`: a command for
/// each of its first rules.
fn examples(pack: &Pack) -> Vec<&'static str> {
    const MOST: usize = 3;
    let rules = pack.tools.iter().flat_map(|tool| tool.rules);
    rules.filter_map(|rule| rule.stops.first().copied()).take(MOST).collect()
}

/// The same in one line. What does not fit is left out whole.
fn said(pack: &Pack) -> String {
    const ROOM: usize = 64;
    let mut line = String::new();
    for example in examples(pack) {
        if !line.is_empty() && line.chars().count() + 3 + example.chars().count() > ROOM {
            continue;
        }
        line.push_str(if line.is_empty() { "" } else { " · " });
        line.push_str(example);
    }
    line
}

fn turn_on(chosen: &[&Pack], config: &mut Config, paths: &Paths) -> Result<ExitCode> {
    let new: Vec<&&Pack> =
        chosen.iter().filter(|pack| !pack.always_on && !config.packs.contains(pack.id)).collect();
    config.packs.extend(new.iter().map(|pack| pack.id.to_owned()));
    if !new.is_empty() {
        config.save(&paths.config())?;
    }
    for pack in chosen {
        if new.iter().any(|new| new.id == pack.id) {
            let is = format!("{} {} on", pack.title, either(pack, "is", "are"));
            look::success(&is, "from the next command");
        } else {
            let was = format!("{} {} on already", pack.title, either(pack, "was", "were"));
            look::result(Mark::On, &was, "");
        }
        look::detail(&format!("Stops {}", said(pack)));
    }
    let example = chosen.first().and_then(|pack| examples(pack).first().copied());
    if let Some(example) = example.filter(|example| !example.contains('"')) {
        look::next("Try it", &format!("rv test \"{example}\""));
    }
    Ok(ExitCode::SUCCESS)
}

fn turn_off(chosen: &[&Pack], config: &mut Config, paths: &Paths) -> Result<ExitCode> {
    if let Some(pack) = chosen.iter().find(|pack| pack.always_on) {
        return Err(Error::NotHere(format!(
            "{} {} always on.",
            pack.title,
            either(pack, "is", "are")
        )));
    }
    let on: Vec<&Pack> =
        chosen.iter().filter(|pack| config.packs.contains(pack.id)).copied().collect();
    let titles: Vec<String> = on.iter().map(|pack| pack.title.to_owned()).collect();
    if on.is_empty() {
        for pack in chosen {
            let was = format!("{} {} off already", pack.title, either(pack, "was", "were"));
            look::result(Mark::Off, &was, "");
        }
        return Ok(ExitCode::SUCCESS);
    }
    let question = format!("Stop guarding {}?", look::and(&titles));
    if !person::agrees("turn protection off", &Question::no(&question))? {
        look::detail("Still on.");
        return Ok(ExitCode::SUCCESS);
    }
    config.packs.retain(|id| !on.iter().any(|pack| pack.id == id));
    config.save(&paths.config())?;
    for pack in &on {
        let is = format!("{} {} off", pack.title, either(pack, "is", "are"));
        look::result(Mark::Done, &is, "from the next command");
    }
    let ids: Vec<&str> = on.iter().map(|pack| pack.id).collect();
    look::next("Turn it on again", &format!("rv protect {}", ids.join(" ")));
    Ok(ExitCode::SUCCESS)
}

/// What is on, and what else there is. A person switches with the space bar.
fn list(paths: &Paths) -> Result<ExitCode> {
    let mut config = as_it_was(paths)?;
    look::header("protect", "");
    look::detail("Always on   folders, Git work, disks, your keys, and rv itself");
    look::blank();
    let packs: Vec<&Pack> = choices().collect();
    let mut new: Vec<&str> = Vec::new();
    if !person::is_here() {
        rows(&packs, &config, &new).iter().for_each(|row| look::say(&row.text));
        if let Some(off) = packs.iter().find(|pack| !config.packs.contains(pack.id)) {
            look::next("Turn one on", &format!("rv protect {}", off.id));
        }
        return Ok(ExitCode::SUCCESS);
    }
    let foot = "↑↓ move   space on or off   esc done";
    let mut list = List::new(rows(&packs, &config, &new), foot);
    loop {
        let view = |at: usize| {
            let Some(pack) = packs.get(at) else { return Vec::new() };
            let word = if config.packs.contains(pack.id) { "Stops" } else { "Would stop" };
            let line = format!("  {}  {}", grey(word), said(pack));
            vec![beside(&line, "")]
        };
        let (at, key) = list.wait(&[Key::Letter(' '), Key::Enter], &view);
        let Some(pack) = packs.get(at).filter(|_| key != Key::Leave) else {
            list.leave();
            look::next("Try it", "rv test \"terraform destroy\"");
            return Ok(ExitCode::SUCCESS);
        };
        if config.packs.contains(pack.id) {
            list.leave();
            look::blank();
            return turn_off(&[*pack], &mut config, paths);
        }
        config.packs.insert(pack.id.to_owned());
        config.save(&paths.config())?;
        new.push(pack.id);
        list.change(rows(&packs, &config, &new));
    }
}

/// `  ● terraform    Terraform and OpenTofu`
fn rows(packs: &[&Pack], config: &Config, new: &[&str]) -> Vec<Row> {
    let row = |pack: &&Pack| {
        let is_on = config.packs.contains(pack.id);
        let mark = if is_on { Mark::On } else { Mark::Off };
        let news = if is_on && new.contains(&pack.id) {
            look::paint(Tone::Green, "on, from the next command")
        } else {
            String::new()
        };
        let title = format!("{} {}{}", mark, pad(pack.id, 13), grey(pack.title));
        Row::new(beside(&format!("  {title}"), &news))
    };
    packs.iter().map(row).collect()
}
