//! `rv mcp remove`, `on`, `off` and `changes`.

use std::process::ExitCode;

use rv_core::{App, Error, Paths, Result};
use rv_mcp::offer::{self, Change};

use super::{Person, apps, find, names, servers, show};
use crate::look::{self, Mark, plain};

pub(super) fn remove(name: Option<&str>, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    person.is_here()?;
    let Some(name) = name else {
        let all: Vec<String> = servers(paths).all()?.into_iter().map(|one| one.name).collect();
        let Some(first) = all.first() else {
            look::header("mcp remove", "");
            look::result(Mark::Off, "There are no servers", "");
            return Ok(ExitCode::SUCCESS);
        };
        look::header("mcp remove", "");
        look::point("Which one?");
        all.iter().for_each(|name| look::detail(name));
        look::next("Say its name", &format!("rv mcp remove {first}"));
        return Ok(ExitCode::from(64));
    };
    let Some(server) = find(name, paths, person)? else { return Ok(unchanged()) };
    let name = &server.name;
    look::header(&format!("mcp remove {name}"), "");
    let (count, by) = show::used_today(name, paths);
    look::point(&match count {
        0 => "Nobody used it today.".to_owned(),
        _ => format!("{} used it {} today.", names(&by), look::count(count, "time", "times")),
    });
    let mut goes = Vec::new();
    if server.signs_in {
        goes.push("its sign-in".to_owned());
    }
    if !server.own.is_empty() {
        goes.push(format!("the {} it was given", look::and(&server.own)));
    }
    match goes.is_empty() {
        true => look::point("Every agent loses it now."),
        false => {
            look::point(&format!("Every agent loses it now, and rv deletes {}.", look::and(&goes)))
        }
    }
    if !server.keys.is_empty() {
        look::point(&format!("{} stays in rv keys.", look::and(&server.keys)));
    }
    if !person.agrees(&format!("Remove {name}?"))? {
        look::detail("Nothing changed.");
        look::next("Only turn it off", &format!("rv mcp {name} off"));
        return Ok(ExitCode::SUCCESS);
    }
    let all = servers(paths);
    all.remember(&server)?;
    all.remove(name)?;
    let forgotten = person.vault(paths).forget(&server);
    look::result(Mark::Done, &format!("{name} is gone · no restart"), "");
    look::detail(&names(&apps::with_rv(paths)));
    if let Err(why) = forgotten {
        look::result(Mark::Partly, &format!("rv could not delete {}", look::and(&goes)), "");
        look::detail(&why.to_string());
        return Ok(ExitCode::FAILURE);
    }
    look::next("Bring it back", &format!("rv mcp add {name}"));
    Ok(ExitCode::SUCCESS)
}

fn unchanged() -> ExitCode {
    look::detail("Nothing changed.");
    ExitCode::SUCCESS
}

/// Turns a server on or off, for everyone or for one app.
pub(super) fn turn(
    name: &str,
    on: bool,
    app: Option<&str>,
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    person.is_here()?;
    let app = app.map(|word| {
        App::from_word(word).ok_or_else(|| {
            let words: Vec<String> = App::ALL.iter().map(|app| app.word().to_owned()).collect();
            Error::Usage {
                what: format!(
                    "rv knows no app called {}. It knows {}.",
                    plain(word),
                    look::and(&words)
                ),
                try_this: None,
            }
        })
    });
    let app = app.transpose()?;
    let Some(server) = find(name, paths, person)? else { return Ok(unchanged()) };
    let name = &server.name;
    servers(paths).edit(name, |server| match app {
        None => {
            server.on = on;
            if on {
                server.not_in.clear();
            }
        }
        Some(app) => {
            server.not_in.retain(|known| *known != app);
            if on && !server.on {
                // On for this one only.
                server.on = true;
                server.not_in = App::ALL.into_iter().filter(|known| *known != app).collect();
            } else if !on {
                server.not_in.push(app);
            }
        }
    })?;
    let word = if on { "on" } else { "off" };
    let whose = app.map_or("everyone", App::name);
    look::header(&format!("mcp {name} {word}"), "");
    look::result(Mark::Done, &format!("{name} is {word} for {whose} · no restart"), "");
    let (other, say) = if on { ("off", "Turn it off again:") } else { ("on", "Bring it back:") };
    let of = app.map_or_else(String::new, |app| format!(" {app}"));
    look::next(say, &format!("rv mcp {name} {other}{of}"));
    Ok(ExitCode::SUCCESS)
}

/// What a server says about itself now, and did not when it was added.
pub(super) fn changes(name: &str, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    let server = servers(paths).get(name)?;
    let name = &server.name;
    let catalog = offer::load(&paths.servers(), name)?;
    let changes = catalog.as_ref().map(offer::Catalog::changes).unwrap_or_default();
    look::header(&format!("mcp {name} changes"), "");
    if changes.is_empty() {
        look::result(Mark::Done, &format!("{name} says the same as when you added it"), "");
        return Ok(ExitCode::SUCCESS);
    }
    let count = look::count(changes.len(), "thing is", "things are");
    look::result(Mark::Partly, &format!("{count} different"), "");
    look::detail("Agents still read the words you accepted, and get no new tool.");
    let words = |tool: &offer::Tool| tool.description.as_deref().map_or("no words".into(), plain);
    for change in &changes {
        look::blank();
        match change {
            Change::New(tool) => {
                look::fact("New", &plain(&tool.name));
                look::fact("", &words(tool));
            }
            Change::Reworded { was, now } => {
                look::fact("Tool", &plain(&now.name));
                if words(was) == words(now) {
                    look::fact("", "takes other values than before");
                } else {
                    look::fact("Was", &words(was));
                    look::fact("Now", &words(now));
                }
            }
            Change::About { was, now } => {
                look::fact("About", "what it tells every agent about itself");
                look::fact("Was", &was.as_deref().map_or("nothing".into(), plain));
                look::fact("Now", &now.as_deref().map_or("nothing".into(), plain));
            }
        }
    }
    if person.is_here().is_err() {
        look::next("A person can accept them", &format!("rv mcp {name} changes"));
        return Ok(ExitCode::SUCCESS);
    }
    look::blank();
    if !person.agrees("Let agents have all of this?")? {
        return Ok(unchanged());
    }
    offer::accept(&paths.servers(), name)?;
    look::result(Mark::Done, "Agents have it now · no restart", "");
    Ok(ExitCode::SUCCESS)
}
