//! `rv mcp`: every server, and what it did last. The list stays open until
//! the person leaves it.

use std::path::Path;
use std::process::ExitCode;

use jiff::Timestamp;
use rv_core::Result;
use rv_mcp::{InBoxes, Server, Trouble, activity, offer};
use serde_json::json;

use super::find::{Found, Meant};
use super::own::{self, From, Own};
use super::page::{self, said};
use super::{Desk, add, change, fix, pick, place, remove, title, tools, who};
use crate::look::{
    self, Header, Key, List, Mark, Row, SPINNER, Tone, ago, beside, grey, pad, paint,
};
use crate::person;
use crate::screens::log;

/// A line of the list.
enum Item {
    Shared(Server),
    /// rv does not have it.
    Outside(Own),
}

const FOOT: &str = "↑↓ move   ⏎ open   a add   o on or off   f fix   x remove   esc";

/// Shows the list, or first the page of one server.
pub(super) fn show(desk: &Desk<'_>, mut open: Option<Server>) -> Result<ExitCode> {
    if !person::is_here() {
        match open {
            Some(server) => page::show(desk, &server),
            None => print(desk)?,
        }
        return Ok(ExitCode::SUCCESS);
    }
    let desk =
        &Desk { here: desk.here.clone(), project: desk.project.clone(), stays: true, ..*desk };
    let mut at = 0;
    loop {
        if let Some(server) = open.take()
            && let Some(letter) = page::open(desk, &server)
        {
            act(desk, &server, letter)?;
            look::blank();
        }
        let mut items = items(desk)?;
        if items.is_empty() {
            nothing(desk);
            return Ok(ExitCode::SUCCESS);
        }
        let mut list = List::new(rows(desk, &items), FOOT);
        list.head(&header(desk, &items).get());
        list.pick(at);
        let press = loop {
            let keys = ['a', 'o', 'f', 'x'].map(Key::Letter);
            let keys = [&[Key::Enter][..], &keys].concat();
            let view =
                |at: usize| items.get(at).map(|item| below(desk, item)).into_iter().collect();
            let press;
            (at, press) = list.watch(&keys, &view, Some(&|| rows(desk, &items)));
            match (items.get(at), press) {
                // The page comes and goes, and the list is as it was.
                (Some(Item::Shared(server)), Key::Enter) => {
                    if let Some(letter) = page::open(desk, server) {
                        break Key::Letter(letter);
                    }
                }
                (Some(Item::Shared(server)), Key::Letter('o')) => {
                    change::flip(desk, server)?;
                    items = self::items(desk)?;
                    list.change(rows(desk, &items));
                    list.head(&header(desk, &items).get());
                }
                // There is nothing to switch, repair or remove yet.
                (Some(Item::Outside(_)), Key::Letter('o' | 'f' | 'x')) => {}
                _ => break press,
            }
        };
        if press == Key::Leave {
            list.leave();
            point_on(desk, &items, at);
            return Ok(ExitCode::SUCCESS);
        }
        list.clear();
        match (items.into_iter().nth(at), press) {
            (_, Key::Letter('a')) => _ = pick::pick(desk)?,
            (Some(Item::Outside(own)), _) => {
                look::header("mcp add", &desk.place());
                add::one(desk, Meant::New(Box::new(Found::own(own))))?;
            }
            (Some(Item::Shared(server)), Key::Letter(letter)) => act(desk, &server, letter)?,
            _ => {}
        }
        look::blank();
    }
}

fn act(desk: &Desk<'_>, server: &Server, letter: char) -> Result<()> {
    match letter {
        'w' => who::switch(desk, server),
        'o' => change::turn(desk, &server.name, !server.on, None),
        'c' => change::changes(desk, &server.name),
        'f' => fix::fix(desk, Some(&server.name)),
        'x' => remove::remove(desk, Some(&server.name)),
        _ => return Ok(()),
    }
    .map(|_| ())
}

/// For a program: once.
fn print(desk: &Desk<'_>) -> Result<()> {
    let items = items(desk)?;
    if items.is_empty() {
        nothing(desk);
        return Ok(());
    }
    header(desk, &items).get().print();
    super::print(&rows(desk, &items));
    point_on(desk, &items, 0);
    Ok(())
}

fn nothing(desk: &Desk<'_>) {
    look::header("mcp", "");
    look::result(Mark::Off, "No servers yet", "");
    look::detail("One that you add here works in every agent, and no agent sees its key.");
    // Also where the list ends because the last one was removed.
    Desk { stays: false, here: desk.here.clone(), project: desk.project.clone(), ..*desk }
        .next("Add one", "rv mcp add");
}

/// What to type after the list.
fn point_on(desk: &Desk<'_>, items: &[Item], at: usize) {
    if let Some(server) = items.iter().find_map(|item| trouble(desk, item).map(|(one, _)| one)) {
        look::next(&format!("Fix {}", title(server)), &format!("rv mcp fix {}", server.name));
        return;
    }
    match items.get(at) {
        Some(Item::Shared(server)) => {
            look::next("Open one", &format!("rv mcp {}", server.name));
        }
        Some(Item::Outside(_)) => look::next("Give one to every agent", "rv mcp add"),
        None => {}
    }
}

fn trouble<'a>(desk: &Desk<'_>, item: &'a Item) -> Option<(&'a Server, Trouble)> {
    let Item::Shared(server) = item else { return None };
    let why = activity::trouble(&desk.paths.servers(), &server.name)?;
    server.on.then_some((server, why))
}

/// `3 on · every agent`, and how that is.
struct Heading {
    right: String,
    tone: Tone,
}

impl Heading {
    fn get(&self) -> Header<'_> {
        Header::new("mcp", &self.right).tone(self.tone)
    }
}

fn header(desk: &Desk<'_>, items: &[Item]) -> Heading {
    let on: Vec<&Server> = items
        .iter()
        .filter_map(|item| if let Item::Shared(server) = item { Some(server) } else { None })
        .filter(|server| server.on)
        .collect();
    let (right, tone) = if on.is_empty() {
        ("none on".to_owned(), Tone::Bold)
    } else {
        let boxes = desk.boxes();
        let is_everywhere = on.iter().all(|one| !matches!(boxes.have(one), InBoxes::Not(_)));
        let whose = match on.iter().all(|one| one.not_in.is_empty()) {
            true if is_everywhere => " · every agent and box",
            true => " · every agent",
            false => "",
        };
        let is_broken = items.iter().any(|item| trouble(desk, item).is_some());
        let tone = if is_broken { Tone::Amber } else { Tone::Green };
        (format!("{} on{whose}", on.len()), tone)
    };
    Heading { right, tone }
}

fn items(desk: &Desk<'_>) -> Result<Vec<Item>> {
    let all = desk.servers().all()?;
    let outside = own::outside(desk, &all);
    Ok(all.into_iter().map(Item::Shared).chain(outside.into_iter().map(Item::Outside)).collect())
}

/// `  ● Playwright    claude   take screenshot                    2m ago`
fn rows(desk: &Desk<'_>, items: &[Item]) -> Vec<Row> {
    let folder = desk.paths.servers();
    let now = Timestamp::now();
    let going = activity::now(&folder);
    let called = |item: &Item| match item {
        Item::Shared(server) => title(server),
        Item::Outside(own) => own.title(),
    };
    let wide = items.iter().map(|item| look::width(&called(item))).max().unwrap_or(0);
    let wide = wide.clamp(8, 20) + 2;
    let mut before = None;
    let rows = items.iter().map(|item| {
        let (group, text) = match item {
            Item::Shared(server) => {
                ("Shared".to_owned(), shared(server, &title(server), wide, &folder, &going, now))
            }
            Item::Outside(own) => {
                let group = match &own.from {
                    From::Apps(_) => format!("Only in {}", own.place()),
                    From::Project(file) => format!("Only in {}", desk.called(file)),
                };
                let note = match &own.from {
                    From::Project(_) => grey("came with this project"),
                    From::Apps(_) if own.has_open_key() => {
                        paint(Tone::Amber, "its key is in plain text there")
                    }
                    From::Apps(_) => grey(&place(&own.draft.how)),
                };
                (group, format!("  {} {}{note}", Mark::Off, pad(&own.title(), wide)))
            }
        };
        let is_new = before.as_ref() != Some(&group);
        let top = match (is_new, item) {
            (true, Item::Shared(_)) => {
                beside(&format!("{}did last", pad(&group, wide + 2)), "when")
            }
            (true, Item::Outside(_)) => group.clone(),
            (false, _) => String::new(),
        };
        before = Some(group);
        let foot = match item {
            Item::Shared(_) => "",
            Item::Outside(_) => "↑↓ move   ⏎ give it to every agent   a add   esc",
        };
        Row { top, is_apart: true, foot: foot.to_owned(), ..Row::new(text) }
    });
    rows.collect()
}

fn shared(
    server: &Server,
    title: &str,
    wide: usize,
    folder: &Path,
    going: &[activity::Call],
    now: Timestamp,
) -> String {
    let name = &server.name;
    let start = |mark: &str, title: &str| format!("  {mark} {}", pad(title, wide));
    if !server.on {
        return format!("{}{}", start(&Mark::Off.to_string(), &grey(title)), grey("off"));
    }
    let running = going.iter().find(|call| call.server == *name);
    let last = running.cloned().or_else(|| activity::last(folder, name));
    if let Some(why) = activity::trouble(folder, name) {
        let line = start(&Mark::Partly.to_string(), title);
        let line = format!("{line}{}", paint(Tone::Amber, &said(&why)));
        return last.map_or(line.clone(), |call| beside(&line, &grey(&ago(call.at, now))));
    }
    let changes = offer::load(folder, name).ok().flatten().map_or(0, |c| c.changes().len());
    let changes = match changes {
        0 => String::new(),
        _ => {
            let is_new = format!("{} to look at", look::count(changes, "new thing", "new things"));
            format!("{}{}", grey(" · "), paint(Tone::Amber, &is_new))
        }
    };
    let Some(call) = last else {
        let line = start(&Mark::On.to_string(), title);
        return format!("{line}{}{changes}", grey("not used yet"));
    };
    let (mark, when) = match running {
        Some(_) => (SPINNER.to_string(), look::green("now")),
        None => (Mark::On.to_string(), grey(&ago(call.at, now))),
    };
    let did = grey(&tools::name_in_words(&call.tool));
    beside(&format!("{}{}{did}{changes}", start(&mark, title), pad(call.app.word(), 9)), &when)
}

/// More about the row that the person is on.
fn below(desk: &Desk<'_>, item: &Item) -> String {
    let after = |at: &str, words: &[String]| {
        let words: Vec<&str> = words.iter().map(String::as_str).filter(|w| !w.is_empty()).collect();
        format!("  {at}  {}", grey(&format!("·  {}", words.join("  ·  "))))
    };
    if let Some((server, why)) = trouble(desk, item) {
        let title = title(server);
        let why = match why {
            Trouble::KeyRefused => {
                format!("{title} answered 401: the key is too old, or was deleted.")
            }
            other => format!("{title} {}.", said(&other)),
        };
        return format!("  {}  {}", paint(Tone::Amber, &why), grey("f fixes it"));
    }
    match item {
        Item::Shared(server) => {
            let at = place(&server.how);
            let key = if server.signs_in {
                "your sign-in"
            } else if server.keys.is_empty() && server.own.is_empty() {
                "no key"
            } else {
                "a key"
            };
            if !server.on {
                let kept = if key == "no key" { String::new() } else { format!("{key} is kept") };
                return after(&at, &[kept, "o turns it on".to_owned()]);
            }
            let catalog = offer::load(&desk.paths.servers(), &server.name).ok().flatten();
            let tools = catalog.map_or(0, |catalog| catalog.tools().len());
            let boxes = !matches!(desk.boxes().have(server), InBoxes::Not(_));
            let whose = match (server.not_in.len(), boxes) {
                (0, true) => "every agent and box".to_owned(),
                (0, false) => "every agent, not in boxes".to_owned(),
                _ => who::in_words_short(desk, server),
            };
            after(&at, &[key.to_owned(), look::count(tools, "tool", "tools"), whose])
        }
        Item::Outside(own) => match &own.from {
            From::Apps(_) if own.has_open_key() => {
                grey("  ⏎ gives it to every agent, and takes the key out of the file")
            }
            From::Apps(_) => grey("  ⏎ gives it to every agent"),
            From::Project(_) => grey("  ⏎ shows what it runs, before anything starts"),
        },
    }
}

/// `rv mcp --json`: one object for each server.
pub(super) fn as_json(desk: &Desk<'_>) -> Result<ExitCode> {
    let all = desk.servers().all()?;
    for server in &all {
        page::data(desk, server);
    }
    for own in own::outside(desk, &all) {
        let apps = match &own.from {
            From::Apps(apps) => apps.iter().map(|app| app.word()).collect(),
            From::Project(_) => Vec::new(),
        };
        look::data(&log::escaped(&json!({
            "name": own.name,
            "in_rv": false,
            "only_in": apps,
            "came_with_project": matches!(own.from, From::Project(_)),
            "reaches": place(&own.draft.how),
            "is_program": own.draft.how.url().is_none(),
            "has_open_key": own.has_open_key(),
        })));
    }
    Ok(ExitCode::SUCCESS)
}
