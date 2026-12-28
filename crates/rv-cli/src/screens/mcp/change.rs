//! `rv mcp linear on`, `off` and `changes`.

use std::path::Path;
use std::process::ExitCode;

use rv_core::{App, Error, Result};
use rv_mcp::offer::{self, Change};
use rv_mcp::{InBoxes, Server};

use super::{Boxes, Desk, could, during, find, title};
use crate::look::{self, Mark, Question, plain};
use crate::screens::keys::paste::notes;

pub(super) fn unchanged() -> ExitCode {
    look::detail("Nothing changed.");
    ExitCode::SUCCESS
}

/// Lets the boxes of a project have a server, or keeps it out of them.
pub(super) fn turn_in_boxes(
    desk: &Desk<'_>,
    name: &str,
    on: bool,
    project: &Path,
) -> Result<ExitCode> {
    desk.person.is_here()?;
    let Some(server) = find(desk, name)? else { return Ok(unchanged()) };
    let name = &server.name;
    let word = if on { "on" } else { "off" };
    look::header(&format!("mcp {name} {word} box"), "");
    let boxes = Boxes::of(Some(project.to_owned()), desk.paths);
    if on && !server.on {
        look::result(Mark::Off, &format!("{name} is off for everyone"), "");
        desk.next("Turn it on first", &format!("rv mcp {name} on"));
        return Ok(ExitCode::FAILURE);
    }
    // What rv would do by itself needs no word of theirs.
    let mut plain = server.clone();
    plain.boxes.remove(project);
    let is_usual = matches!(boxes.have(&plain), InBoxes::Not(_)) != on;
    let now = desk.servers().edit(name, |server| {
        server.boxes.remove(project);
        if !is_usual {
            server.boxes.insert(project.to_owned(), on);
        }
    })?;
    let place = boxes.called(desk.paths);
    let done = if on { format!("{place} has {name}") } else { format!("{name} is out of {place}") };
    look::success(&look::sentence(&done), "no restart");
    if let (true, InBoxes::Through, InBoxes::Not(reach)) =
        (on, boxes.have(&now), boxes.have(&plain))
    {
        look::detail(&format!("Agents in there can use it as it is: {}.", could(reach)));
    }
    let (say, other) = if on { ("Keep it out again", "off") } else { ("Let it in again", "on") };
    desk.next(say, &format!("rv mcp {name} {other} box"));
    Ok(ExitCode::SUCCESS)
}

/// Turns a server on or off, for everyone or for one app.
pub(super) fn turn(desk: &Desk<'_>, name: &str, on: bool, app: Option<&str>) -> Result<ExitCode> {
    desk.person.is_here()?;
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
    let Some(server) = find(desk, name)? else { return Ok(unchanged()) };
    let name = &server.name;
    desk.servers().edit(name, |server| match app {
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
    look::header(&format!("mcp {name} {word}"), "");
    let of = app.map_or_else(String::new, |app| format!(" {app}"));
    match app {
        Some(app) => {
            let title = title(&server);
            let has = if on {
                format!("{} has {title}", app.name())
            } else {
                format!("{} no longer has {title}", app.name())
            };
            look::success(&has, "no restart");
        }
        None => says(&server, on),
    }
    let (other, say) = if on { ("off", "Turn it off again") } else { ("on", "Turn it on again") };
    desk.next(say, &format!("rv mcp {name} {other}{of}"));
    Ok(ExitCode::SUCCESS)
}

/// Turns it on or off from the list, which shows by itself what became of it.
pub(super) fn flip(desk: &Desk<'_>, server: &Server) -> Result<()> {
    let on = !server.on;
    desk.servers().edit(&server.name, |server| {
        server.on = on;
        if on {
            server.not_in.clear();
        }
    })?;
    Ok(())
}

/// Turns it off instead of removing it.
pub(super) fn off(desk: &Desk<'_>, server: &Server) -> Result<()> {
    during("Turning it off", || desk.servers().edit(&server.name, |server| server.on = false))?;
    says(server, false);
    desk.next("Turn it on again", &format!("rv mcp {} on", server.name));
    Ok(())
}

/// `✓ Linear is off  gone from every agent, sign-in kept`
fn says(server: &Server, on: bool) {
    let title = title(server);
    if on {
        look::success(&format!("{title} is on"), "every agent has it, no restart");
        return;
    }
    let kept = if server.signs_in {
        "sign-in kept"
    } else if server.keys.is_empty() && server.own.is_empty() {
        ""
    } else {
        "key kept"
    };
    look::success(&format!("{title} is off"), &notes(&["gone from every agent", kept]));
}

/// What a server says about itself now, and did not when it was added.
pub(super) fn changes(desk: &Desk<'_>, name: &str) -> Result<ExitCode> {
    let server = desk.servers().get(name)?;
    let name = &server.name;
    let catalog = offer::load(&desk.paths.servers(), name)?;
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
                super::fact("New", &plain(&tool.name));
                super::fact("", &words(tool));
            }
            Change::Reworded { was, now } => {
                super::fact("Tool", &plain(&now.name));
                if words(was) == words(now) {
                    super::fact("", "takes other values than before");
                } else {
                    super::fact("Was", &words(was));
                    super::fact("Now", &words(now));
                }
            }
            Change::About { was, now } => {
                super::fact("About", "what it tells every agent about itself");
                super::fact("Was", &was.as_deref().map_or("nothing".into(), plain));
                super::fact("Now", &now.as_deref().map_or("nothing".into(), plain));
            }
        }
    }
    if desk.person.is_here().is_err() {
        desk.next("A person can accept them", &format!("rv mcp {name} changes"));
        return Ok(ExitCode::SUCCESS);
    }
    look::blank();
    if !desk.person.agrees(&Question::no("Let agents have all of this?")) {
        return Ok(unchanged());
    }
    offer::accept(&desk.paths.servers(), name)?;
    look::success("Agents have it now", "no restart");
    Ok(ExitCode::SUCCESS)
}
