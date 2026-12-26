//! Who has a server: now, or when they start again. And the switches for
//! that.

use std::process::ExitCode;

use rv_core::{App, Result};
use rv_mcp::open::{self, Open};
use rv_mcp::{InBoxes, Server};

use super::{Desk, Switches, apps, could, during, title, words};
use crate::look::{self, Mark, Row, grey, pad};
use crate::person;

/// The apps that can use some servers.
pub(super) struct Who {
    /// `claude in ~/shop`. Each is open, and hears of a change at once.
    pub(super) now: Vec<String>,
    /// These read their list when they start.
    pub(super) later: Vec<App>,
}

impl Who {
    /// Whoever gets one of these servers.
    pub(super) fn has(desk: &Desk<'_>, all: &[&Server]) -> Self {
        let open = open::all(&desk.paths.servers());
        let gets = |one: &Open| {
            all.iter().any(|server| {
                server.is_on_for(one.app) && (!one.in_box || is_in_box(desk, server, one))
            })
        };
        let mut now: Vec<String> = Vec::new();
        for one in open.iter().filter(|one| gets(one)) {
            let one = called(desk, one);
            if !now.contains(&one) {
                now.push(one);
            }
        }
        let is_open = |app: App| open.iter().any(|one| one.app == app && !one.in_box);
        let later = apps::with_rv(desk.paths).into_iter();
        let later =
            later.filter(|app| !is_open(*app) && all.iter().any(|server| server.is_on_for(*app)));
        Self { now, later: later.collect() }
    }
}

fn is_in_box(desk: &Desk<'_>, server: &Server, open: &Open) -> bool {
    let boxes = super::Boxes::of(open.folder.clone(), desk.paths);
    !matches!(boxes.have(server), InBoxes::Not(_))
}

/// `claude in ~/shop`, or `the box in ~/shop`.
fn called(desk: &Desk<'_>, open: &Open) -> String {
    let home = desk.paths.home();
    // An app with windows is in no folder of its own.
    let folder = open.folder.as_deref().filter(|folder| !home.starts_with(folder));
    let place = folder.map(|folder| desk.called(folder));
    match (open.in_box, place) {
        (true, Some(place)) => format!("the box in {place}"),
        (true, None) => "a box".to_owned(),
        (false, Some(place)) => format!("{} in {place}", open.app.word()),
        (false, None) => open.app.word().to_owned(),
    }
}

/// Says who has new servers now, and who only later.
pub(super) fn tell(desk: &Desk<'_>, all: &[&Server]) {
    const SHOWN: usize = 3;
    let mut who = Who::has(desk, all);
    if let Some(more) = who.now.len().checked_sub(SHOWN).filter(|more| *more > 1) {
        who.now.truncate(SHOWN);
        who.now.push(format!("{more} more"));
    }
    if !who.now.is_empty() {
        super::fact("Has it now", &who.now.join(" · "));
    }
    if !who.later.is_empty() {
        let who = words(&who.later);
        super::fact("Next start", &format!("{who}  {}", grey("they read their servers then")));
    }
    let boxes = desk.boxes();
    for server in all {
        let InBoxes::Not(reach) = boxes.have(server) else { continue };
        let there = boxes.project.as_deref().map_or_else(
            || "in no box".to_owned(),
            |project| format!("not in the one for {}", desk.called(project)),
        );
        let whose = if all.len() > 1 { format!("{}: ", title(server)) } else { String::new() };
        let way = format!("{}. w on its page lets it in", could(reach));
        super::fact("Boxes", &format!("{whose}{there}  {}", grey(&way)));
    }
}

/// What a switch is for.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Switch {
    App(App),
    /// The box of the project that the person is in.
    Box,
    OtherBoxes,
}

/// `rv mcp linear agents`.
pub(super) fn one(desk: &Desk<'_>, name: &str) -> Result<ExitCode> {
    match super::page::meant(desk, name)? {
        Some(server) => switch(desk, &server),
        None => Ok(super::page::not_there()),
    }
}

/// A switch for each agent, and for boxes.
pub(super) fn switch(desk: &Desk<'_>, server: &Server) -> Result<ExitCode> {
    look::header(&format!("mcp {} agents", server.name), &desk.place());
    let boxes = desk.boxes();
    let mut all: Vec<Switch> = apps::with_rv(desk.paths).into_iter().map(Switch::App).collect();
    if boxes.project.is_some() {
        all.push(Switch::Box);
    }
    all.push(Switch::OtherBoxes);
    let was: Vec<bool> = all.iter().map(|one| is_on(desk, server, *one)).collect();
    let open = open::all(&desk.paths.servers());
    let rows = |now: &[bool]| rows(desk, server, &all, &open, &was, now);
    if !person::is_here() && desk.person.is_here().is_err() {
        super::print(&rows(&was));
        desk.next("Every server", "rv mcp");
        return Ok(ExitCode::SUCCESS);
    }
    let switches = Switches {
        rows: &rows,
        below: &|_| Vec::new(),
        foot: "↑↓ move   space switch   ⏎ done   esc",
        start: was.clone(),
    };
    let Some((now, _)) = desk.person.switches(&switches) else {
        look::blank();
        return Ok(super::change::unchanged());
    };
    if now == was {
        return Ok(super::change::unchanged());
    }
    change(desk, server, &all, &was, &now)?;
    desk.next("Back to it", &format!("rv mcp {}", server.name));
    Ok(ExitCode::SUCCESS)
}

fn is_on(desk: &Desk<'_>, server: &Server, switch: Switch) -> bool {
    match switch {
        Switch::App(app) => server.is_on_for(app),
        Switch::Box => server.on && !matches!(desk.boxes().have(server), InBoxes::Not(_)),
        Switch::OtherBoxes => {
            let nowhere = super::Boxes::of(None, desk.paths);
            server.on && !matches!(nowhere.have(server), InBoxes::Not(_))
        }
    }
}

fn change(
    desk: &Desk<'_>,
    server: &Server,
    all: &[Switch],
    was: &[bool],
    now: &[bool],
) -> Result<()> {
    let is_new = |at: usize| was.get(at) != now.get(at);
    let boxes = desk.boxes();
    desk.servers().edit(&server.name, |server| {
        let states = || all.iter().zip(now);
        let is_for_app = |(one, _): &(&Switch, &bool)| matches!(one, Switch::App(_));
        if states().filter(is_for_app).any(|(_, on)| *on) {
            for (one, on) in states() {
                let Switch::App(app) = one else { continue };
                server.not_in.retain(|known| known != app);
                if !on {
                    server.not_in.push(*app);
                }
            }
            server.on = true;
        } else {
            // For nobody is off.
            server.on = false;
            server.not_in.clear();
        }
        for (_, (one, on)) in states().enumerate().filter(|(at, _)| is_new(*at)) {
            match (one, &boxes.project) {
                (Switch::Box, Some(project)) => _ = server.boxes.insert(project.clone(), *on),
                (Switch::OtherBoxes, project) => {
                    // This box keeps what it has.
                    if let Some(project) = project
                        && let Some(here) = all.iter().position(|one| *one == Switch::Box)
                        && let Some(here) = now.get(here)
                    {
                        server.boxes.insert(project.clone(), *here);
                    }
                    server.other_boxes = Some(*on);
                }
                _ => {}
            }
        }
    })?;
    let title = title(server);
    for (_, (one, on)) in all.iter().zip(now).enumerate().filter(|(at, _)| is_new(*at)) {
        let (whose, many) = whose(desk, *one);
        during(&format!("Telling {}", look::lower(&whose)), || ());
        let has = match (on, many) {
            (true, false) => "has",
            (true, true) => "have",
            (false, false) => "no longer has",
            (false, true) => "no longer have",
        };
        look::result(Mark::Done, &whose, &format!("{has} {title}"));
    }
    Ok(())
}

/// `The box in ~/shop`, and whether that is more than one.
fn whose(desk: &Desk<'_>, switch: Switch) -> (String, bool) {
    match switch {
        Switch::App(app) => (app.name().to_owned(), false),
        Switch::Box => (look::sentence(&desk.boxes().called(desk.paths)), false),
        Switch::OtherBoxes => ("Other boxes".to_owned(), true),
    }
}

fn rows(
    desk: &Desk<'_>,
    server: &Server,
    all: &[Switch],
    open: &[Open],
    was: &[bool],
    now: &[bool],
) -> Vec<Row> {
    let wide = all.iter().map(|one| look::width(&whose(desk, *one).0)).max().unwrap_or(0) + 2;
    let mut is_first_box = true;
    let rows = all.iter().enumerate().map(|(at, one)| {
        let is_on = now.get(at) == Some(&true);
        let is_new = now.get(at) != was.get(at);
        let is_open = match one {
            Switch::App(app) => open.iter().any(|open| open.app == *app && !open.in_box),
            Switch::Box => {
                let project = desk.boxes().project;
                open.iter().any(|open| open.in_box && open.folder == project)
            }
            Switch::OtherBoxes => false,
        };
        let note = match (one, is_on, is_new) {
            (Switch::OtherBoxes, true, _) => "a new box gets it too".to_owned(),
            (_, true, true) if is_open => "gets it now".to_owned(),
            (_, true, true) => "gets it at its next start".to_owned(),
            (_, false, true) if is_open => "loses it now".to_owned(),
            (_, false, true) => "loses it".to_owned(),
            (_, true, false) if is_open => "has it now".to_owned(),
            (_, true, false) => "at its next start".to_owned(),
            (_, false, false) if !server.on => "off for everyone".to_owned(),
            (Switch::App(_), false, false) => "you turned it off".to_owned(),
            (Switch::Box | Switch::OtherBoxes, false, false) => why_not(desk, server, *one),
        };
        let mark = if is_on { Mark::On } else { Mark::Off };
        let top = match one {
            Switch::App(_) if at == 0 => format!("Agents on {}", super::THIS_COMPUTER),
            Switch::App(_) => String::new(),
            _ if std::mem::take(&mut is_first_box) => "Boxes".to_owned(),
            _ => String::new(),
        };
        let text = format!("  {mark} {}{}", pad(&whose(desk, *one).0, wide), grey(&note));
        Row { top, is_apart: at > 0, ..Row::new(text) }
    });
    rows.collect()
}

fn why_not(desk: &Desk<'_>, server: &Server, switch: Switch) -> String {
    let project = if switch == Switch::Box { desk.boxes().project } else { None };
    let boxes = super::Boxes::of(project.clone(), desk.paths);
    let is_said = match &project {
        Some(project) => server.said_for(project).is_some(),
        None => server.other_boxes.is_some(),
    };
    match boxes.have(server) {
        InBoxes::Not(reach) if !is_said => could(reach),
        _ => "you turned it off".to_owned(),
    }
}

/// For the page: `claude and cursor · the box in ~/shop  not codex`.
pub(super) fn in_words(desk: &Desk<'_>, server: &Server) -> String {
    let (has, not): (Vec<App>, Vec<App>) =
        apps::with_rv(desk.paths).into_iter().partition(|app| server.is_on_for(*app));
    if has.is_empty() {
        return "nobody".to_owned();
    }
    let boxes = desk.boxes();
    let mut also = String::new();
    let mut without = Vec::new();
    if !not.is_empty() {
        without.push(words(&not));
    }
    match boxes.have(server) {
        InBoxes::Not(_) => without.push(boxes.called(desk.paths)),
        _ => also = format!(" · {}", boxes.called(desk.paths)),
    }
    let without = match without.is_empty() {
        true => String::new(),
        false => format!("  {}", grey(&format!("not {}", without.join(", not ")))),
    };
    format!("{}{also}{without}", words(&has))
}

/// The same for a line that has more to tell: `not codex`.
pub(super) fn in_words_short(desk: &Desk<'_>, server: &Server) -> String {
    let all = apps::with_rv(desk.paths).into_iter();
    let not: Vec<App> = all.filter(|app| !server.is_on_for(*app)).collect();
    if not.is_empty() { "every agent".to_owned() } else { format!("not {}", words(&not)) }
}
