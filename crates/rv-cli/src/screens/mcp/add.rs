//! `rv mcp add`.
//!
//! Nothing is added before the server has answered: a failed sign-in or a
//! wrong key leaves nothing behind but the address, so that the same command
//! tries again.

use std::process::ExitCode;

use rv_core::{App, Error, Result};
use rv_hooks::wiring::servers::Theirs;
use rv_mcp::copied::{self, Draft};
use rv_mcp::servers::Before;
use rv_mcp::servers::{is_here as is_on_this_computer, is_name, tidy_name};
use rv_mcp::{Catalog, How, Offer, Server, activity, known, offer};

use super::connect::{Connected, Connecting, No};
use super::find::{self, Found, Meant, Origin, Values};
use super::{Desk, apps, during, names, pick, place, title, title_of, tools, who};
use crate::look::{self, Mark, Question, Tone, grey};
use crate::screens::boxed::THIS_COMPUTER;
use crate::screens::keys::in_store;
use crate::screens::keys::paste::notes;

/// As for every other error about something that is not there.
const NOT_FOUND: u8 = 2;

pub(super) fn add(desk: &Desk<'_>, what: &[String], name: Option<&str>) -> Result<ExitCode> {
    desk.person.is_here()?;
    let name = name.map(|name| tidy_name(name).ok_or_else(find::no_name)).transpose()?;
    if what.is_empty() && name.is_none() {
        return pick::pick(desk);
    }
    if name.is_none() && find::are_names(desk, what)? {
        return several(desk, what);
    }
    let mut what = what.to_vec();
    if name.is_none()
        && let [word] = what.as_mut_slice()
        && find::is_name(word)
        && find::by_name(desk, word)?.is_none()
        && known::closed(word).is_none()
        && let Some(near) = find::near(desk, word)?
    {
        let Some(right) = find::offers(desk, word, &near) else {
            desk.next("See what rv knows", "rv mcp add");
            return Ok(ExitCode::from(NOT_FOUND));
        };
        *word = right;
        look::blank();
    }
    look::header("mcp add", &desk.place());
    let meant = match (what.as_slice(), &name) {
        ([], name) => find::given(desk, name.as_deref())?,
        ([word], None) if find::is_name(word) => match find::by_name(desk, word)? {
            Some(meant) => Some(meant),
            None => return unknown(desk, word),
        },
        (words, name) => Some(Meant::New(Box::new(find::typed_out(words, name.as_deref())?))),
    };
    match meant {
        Some(meant) => one(desk, meant),
        None => Ok(nothing()),
    }
}

/// A name that says nothing to rv: its site shows how it is reached.
fn unknown(desk: &Desk<'_>, word: &str) -> Result<ExitCode> {
    if let Some(closed) = known::closed(word) {
        find::is_closed(closed.title);
        desk.next("See what rv knows", "rv mcp add");
        return Ok(ExitCode::FAILURE);
    }
    let name = word.to_lowercase();
    look::point(&format!(
        "{} isn't on rv's list. Its site shows an address or a setup.",
        look::bold(&name)
    ));
    look::blank();
    match find::given(desk, Some(&name))? {
        Some(meant) => one(desk, meant),
        None => Ok(nothing()),
    }
}

fn nothing() -> ExitCode {
    look::detail("Nothing was added.");
    ExitCode::SUCCESS
}

/// Adds one server, and says all about it.
pub(super) fn one(desk: &Desk<'_>, meant: Meant) -> Result<ExitCode> {
    let found = match meant {
        Meant::There(server) => return Ok(has_it(desk, &server)),
        Meant::New(found) => *found,
    };
    if let Some(there) = same(desk, &found)? {
        return Ok(has_it(desk, &there));
    }
    let (name, title) = (found.name.clone(), title_of(&found.name, &found.draft.how));
    look::say(&find::introduces(&found, &title));
    if !may_start(desk, &found)? {
        return Ok(nothing());
    }
    look::blank();
    let ready = match get(desk, found)? {
        Ok(ready) => ready,
        Err(why) => return Ok(failed(desk, &why, &name, &title)),
    };
    let (sum, more) = tools::sum(&ready.offer.tools);
    look::result(Mark::Done, &sum, &more);
    let note = ready.kept(desk)?;
    let placed = give(desk, "Giving it to your agents", std::slice::from_ref(&ready))?;
    if placed.has_nobody() {
        return Ok(kept_for_nobody(&title));
    }
    look::success(&format!("{title} is ready"), &note);
    look::blank();
    if let Some(shared) = ready.shared_key() {
        super::fact("Key", &shared);
    }
    who::tell(desk, &[&ready.server]);
    if ready.is_of_project {
        look::detail(".mcp.json still has it, for the others who work here.");
    }
    apps::tell(&placed, desk.person);
    desk.next("What it can do", &format!("rv mcp {name}"));
    Ok(placed.code())
}

/// Adds them one after the other. One that fails does not stop the others.
fn several(desk: &Desk<'_>, words: &[String]) -> Result<ExitCode> {
    let mut all = Vec::new();
    for word in words {
        if let Some(closed) = known::closed(word) {
            find::is_closed(closed.title);
            continue;
        }
        let word = match find::by_name(desk, word)? {
            Some(_) => word.clone(),
            None => match find::near(desk, word)? {
                Some(near) => match find::offers(desk, word, &near) {
                    Some(right) => right,
                    None => continue,
                },
                None => continue,
            },
        };
        all.extend(find::by_name(desk, &word)?);
    }
    look::header("mcp add", &desk.place());
    together(desk, all, &format!("rv mcp add {}", words.join(" ")))
}

/// Adds those that a person chose, with one line for each. `again` is what to
/// type when none of them worked.
pub(super) fn together(desk: &Desk<'_>, all: Vec<Meant>, again: &str) -> Result<ExitCode> {
    let (mut ready, mut left): (Vec<Ready>, Vec<String>) = (Vec::new(), Vec::new());
    let mut had = 0;
    for meant in all {
        let found = match meant {
            Meant::There(server) => {
                look::result(Mark::On, &title(&server), "your agents have it already");
                had += 1;
                continue;
            }
            Meant::New(found) => *found,
        };
        if let Some(there) = same(desk, &found)? {
            look::result(Mark::On, &title(&there), "your agents have it already");
            had += 1;
            continue;
        }
        let title = title_of(&found.name, &found.draft.how);
        if found.is_unchecked() {
            look::say(&find::introduces(&found, &title));
            if !may_start(desk, &found)? {
                left.push(title);
                continue;
            }
        }
        match get(desk, found)? {
            Ok(one) => {
                let (sum, _) = tools::sum(&one.offer.tools);
                look::result(Mark::Done, &title, &notes(&[&sum, &one.kept(desk)?]));
                ready.push(one);
            }
            Err(why) => {
                says_why(&why, &title);
                left.push(title);
            }
        }
    }
    if ready.is_empty() {
        look::blank();
        if had == 0 || !left.is_empty() {
            look::detail("Nothing was added.");
            desk.next("Try again", again);
            return Ok(ExitCode::FAILURE);
        }
        desk.next("Your servers", "rv mcp");
        return Ok(ExitCode::SUCCESS);
    }
    look::blank();
    let placed = give(desk, "Giving them to your agents", &ready)?;
    let titles: Vec<String> = ready.iter().map(|one| title(&one.server)).collect();
    if placed.has_nobody() {
        return Ok(kept_for_nobody(&look::and(&titles)));
    }
    let count: usize = ready.iter().map(|one| one.offer.tools.len()).sum();
    let done = match titles.len() {
        1 => format!("{} is ready", look::and(&titles)),
        2 => format!("{} are ready", look::and(&titles)),
        many => format!("{many} servers are in every agent"),
    };
    look::success(&done, &look::count(count, "tool", "tools"));
    look::blank();
    who::tell(desk, &ready.iter().map(|one| &one.server).collect::<Vec<_>>());
    if !left.is_empty() {
        super::fact("Left out", &look::and(&left));
    }
    apps::tell(&placed, desk.person);
    desk.next("Your servers", "rv mcp");
    Ok(if left.is_empty() { placed.code() } else { ExitCode::FAILURE })
}

fn kept_for_nobody(title: &str) -> ExitCode {
    look::result(Mark::Partly, &format!("rv keeps {title}"), "");
    look::detail(&apps::nobody().to_string());
    ExitCode::SUCCESS
}

fn has_it(desk: &Desk<'_>, server: &Server) -> ExitCode {
    let (name, title) = (&server.name, title(server));
    if server.on {
        look::result(Mark::On, &format!("Your agents already have {title}"), "");
        desk.next("More about it", &format!("rv mcp {name}"));
    } else {
        look::result(Mark::Off, &format!("rv has {title}, and it is off"), "");
        desk.next("Turn it on", &format!("rv mcp {name} on"));
    }
    ExitCode::SUCCESS
}

/// The one in rv that is reached the same way.
pub(super) fn same(desk: &Desk<'_>, found: &Found) -> Result<Option<Server>> {
    Ok(desk.servers().all()?.into_iter().find(|server| server.how == found.draft.how))
}

/// Whether to go on. A program that somebody else wrote down is started only
/// after a yes.
pub(super) fn may_start(desk: &Desk<'_>, found: &Found) -> Result<bool> {
    check_address(&found.draft.how)?;
    let name = &found.name;
    if desk.servers().all()?.iter().any(|server| server.name == *name) || !is_name(name) {
        return Err(Error::NotHere(format!(
            "rv has another server called {name}. Give this one a name of its own: \
             {} mcp add --name …",
            rv_core::paths::COMMAND_NAME
        )));
    }
    if !found.is_unchecked() || found.draft.how.url().is_some() {
        return Ok(true);
    }
    let whose = match found.origin {
        Origin::Project => "Somebody wrote it into .mcp.json here. rv has not checked it.",
        _ => "rv has not checked who made it.",
    };
    look::blank();
    let runs = format!("It runs on {THIS_COMPUTER}, outside any box, with your rights.");
    look::bar(Tone::Amber, &runs, "", whose);
    look::blank();
    Ok(desk.person.agrees(&Question::no("Start it for your agents?")))
}

/// A key or a sign-in in plain `http` is anyone's on the way.
pub(super) fn check_address(how: &How) -> Result<()> {
    match how.url() {
        Some(url) if !url.starts_with("https://") && !is_on_this_computer(url) => {
            Err(Error::NotHere(format!(
                "{} is not on this computer and has no https, so anyone on the way could read \
                 along.",
                place(how)
            )))
        }
        _ => Ok(()),
    }
}

/// A server that answered, and is about to be given to every agent.
pub(super) struct Ready {
    pub(super) server: Server,
    pub(super) offer: Offer,
    /// The same server in the apps' own lists.
    pub(super) taken: Vec<(App, Theirs)>,
    pub(super) is_wiped: bool,
    pub(super) is_of_project: bool,
}

impl Ready {
    /// Where its key or sign-in is now.
    fn kept(&self, desk: &Desk<'_>) -> Result<String> {
        let server = &self.server;
        if server.keys.is_empty() && server.own.is_empty() && !server.signs_in {
            return Ok(String::new());
        }
        let there = in_store(&*desk.vault().store()?);
        if server.signs_in {
            return Ok(format!("sign-in {there}, no agent sees it"));
        }
        let had: Vec<App> = server.before.iter().map(|before| before.app).collect();
        if !had.is_empty() {
            return Ok(format!("its key is out of {} and {there}", names(&had)));
        }
        let wiped = if self.is_wiped { "clipboard emptied" } else { "" };
        Ok(notes(&[&format!("key {there}"), wiped]))
    }

    /// `GITHUB_TOKEN  only GitHub gets it, and it is in rv keys too`
    fn shared_key(&self) -> Option<String> {
        let key = self.server.keys.first()?;
        let whose = title(&self.server);
        let gets = match self.server.how.url() {
            Some(_) => format!("only {whose} gets it, and it is in rv keys too"),
            None => "the program gets a stand-in, and the key is in rv keys".to_owned(),
        };
        Some(format!("{key}  {}", grey(&gets)))
    }
}

/// Talks to a new server for the first time.
fn get(desk: &Desk<'_>, found: Found) -> Result<Result<Ready, No>> {
    let Found { name, draft, origin, signs_in } = found;
    let mut server = Server::new(&name, draft.how.clone());
    server.signs_in = signs_in;
    if server.how.url().is_none() {
        server.path = std::env::var("PATH").ok();
    }
    // From here on its name alone brings it back.
    let given = draft.secrets.iter().map(|(name, _)| name);
    let wanted = given.chain(&draft.missing).cloned().collect();
    desk.servers().remember(&Server { own: wanted, ..server.clone() })?;

    let connecting = Connecting::new(desk);
    let given = draft.secrets.clone();
    let Some(values) = connecting.values(&mut server, given, &draft.missing, &origin)? else {
        return Ok(Err(No::GaveUp));
    };
    let taken = same_in_apps(&draft, &values, apps::own_lists(desk.paths));
    server.before = taken.iter().map(|(_, _, before)| before.clone()).collect();
    let taken = taken.into_iter().map(|(app, one, _)| (app, one)).collect();
    let is_of_project = matches!(origin, Origin::Project);
    let connected = connecting.connect(server, values)?;
    Ok(connected.map(|Connected { server, offer, is_wiped }| Ready {
        server,
        offer,
        taken,
        is_wiped,
        is_of_project,
    }))
}

/// Says why one is not there, unless the person has read it.
fn says_why(why: &No, title: &str) {
    if let Some(words) = why.in_words(title) {
        look::result(Mark::Stopped, &words, "");
    }
}

fn failed(desk: &Desk<'_>, why: &No, name: &str, title: &str) -> ExitCode {
    says_why(why, title);
    if let No::Trouble(_) = why
        && let Some(known) = known::find(name).filter(|known| !known.hint.is_empty())
    {
        look::point(known.hint);
    }
    look::detail("Nothing was added.");
    desk.next("Try again", &format!("rv mcp add {name}"));
    ExitCode::FAILURE
}

/// The same server in the apps' own lists, which rv has for them from now on.
/// Only an entry whose every secret rv holds can be given back as it was.
pub(super) fn same_in_apps(
    draft: &Draft,
    values: &Values,
    own: Vec<(App, Theirs)>,
) -> Vec<(App, Theirs, Before)> {
    let is_held =
        |value: &rv_keys::Value| values.iter().any(|(_, known)| known.expose() == value.expose());
    let same = own.into_iter().filter_map(|(app, one)| {
        let theirs = copied::entry(Some(&one.name), &one.entry)?;
        let is_same = super::own::has_all_of(&draft.how, &theirs.how)
            && theirs.secrets.iter().all(|(_, v)| is_held(v));
        is_same.then(|| {
            let entry = copied::hide(&one.entry, values);
            let before = Before { app, file: one.file.clone(), name: one.name.clone(), entry };
            (app, one, before)
        })
    });
    same.collect()
}

/// They work: writes them down and gives them to every app.
pub(super) fn give(desk: &Desk<'_>, doing: &str, all: &[Ready]) -> Result<apps::Placed> {
    during(doing, || {
        let folder = desk.paths.servers();
        for one in all {
            let name = &one.server.name;
            offer::save(&folder, name, &Catalog::new(one.offer.clone()))?;
            activity::works(&folder, name);
            desk.servers().put(&one.server)?;
        }
        let taken: Vec<_> = all.iter().flat_map(|one| one.taken.clone()).collect();
        Ok(apps::place(desk.paths, &taken))
    })
}
