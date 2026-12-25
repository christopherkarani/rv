//! `rv mcp`, and `rv mcp linear`.

use std::path::Path;
use std::process::ExitCode;

use jiff::Timestamp;
use jiff::tz::TimeZone;
use rv_core::{App, Paths, Result};
use rv_log::{Event, Log};
use rv_mcp::copied;
use rv_mcp::servers::unknown;
use rv_mcp::{How, InBoxes, Server, Trouble, activity, known, offer};

use super::{Boxes, Person, apps, could, names, place, servers, some};
use crate::look::{
    self, Header, Key, List, Mark, Row, SPINNER, Tone, ago, beside, grey, pad, paint, plain,
};

/// Every server, and what it did last. For a person the list stays open.
pub(super) fn all(paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    let all = servers(paths).all()?;
    let own = only_in_apps(&all, paths);
    if all.is_empty() {
        look::header("mcp", "");
        look::result(Mark::Off, "No servers yet", "");
        look::detail("One that you add here works in every agent, and no agent sees its key.");
        tell_of_their_own(&own);
        let first = own.first().map_or("linear", |(name, _)| name);
        look::next("Add one", &format!("rv mcp add {first}"));
        return Ok(ExitCode::SUCCESS);
    }
    let folder = paths.servers();
    let broken =
        all.iter().find(|one| one.on && activity::trouble(&folder, &one.name).is_some()).cloned();
    let tone = if broken.is_some() { Tone::Amber } else { Tone::Green };
    Header::new("mcp", &whose(&all, paths)).tone(tone).print();
    if !crate::person::is_here() {
        rows(&all, &folder).iter().for_each(|row| look::say(&row.text));
        tell_of_their_own(&own);
        point_on(broken.as_ref().or(all.first()), broken.is_some());
        return Ok(ExitCode::SUCCESS);
    }
    opened(&all, &own, broken.as_ref(), paths, person)
}

/// The list while it is open, and what the person opens from it.
pub(super) fn opened(
    all: &[Server],
    own: &[(String, Vec<App>)],
    broken: Option<&Server>,
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    let folder = paths.servers();
    let mut list = List::new(rows(all, &folder), "↑↓ move   ⏎ open   a add   x remove   esc");
    let keys = [Key::Enter, Key::Letter('a'), Key::Letter('x')];
    let (at, key) = list.watch(&keys, &|_| Vec::new(), Some(&|| rows(all, &folder)));
    let Some(server) = all.get(at).filter(|_| key != Key::Leave) else {
        list.leave();
        tell_of_their_own(own);
        point_on(broken.or(all.get(at)), broken.is_some());
        return Ok(ExitCode::SUCCESS);
    };
    list.leave();
    look::blank();
    match key {
        Key::Letter('a') => {
            let ask = format!("Which server?  {}", look::grey("such as linear, or its address"));
            let Some(what) = look::words(&ask) else { return Ok(super::change::unchanged()) };
            look::blank();
            let what: Vec<String> = what.split_whitespace().map(str::to_owned).collect();
            super::add::add(&what, None, paths, person)
        }
        Key::Letter(_) => super::change::remove(Some(&server.name), paths, person),
        _ => one(&server.name, paths),
    }
}

/// `5 on · every agent and box`
fn whose(all: &[Server], paths: &Paths) -> String {
    let boxes = Boxes::here(paths);
    let on: Vec<&Server> = all.iter().filter(|server| server.on).collect();
    if on.is_empty() {
        return "none on".to_owned();
    }
    let is_everywhere = on.iter().all(|one| !matches!(boxes.have(one), InBoxes::Not(_)));
    format!("{} on · every agent{}", on.len(), if is_everywhere { " and box" } else { "" })
}

fn point_on(server: Option<&Server>, is_broken: bool) {
    match server {
        Some(server) if is_broken => {
            look::next("Repair it", &format!("rv mcp fix {}", server.name));
        }
        Some(server) => look::next("Open one", &format!("rv mcp {}", server.name)),
        None => {}
    }
}

/// `  ● playwright     claude   take screenshot                    2m ago`
fn rows(all: &[Server], folder: &Path) -> Vec<Row> {
    let now = Timestamp::now();
    let going = activity::now(folder);
    let wide = all.iter().map(|one| one.name.chars().count()).max().unwrap_or(0).clamp(8, 20) + 2;
    let row = |server: &Server| {
        let name = &server.name;
        let start = |mark: &str, name: &str| format!("  {mark} {}", pad(name, wide));
        if !server.on {
            let line = start(&Mark::Off.to_string(), &grey(name));
            return Row::new(format!("{line}{}", grey("off")));
        }
        if let Some(why) = activity::trouble(folder, name) {
            let line = start(&Mark::Partly.to_string(), name);
            return Row::new(format!("{line}{}", paint(Tone::Amber, &said(&why))));
        }
        let changes = offer::load(folder, name).ok().flatten().map_or(0, |c| c.changes().len());
        let changes = match changes {
            0 => String::new(),
            _ => {
                let count = look::count(changes, "change", "changes");
                format!("{}{}", grey(" · "), paint(Tone::Amber, &format!("{count} to look at")))
            }
        };
        let running = going.iter().find(|call| call.server == *name);
        let Some(call) = running.cloned().or_else(|| activity::last(folder, name)) else {
            let line = start(&Mark::On.to_string(), name);
            return Row::new(format!("{line}{}{changes}", grey("not used yet")));
        };
        let (mark, when) = match running {
            Some(_) => (SPINNER.to_string(), look::green("now")),
            None => (Mark::On.to_string(), grey(&ago(call.at, now))),
        };
        let did = format!("{}{}{changes}", pad(call.app.word(), 9), grey(&in_words(&call.tool)));
        Row::new(beside(&format!("{}{did}", start(&mark, name)), &when))
    };
    all.iter().map(row).collect()
}

/// `wants you to sign in`, after the name of a server.
fn said(why: &Trouble) -> String {
    plain(&why.to_string()).trim_end_matches('.').to_owned()
}

/// `take screenshot` for `take_screenshot`.
fn in_words(tool: &str) -> String {
    plain(tool).replace(['_', '-'], " ")
}

/// Servers that only some app has, by name, and the apps.
fn only_in_apps(all: &[Server], paths: &Paths) -> Vec<(String, Vec<App>)> {
    let mut own: Vec<(String, Vec<App>)> = Vec::new();
    for (app, one) in apps::own_lists(paths) {
        let Some(draft) = copied::entry(Some(&one.name), &one.entry) else { continue };
        if all.iter().any(|server| server.how == draft.how) {
            continue;
        }
        let name = draft.called().unwrap_or_else(|| plain(&one.name));
        match own.iter_mut().find(|(known, _)| *known == name) {
            Some((_, apps)) if apps.contains(&app) => {}
            Some((_, apps)) => apps.push(app),
            None => own.push((name, vec![app])),
        }
    }
    own
}

fn tell_of_their_own(own: &[(String, Vec<App>)]) {
    for (at, (name, apps)) in own.iter().enumerate() {
        if at == 0 {
            look::blank();
        }
        look::detail(&format!("{name} is only in {}.", names(apps)));
    }
}

/// What it was used for since midnight.
#[derive(Debug, Default)]
pub(super) struct Today {
    pub(super) count: usize,
    /// Who used it, the last one first.
    pub(super) by: Vec<App>,
    pub(super) last: Option<Timestamp>,
}

impl Today {
    pub(super) fn of(name: &str, paths: &Paths) -> Self {
        let mut today = Self::default();
        let midnight = Timestamp::now().to_zoned_datetime(TimeZone::system()).start_of_day();
        let Ok(midnight) = midnight.map(|day| day.timestamp()) else { return today };
        for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
            if entry.at < midnight {
                break;
            }
            if let Event::Served { app, server, .. } = entry.event
                && server == name
            {
                today.count += 1;
                today.last.get_or_insert(entry.at);
                if !today.by.contains(&app) {
                    today.by.push(app);
                }
            }
        }
        today
    }

    /// `claude used it 9 times today, last at 14:02.`
    pub(super) fn in_words(&self) -> String {
        let Some(last) = self.last else { return "Nobody used it today.".to_owned() };
        let by: Vec<String> = self.by.iter().map(|app| app.word().to_owned()).collect();
        let (by, last) = (look::and(&by), look::clock(last));
        match self.count {
            1 => format!("{by} used it once today, at {last}."),
            count => format!("{by} used it {count} times today, last at {last}."),
        }
    }
}

/// One server: what it is, what it reaches, and who has it.
pub(super) fn one(name: &str, paths: &Paths) -> Result<ExitCode> {
    let all = servers(paths).all()?;
    let named = all.iter().find(|server| server.name.eq_ignore_ascii_case(name));
    let server = named.ok_or_else(|| unknown(name))?;
    let name = &server.name;
    let folder = paths.servers();
    let trouble = activity::trouble(&folder, name).filter(|_| server.on);
    let (right, tone) = match &trouble {
        _ if !server.on => ("off", Tone::Grey),
        Some(_) => ("needs you", Tone::Amber),
        None => ("on", Tone::Green),
    };
    Header::new(&format!("mcp {name}"), right).tone(tone).print();
    if let Some(why) = &trouble {
        look::result(Mark::Partly, &format!("{name} {}", said(why)), "");
        look::blank();
    }
    let catalog = offer::load(&folder, name).ok().flatten();
    if let Some(known) = known::same_as(&server.how) {
        look::fact("Does", known.does);
    }
    match &server.how {
        How::Address { .. } => look::fact("Reaches", &place(&server.how)),
        How::Program { .. } => {
            look::fact("Runs", &place(&server.how));
            look::fact("", &grey(&format!("on {}, outside any box", super::THIS_COMPUTER)));
        }
    }
    if server.signs_in {
        look::fact("Sign-in", &format!("kept by rv {}", grey("· no agent sees it")));
    }
    for key in &server.keys {
        let gets = grey("· the server gets a stand-in");
        look::fact("Key", &format!("{key}, in rv keys {gets}"));
    }
    for own in &server.own {
        let gets = match server.how.url() {
            Some(_) => "· sent only there, no agent sees it",
            None => "· the program gets it as it is",
        };
        look::fact("Key", &format!("{own} {}", grey(gets)));
    }
    if let Some(catalog) = &catalog {
        let tools = catalog.tools();
        let some: Vec<String> = tools.iter().take(4).map(|tool| in_words(&tool.name)).collect();
        let more = tools.len().saturating_sub(some.len());
        let more = if more > 0 { grey(&format!(" · {more} more")) } else { String::new() };
        look::fact("Tools", &format!("{}{more}", some.join(" · ")));
    }
    let boxes = Boxes::here(paths);
    let in_boxes = has_it(server, &boxes, paths);
    let today = Today::of(name, paths);
    look::fact(
        "Today",
        &match today.count {
            0 => "nothing yet".to_owned(),
            count => {
                let calls = look::count(count, "call", "calls");
                format!("{calls} {}", grey(&format!("· {}", some(&today.by))))
            }
        },
    );

    let changes = catalog.map_or(0, |catalog| catalog.changes().len());
    let turn = if server.on { ("Turn it off", "off") } else { ("Turn it on", "on") };
    if trouble.is_some() {
        look::next("Repair it", &format!("rv mcp fix {name}"));
    } else if changes > 0 {
        let what = look::count(changes, "change", "changes");
        look::next(&format!("See {what} in what it says"), &format!("rv mcp {name} changes"));
    } else {
        look::next(turn.0, &format!("rv mcp {name} {}", turn.1));
    }
    if let (Some(InBoxes::Not(_)), Some(_)) = (in_boxes, &boxes.project) {
        look::say(&look::way("Let this box have it", &format!("rv mcp {name} on box")));
    }
    look::say(&look::way("Take it from every agent", &format!("rv mcp remove {name}")));
    Ok(ExitCode::SUCCESS)
}

/// Says which apps and boxes have it, and tells about the boxes when it is on.
fn has_it(server: &Server, boxes: &Boxes, paths: &Paths) -> Option<InBoxes> {
    let has: Vec<App> =
        apps::with_rv(paths).into_iter().filter(|app| server.is_on_for(*app)).collect();
    look::fact("Has it", &if has.is_empty() { "nobody".to_owned() } else { some(&has) });
    if !server.on {
        return None;
    }
    let there = boxes.have(server);
    let called = boxes.called(paths);
    match there {
        InBoxes::Through => look::fact("", &called),
        InBoxes::Inside => {
            look::fact(
                "",
                &format!("{called} {}", grey("· it runs in there, on the box's browser")),
            );
        }
        InBoxes::Not(reach) => {
            let is_chosen = boxes.project.as_ref().is_some_and(|at| server.boxes.contains_key(at));
            let why = if is_chosen { "as you said".to_owned() } else { could(reach) };
            let there = match &boxes.project {
                Some(at) => format!("not in {}", look::place(at, paths.home())),
                None => "none".to_owned(),
            };
            look::fact("Boxes", &format!("{there} {}", grey(&format!("· {why}"))));
        }
    }
    Some(there)
}
