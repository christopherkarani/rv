//! `rv mcp remove`, `on`, `off` and `changes`.

use std::path::Path;
use std::process::ExitCode;

use rv_core::{App, Error, Paths, Result};
use rv_mcp::InBoxes;
use rv_mcp::offer::{self, Change};

use super::show::Today;
use super::{Boxes, Person, apps, could, find, servers, some};
use crate::look::{self, Header, Mark, Question, Tone, plain};

pub(super) fn remove(name: Option<&str>, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    person.is_here()?;
    let picked;
    let name = if let Some(name) = name {
        name
    } else {
        look::header("mcp remove", "");
        let all: Vec<String> = servers(paths).all()?.into_iter().map(|one| one.name).collect();
        if all.is_empty() {
            look::result(Mark::Off, "There are no servers", "");
            return Ok(ExitCode::SUCCESS);
        }
        look::point("Which one?");
        look::blank();
        let Some(at) = person.picks(&all) else { return Ok(unchanged()) };
        picked = all.get(at).cloned().unwrap_or_default();
        &picked
    };
    let Some(server) = find(name, paths, person)? else { return Ok(unchanged()) };
    let name = &server.name;
    let right = if server.on { "on" } else { "off" };
    let tone = if server.on { Tone::Green } else { Tone::Grey };
    Header::new(&format!("mcp remove {name}"), right).tone(tone).print();
    look::point(&Today::of(name, paths).in_words());
    let mut goes = Vec::new();
    if server.signs_in {
        goes.push("its sign-in".to_owned());
    }
    if !server.own.is_empty() {
        goes.push(format!("the {} it was given", look::and(&server.own)));
    }
    look::point(&match (server.on, goes.is_empty()) {
        (true, true) => "Every agent loses it now.".to_owned(),
        (true, false) => format!("Every agent loses it now, and rv deletes {}.", look::and(&goes)),
        (false, true) => "rv deletes its setup.".to_owned(),
        (false, false) => format!("rv deletes its setup and {}.", look::and(&goes)),
    });
    if !server.keys.is_empty() {
        look::point(&format!("{} stays in rv keys.", look::and(&server.keys)));
    }
    look::blank();
    let answers: &[&str] =
        if server.on { &["Yes", "just turn it off", "no"] } else { &["Yes", "no"] };
    let ask = format!("Remove {name}?");
    let answer = person.answers(&Question { ask: &ask, answers, usual: 0, note: "" })?;
    if answer + 1 == answers.len() {
        return Ok(unchanged());
    }
    if answer > 0 {
        return turn(name, false, None, paths, person);
    }
    let all = servers(paths);
    all.remember(&server)?;
    all.remove(name)?;
    let forgotten = person.vault(paths).forget(&server);
    let note = match (goes.is_empty(), &forgotten) {
        (false, Ok(())) => format!("{} deleted, no restart", look::and(&goes)),
        _ => "no restart".to_owned(),
    };
    look::success(&format!("{name} is gone"), &note);
    look::detail(&some(&apps::with_rv(paths)));
    if let Err(why) = forgotten {
        look::result(Mark::Partly, &format!("rv could not delete {}", look::and(&goes)), "");
        look::detail(&why.to_string());
        return Ok(ExitCode::FAILURE);
    }
    look::next("Bring it back", &format!("rv mcp add {name}"));
    if let Some(key) = server.keys.first() {
        let line = look::way("If nothing else needs the key", &format!("rv keys remove {key}"));
        look::say(&line);
    }
    Ok(ExitCode::SUCCESS)
}

pub(super) fn unchanged() -> ExitCode {
    look::detail("Nothing changed.");
    ExitCode::SUCCESS
}

/// Lets the boxes of a project have a server, or keeps it out of them.
pub(super) fn turn_in_boxes(
    name: &str,
    on: bool,
    project: &Path,
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    person.is_here()?;
    let Some(server) = find(name, paths, person)? else { return Ok(unchanged()) };
    let name = &server.name;
    let word = if on { "on" } else { "off" };
    look::header(&format!("mcp {name} {word} box"), "");
    let boxes = Boxes::of(Some(project.to_owned()), paths);
    if on && !server.on {
        look::result(Mark::Off, &format!("{name} is off for everyone"), "");
        look::next("Turn it on first", &format!("rv mcp {name} on"));
        return Ok(ExitCode::FAILURE);
    }
    // What rv would do by itself needs no word of theirs.
    let mut plain = server.clone();
    plain.boxes.remove(project);
    let is_usual = matches!(boxes.have(&plain), InBoxes::Not(_)) != on;
    let now = servers(paths).edit(name, |server| {
        server.boxes.remove(project);
        if !is_usual {
            server.boxes.insert(project.to_owned(), on);
        }
    })?;
    let place = boxes.called(paths);
    let done = if on { format!("{place} has {name}") } else { format!("{name} is out of {place}") };
    look::success(&look::sentence(&done), "no restart");
    if let (true, InBoxes::Through, InBoxes::Not(reach)) =
        (on, boxes.have(&now), boxes.have(&plain))
    {
        look::detail(&format!("Agents in there can use it as it is: {}.", could(reach)));
    }
    let (say, other) = if on { ("Keep it out again", "off") } else { ("Let it in again", "on") };
    look::next(say, &format!("rv mcp {name} {other} box"));
    Ok(ExitCode::SUCCESS)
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
    look::success(&format!("{name} is {word} for {whose}"), "no restart");
    let (other, say) = if on { ("off", "Turn it off again") } else { ("on", "Bring it back") };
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
    if !person.agrees(&Question::no("Let agents have all of this?"))? {
        return Ok(unchanged());
    }
    offer::accept(&paths.servers(), name)?;
    look::success("Agents have it now", "no restart");
    Ok(ExitCode::SUCCESS)
}
