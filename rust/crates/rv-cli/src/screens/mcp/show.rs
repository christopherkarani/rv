//! `rv mcp`, and `rv mcp linear`.

use std::process::ExitCode;

use jiff::Timestamp;
use jiff::tz::TimeZone;
use rv_core::{App, Paths, Result};
use rv_log::{Event, Log};
use rv_mcp::copied;
use rv_mcp::servers::unknown;
use rv_mcp::{How, Server, activity, known, offer};

use super::{apps, names, place, servers};
use crate::look::{self, Item, Mark, ago, plain};

/// Every server, and what it did last.
pub(super) fn all(paths: &Paths) -> Result<ExitCode> {
    let all = servers(paths).all()?;
    let own = only_in_apps(&all, paths);
    look::header("mcp");
    if all.is_empty() {
        look::result(Mark::Off, "No servers yet");
        look::detail("One that you add here works in every agent, and no agent sees its key.");
        tell_of_their_own(&own);
        let first = own.first().map_or("linear", |(name, _)| name);
        look::next("Add one:", &format!("rv mcp add {first}"));
        return Ok(ExitCode::SUCCESS);
    }
    let (folder, now) = (paths.servers(), Timestamp::now());
    let going = activity::now(&folder);
    let mut broken = None;
    let items: Vec<Item> = all
        .iter()
        .map(|server| {
            let name = &server.name;
            let running = going.iter().find(|call| call.server == *name);
            let last = running.cloned().or_else(|| activity::last(&folder, name));
            let trouble = activity::trouble(&folder, name).filter(|_| server.on);
            if broken.is_none() && trouble.is_some() {
                broken = Some(name.clone());
            }
            let changes =
                offer::load(&folder, name).ok().flatten().map_or(0, |c| c.changes().len());
            let when = match (&last, running) {
                (_, Some(_)) => "now".to_owned(),
                (Some(call), None) => ago(call.at, now),
                (None, None) => String::new(),
            };
            Item {
                mark: match (server.on, &trouble) {
                    (false, _) => Mark::Off,
                    (true, Some(_)) => Mark::Partly,
                    (true, None) => Mark::Done,
                },
                id: name.clone(),
                when,
                who: last.as_ref().map_or("", |call| call.app.name()),
                text: match (&trouble, &last) {
                    _ if !server.on => "off".to_owned(),
                    (Some(why), _) => plain(&why.to_string()),
                    (None, Some(call)) => in_words(&call.tool),
                    (None, None) => "not used yet".to_owned(),
                },
                under: (changes > 0 && server.on).then(|| {
                    format!("{} for you to look at", look::count(changes, "change", "changes"))
                }),
                quiet: !server.on,
            }
        })
        .collect();
    look::list(&items);
    tell_of_their_own(&own);
    match (broken, all.first()) {
        (Some(name), _) => look::next("Repair it:", &format!("rv mcp fix {name}")),
        (None, Some(server)) => look::next("Open one:", &format!("rv mcp {}", server.name)),
        (None, None) => {}
    }
    Ok(ExitCode::SUCCESS)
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
            anstream::println!();
        }
        look::detail(&format!("{name} is only in {}.", names(apps)));
    }
}

/// How often it was used since midnight, and by whom.
pub(super) fn used_today(name: &str, paths: &Paths) -> (usize, Vec<App>) {
    let midnight = Timestamp::now().to_zoned_datetime(TimeZone::system()).start_of_day();
    let Ok(midnight) = midnight.map(|day| day.timestamp()) else { return (0, Vec::new()) };
    let (mut count, mut apps) = (0, Vec::new());
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        if entry.at < midnight {
            break;
        }
        if let Event::Served { app, server, .. } = entry.event
            && server == name
        {
            count += 1;
            if !apps.contains(&app) {
                apps.push(app);
            }
        }
    }
    (count, apps)
}

/// One server: what it is, what it reaches, and who has it.
pub(super) fn one(name: &str, paths: &Paths) -> Result<ExitCode> {
    let all = servers(paths).all()?;
    let named = all.iter().find(|server| server.name.eq_ignore_ascii_case(name));
    let server = named.ok_or_else(|| unknown(name))?;
    let name = &server.name;
    let folder = paths.servers();
    look::header(&format!("mcp {name}"));
    let trouble = activity::trouble(&folder, name).filter(|_| server.on);
    match &trouble {
        _ if !server.on => look::result(Mark::Off, "Off"),
        Some(why) => look::result(Mark::Partly, &format!("{name} {}", plain(&why.to_string()))),
        None => look::done("On"),
    }
    anstream::println!();
    let catalog = offer::load(&folder, name).ok().flatten();
    if let Some(known) = known::same_as(&server.how) {
        look::row("Does", known.does);
    }
    match &server.how {
        How::Address { .. } => look::row("Reaches", &place(&server.how)),
        How::Program { .. } => {
            look::row("Runs", &place(&server.how));
            look::row("", "on this computer, outside any box");
        }
    }
    if server.signs_in {
        look::row("Sign-in", "kept by rv, never shown to an agent");
    }
    for key in &server.keys {
        look::row("Key", &format!("{key}, in rv keys · the server gets a stand-in"));
    }
    for own in &server.own {
        let gets = match server.how.url() {
            Some(_) => "sent only there, never shown to an agent",
            None => "the program gets it as it is",
        };
        look::row("Key", &format!("{own} · {gets}"));
    }
    if let Some(catalog) = &catalog {
        let tools = catalog.tools();
        let some: Vec<String> = tools.iter().take(4).map(|tool| in_words(&tool.name)).collect();
        let more = tools.len().saturating_sub(some.len());
        let more = if more > 0 { format!(" · {more} more") } else { String::new() };
        look::row("Tools", &format!("{}{more}", some.join(" · ")));
    }
    let has: Vec<App> =
        apps::with_rv(paths).into_iter().filter(|app| server.is_on_for(*app)).collect();
    look::row("Has it", &if has.is_empty() { "nobody".to_owned() } else { names(&has) });
    let (count, by) = used_today(name, paths);
    let today = match count {
        0 => "nothing yet".to_owned(),
        _ => format!("{} · {}", look::count(count, "call", "calls"), names(&by)),
    };
    look::row("Today", &today);

    let changes = catalog.map_or(0, |catalog| catalog.changes().len());
    match (&trouble, server.on) {
        (Some(_), _) => look::next("Repair it:", &format!("rv mcp fix {name}")),
        (None, _) if changes > 0 => {
            let what = look::count(changes, "change", "changes");
            look::next(&format!("See {what} in what it says:"), &format!("rv mcp {name} changes"));
        }
        (None, true) => look::next("Turn it off:", &format!("rv mcp {name} off")),
        (None, false) => look::next("Turn it on:", &format!("rv mcp {name} on")),
    }
    Ok(ExitCode::SUCCESS)
}
