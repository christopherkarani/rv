//! `rv mcp linear`: everything about one server.

use std::process::ExitCode;

use jiff::{SignedDuration, Timestamp};
use rv_core::{App, Result};
use rv_log::{Event, Log};
use rv_mcp::{How, Server, Trouble, activity, known, offer};
use serde_json::json;

use super::find::{self, Meant};
use super::{Desk, apps, list, nearest, place, title, tools, who};
use crate::look::{self, Header, Key, Mark, Question, Tone, bold, grey, plain, view};
use crate::screens::log;

/// As for every other error about something that is not there.
const NOT_FOUND: u8 = 2;

pub(super) fn one(desk: &Desk<'_>, name: &str) -> Result<ExitCode> {
    let Some(server) = meant(desk, name)? else { return Ok(not_there()) };
    list::show(desk, Some(server))
}

pub(super) fn not_there() -> ExitCode {
    ExitCode::from(NOT_FOUND)
}

/// The server that a person means. One that rv has not is offered to them,
/// and `None` says that this was all.
pub(super) fn meant(desk: &Desk<'_>, name: &str) -> Result<Option<Server>> {
    let all = desk.servers().all()?;
    let has = |name: &str| all.iter().find(|one| one.name.eq_ignore_ascii_case(name)).cloned();
    if let Some(server) = has(name) {
        return Ok(Some(server));
    }
    let is_person = desk.person.is_here().is_ok();
    match find::by_name(desk, name)? {
        // By another name of it.
        Some(Meant::There(server)) => return Ok(Some(*server)),
        Some(Meant::New(found)) => {
            let title = super::title_of(&found.name, &found.draft.how);
            let does = known::same_as(&found.draft.how).map_or("", |known| known.does);
            let add = format!("rv mcp add {}", found.name);
            if !is_person {
                let message = format!("{title} is not in rv yet. rv knows it.");
                look::unknown("not_added", &message, Some(("Add it", &add)));
                return Ok(None);
            }
            look::result(Mark::Off, &format!("{title} isn't in rv yet."), does);
            if desk.person.agrees(&Question::yes("Add it?")) {
                look::blank();
                super::add::add(desk, &[found.name], None)?;
            } else {
                desk.next("Your servers", "rv mcp");
            }
            return Ok(None);
        }
        None => {}
    }
    let message = format!("rv has no server called {}.", plain(name));
    let near = nearest(name, all.iter().map(|server| server.name.as_str()));
    match near {
        Some(near) if is_person => {
            look::wrong(&message);
            let ask = format!("Open {}?", look::blue(near));
            if desk.person.agrees(&Question::yes(&ask)) {
                look::blank();
                return Ok(has(near));
            }
            desk.next("Your servers", "rv mcp");
        }
        Some(near) => {
            let ask = format!("Did you mean {near}?");
            look::unknown("not_found", &message, Some((&ask, &format!("rv mcp {near}"))));
        }
        None => look::unknown("not_found", &message, Some(("Your servers", "rv mcp"))),
    }
    Ok(None)
}

/// Shows it in the place of the window until one of its keys is pressed that
/// does something. `None` when the person goes back.
pub(super) fn open(desk: &Desk<'_>, server: &Server) -> Option<char> {
    let about = About::read(desk, server);
    let mut keys = Vec::new();
    let mut foot = String::new();
    let mut key = |letter: char, says: &str| {
        keys.push(Key::Letter(letter));
        foot.push_str(&format!("{letter} {says}   "));
    };
    if about.trouble.is_some() {
        key('f', "fix");
    }
    if about.changes > 0 {
        key('c', "what is new");
    }
    key('t', "tools");
    key('w', "who has it");
    key('o', if server.on { "off" } else { "on" });
    key('x', "remove");
    foot.push_str("esc back");
    loop {
        match view(|| print(desk, server, &about), &foot, &keys) {
            Key::Letter('t') => tools::open(desk, server),
            Key::Letter(letter) => return Some(letter),
            _ => return None,
        }
    }
}

/// For a program: once, and what to type next.
pub(super) fn show(desk: &Desk<'_>, server: &Server) {
    let about = About::read(desk, server);
    print(desk, server, &about);
    let name = &server.name;
    if about.trouble.is_some() {
        look::next("Repair it", &format!("rv mcp fix {name}"));
    } else if about.changes > 0 {
        look::next("See what is new", &format!("rv mcp {name} changes"));
    } else {
        look::next("What it can do", &format!("rv mcp {name} tools"));
    }
}

/// What rv knows about a server at this moment.
struct About {
    trouble: Option<Trouble>,
    tools: Vec<offer::Tool>,
    /// How many things it says differently than before.
    changes: usize,
    last: Option<activity::Call>,
    week: Vec<(App, usize)>,
}

impl About {
    fn read(desk: &Desk<'_>, server: &Server) -> Self {
        let folder = desk.paths.servers();
        let catalog = offer::load(&folder, &server.name).ok().flatten();
        Self {
            trouble: activity::trouble(&folder, &server.name).filter(|_| server.on),
            changes: catalog.as_ref().map_or(0, |catalog| catalog.changes().len()),
            tools: catalog.map(|catalog| catalog.tools()).unwrap_or_default(),
            last: activity::last(&folder, &server.name),
            week: week(desk, &server.name),
        }
    }
}

/// Who used it how often in the last seven days, the most first.
fn week(desk: &Desk<'_>, name: &str) -> Vec<(App, usize)> {
    let since = Timestamp::now() - SignedDuration::from_hours(7 * 24);
    let mut by: Vec<(App, usize)> = Vec::new();
    for entry in Log::at(desk.paths.log()).entries().into_iter().flatten().flatten() {
        if entry.at < since {
            break;
        }
        if let Event::Served { app, server, .. } = entry.event
            && server == name
        {
            match by.iter_mut().find(|(known, _)| *known == app) {
                Some((_, count)) => *count += 1,
                None => by.push((app, 1)),
            }
        }
    }
    by.sort_by_key(|(_, count)| std::cmp::Reverse(*count));
    by
}

fn print(desk: &Desk<'_>, server: &Server, about: &About) {
    let (right, tone) = match &about.trouble {
        _ if !server.on => ("off", Tone::Grey),
        Some(_) => ("needs you", Tone::Amber),
        None => ("on", Tone::Green),
    };
    Header::new("mcp", right).tone(tone).print();
    let title = title(server);
    let does = known::same_as(&server.how).map_or("", |known| known.does);
    look::say(&format!("  {}  {}", bold(&title), grey(does)));
    look::blank();
    if let Some(why) = &about.trouble {
        look::result(Mark::Partly, &format!("{title} {}", said(why)), "");
        look::blank();
    }
    match &server.how {
        How::Address { .. } => {
            super::fact("Reaches", &format!("{} {}", place(&server.how), grey("and nowhere else")));
        }
        How::Program { .. } => {
            super::fact("Runs", &place(&server.how));
            let there = format!("on {}, outside any box", super::THIS_COMPUTER);
            super::fact("", &grey(&there));
        }
    }
    if server.signs_in {
        let since = look::short_date(server.signed_in.unwrap_or(server.added));
        super::fact("Sign-in", &format!("yours, since {since}  {}", grey("no agent sees it")));
    }
    let is_site = server.how.url().is_some();
    for key in &server.keys {
        let gets = if is_site { "sent only there, no agent sees it" } else { "it gets a stand-in" };
        super::fact("Key", &format!("{key}, in rv keys  {}", grey(gets)));
    }
    for own in &server.own {
        let gets = if is_site {
            "sent only there, no agent sees it"
        } else {
            "the program gets it as it is"
        };
        super::fact("Key", &format!("{own}  {}", grey(gets)));
    }
    let (_, more) = tools::sum(&about.tools);
    let count = about.tools.len();
    super::fact("Tools", &format!("{count}  {}", grey(&more)));
    let is_new = look::count(about.changes, "thing is", "things are");
    if about.changes > 0 {
        super::fact("", &look::paint(Tone::Amber, &format!("{is_new} new since you added it")));
    }
    super::fact("Who has it", &who::in_words(desk, server));
    super::fact("Last", &about.last.as_ref().map_or_else(|| "not used yet".to_owned(), last));
    let calls: usize = about.week.iter().map(|(_, count)| count).sum();
    if calls > 0 {
        let by: Vec<String> =
            about.week.iter().map(|(app, count)| format!("{} {count}", app.word())).collect();
        let calls = look::count(calls, "call", "calls");
        super::fact("Week", &format!("{calls}  {}", grey(&by.join(" · "))));
    }
}

/// `get issue  claude · 2m ago`
fn last(call: &activity::Call) -> String {
    let when = format!("{} · {}", call.app.word(), look::ago(call.at, Timestamp::now()));
    format!("{}  {}", tools::name_in_words(&call.tool), grey(&when))
}

/// `wants you to sign in`, after the name of a server.
pub(super) fn said(why: &Trouble) -> String {
    plain(&why.to_string()).trim_end_matches('.').to_owned()
}

/// `rv mcp linear --json`
pub(super) fn as_json(desk: &Desk<'_>, name: &str) -> Result<ExitCode> {
    let server = desk.servers().get(name)?;
    data(desk, &server);
    Ok(ExitCode::SUCCESS)
}

/// One object for a server. No key and no sign-in is in it.
pub(super) fn data(desk: &Desk<'_>, server: &Server) {
    let about = About::read(desk, server);
    let has = apps::with_rv(desk.paths).into_iter().filter(|app| server.is_on_for(*app));
    let calls: usize = about.week.iter().map(|(_, count)| count).sum();
    let tools: Vec<_> = about
        .tools
        .iter()
        .map(|tool| json!({"name": tool.name, "only_reads": tools::only_reads(tool)}))
        .collect();
    look::data(&log::escaped(&json!({
        "name": server.name,
        "title": title(server),
        "on": server.on,
        "reaches": place(&server.how),
        "is_program": server.how.url().is_none(),
        "keys": server.keys.iter().chain(&server.own).collect::<Vec<_>>(),
        "signs_in": server.signs_in,
        "agents": has.map(App::word).collect::<Vec<_>>(),
        "in_this_box": server.on
            && !matches!(desk.boxes().have(server), rv_mcp::InBoxes::Not(_)),
        "tools": tools,
        "trouble": about.trouble.as_ref().map(said),
        "changes": about.changes,
        "last_tool": about.last.as_ref().map(|call| &call.tool),
        "last_agent": about.last.as_ref().map(|call| call.app.word()),
        "last_at": about.last.as_ref().map(|call| call.at),
        "calls_this_week": calls,
    })));
}
