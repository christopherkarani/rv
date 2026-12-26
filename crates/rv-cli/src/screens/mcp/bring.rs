//! For `rv setup`: the servers that the apps have and rv does not, brought
//! into rv together.
//!
//! Each server is asked what it can do, eight at a time. Those that want a
//! sign-in open their pages three at a time, and each comes in as the
//! person finishes. One that does not answer, or is not signed in to, stays
//! in its app as it was. Nothing is kept of a server that did not answer.

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::{Paths, Result};
use rv_mcp::known::{self, Needs};
use rv_mcp::{Around, How, Offer, Server, Stop, Trouble, Vault};

use super::add::{self, Ready};
use super::find::{Found, Origin, Values};
use super::own::{self, From, Own};
use super::{AtTheTerminal, Desk, apps, names};
use crate::look::{self, Key, Mark, Stage, Tick};
use crate::screens::boxed::THIS_COMPUTER;

/// Servers asked at the same time.
const ASKED: usize = 8;
/// Sign-in pages open at the same time.
const SIGN_INS: usize = 3;
/// More than this, and the servers are one counting row.
const ROWS: usize = 8;
/// How long a person has to sign in.
const TO_SIGN_IN: Duration = Duration::from_secs(5 * 60);
/// Past this many tools, agents other than Claude and Codex get two.
const GATEWAY: usize = 40;

/// What the apps have and rv does not.
pub(in crate::screens) struct Offered {
    pub(in crate::screens) ticks: Vec<Tick>,
    /// A note for each place in a long list.
    pub(in crate::screens) places: Vec<(String, String)>,
    /// What each row is, the same from one setup to the next.
    pub(in crate::screens) ids: Vec<String>,
    found: Vec<Own>,
}

impl Offered {
    /// Keeps only the rows whose id is new.
    pub(in crate::screens) fn only_new(&mut self, is_new: impl Fn(&str) -> bool) {
        let rows = std::mem::take(&mut self.ticks).into_iter();
        let all = rows.zip(std::mem::take(&mut self.ids)).zip(std::mem::take(&mut self.found));
        for ((tick, id), one) in all.filter(|((_, id), _)| is_new(id)) {
            self.ticks.push(tick);
            self.ids.push(id);
            self.found.push(one);
        }
    }
}

/// What came of it.
#[derive(Debug, Default)]
pub(in crate::screens) struct Brought {
    /// The titles of those that every agent has now.
    pub(in crate::screens) shared: Vec<String>,
    pub(in crate::screens) tools: usize,
    pub(in crate::screens) left: Vec<Left>,
    /// Whether the person left during the sign-ins.
    pub(in crate::screens) is_stopped: bool,
}

/// One that stays where it was.
#[derive(Debug)]
pub(in crate::screens) struct Left {
    pub(in crate::screens) title: String,
    /// What to type for it: `notion`.
    pub(in crate::screens) name: String,
    pub(in crate::screens) why: Why,
    /// `Claude and Cursor`
    pub(in crate::screens) apps: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::screens) enum Why {
    NotSignedIn,
    NoAnswer(String),
    WantsKey,
    /// The person did not let it start.
    NotStarted,
}

/// The apps' servers that rv does not have, the apps' first.
pub(in crate::screens) fn offers(paths: &Paths, here: PathBuf) -> Result<Offered> {
    let desk = Desk::new(paths, &AtTheTerminal, here);
    let all = desk.servers().all()?;
    let found = own::outside(&desk, &all);
    let mut ticks = Vec::new();
    let mut ids = Vec::new();
    for one in &found {
        let known = known::same_as(&one.draft.how);
        let signs_in = known.is_some_and(|known| known.needs == Needs::SignIn);
        let (note, on, place) = match &one.from {
            From::Project(file) => {
                let file = desk.called(file);
                (format!("{file} · look before you add it"), false, "From projects".to_owned())
            }
            From::Apps(those) => {
                let first = those.first().map_or_else(String::new, |app| app.name().to_owned());
                let note = if one.draft.off {
                    format!("off in {}", names(those))
                } else if one.has_open_key() {
                    format!("{} · its key is in plain text there", names(those))
                } else if signs_in {
                    format!("{} · you sign in once", names(those))
                } else if one.draft.how.url().is_none() {
                    format!("{} · runs on {THIS_COMPUTER}", names(those))
                } else {
                    names(those)
                };
                (note, !one.draft.off, format!("In {first}"))
            }
        };
        ids.push(format!("{}@{}", one.name, super::find::kind_and_place(&one.draft.how)));
        ticks.push(Tick { name: one.title(), note, on, place });
    }
    let places = notes(&found, &ticks);
    Ok(Offered { ticks, places, ids, found })
}

/// `12 want a sign-in`: what a long list says beside each place.
fn notes(found: &[Own], ticks: &[Tick]) -> Vec<(String, String)> {
    let mut notes: Vec<(String, usize, usize, usize)> = Vec::new();
    for (one, tick) in found.iter().zip(ticks) {
        let at = match notes.iter().position(|(place, ..)| *place == tick.place) {
            Some(at) => at,
            None => {
                notes.push((tick.place.clone(), 0, 0, 0));
                notes.len() - 1
            }
        };
        let Some((_, sign_in, open, off)) = notes.get_mut(at) else { continue };
        let known = known::same_as(&one.draft.how);
        *sign_in += usize::from(known.is_some_and(|known| known.needs == Needs::SignIn));
        *open += usize::from(one.has_open_key());
        *off += usize::from(one.draft.off);
    }
    let said = notes.into_iter().map(|(place, sign_in, open, off)| {
        let mut parts = Vec::new();
        if place == "From projects" {
            parts.push("look first".to_owned());
        }
        if sign_in > 0 {
            parts.push(format!(
                "{sign_in} {} a sign-in",
                if sign_in == 1 { "wants" } else { "want" }
            ));
        }
        if open > 0 {
            parts.push(look::count(open, "key in plain text there", "keys in plain text there"));
        }
        if off > 0 {
            parts.push(format!("{off} {} off there", if off == 1 { "is" } else { "are" }));
        }
        (place, parts.join(" · "))
    });
    said.collect()
}

/// A server on its way into rv.
struct Coming {
    title: String,
    found: Found,
    server: Server,
    values: Values,
    apps: String,
}

/// Brings in the rows that are ticked.
pub(in crate::screens) fn bring(
    paths: &Paths,
    here: PathBuf,
    offered: Offered,
    vault: &Vault,
) -> Result<Brought> {
    let vault = vault.clone().in_project(Some(&here));
    let desk = Desk::new(paths, &AtTheTerminal, here);
    let mut brought = Brought::default();
    let picked = offered.found.into_iter().zip(offered.ticks).filter(|(_, tick)| tick.on);
    let picked: Vec<Own> = picked.map(|(one, _)| one).collect();
    if picked.is_empty() {
        return Ok(brought);
    }
    // The store may ask for a password, before anything moves on the screen.
    vault.store()?;
    let mut coming = Vec::new();
    for one in picked {
        let apps = one.place();
        let found = Found::own(one);
        let title = super::title_of(&found.name, &found.draft.how);
        let left =
            |why| Left { title: title.clone(), name: found.name.clone(), why, apps: apps.clone() };
        if add::same(&desk, &found)?.is_some() {
            continue;
        }
        if add::check_address(&found.draft.how).is_err() {
            brought.left.push(left(Why::NoAnswer("no https".to_owned())));
            continue;
        }
        if found.is_unchecked() && !add::may_start(&desk, &found)? {
            brought.left.push(left(Why::NotStarted));
            continue;
        }
        let mut server = Server::new(&found.name, found.draft.how.clone());
        if server.how.url().is_none() {
            server.path = std::env::var("PATH").ok();
        }
        let mut values = found.draft.secrets.clone();
        let mut wants = false;
        for variable in &found.draft.missing {
            if values.iter().any(|(name, _)| name == variable) {
                continue;
            }
            // One that rv has works only where it may go, and that needs a yes.
            match vault.key(variable)? {
                Some(key) if server.how.site().is_none_or(|site| key.sites.contains(&site)) => {
                    server.keys.push(variable.clone());
                }
                _ => wants = true,
            }
        }
        if wants {
            brought.left.push(left(Why::WantsKey));
            continue;
        }
        values.retain(|(name, _)| !name.is_empty());
        coming.push(Coming { title, found, server, values, apps });
    }
    let stage = Stage::new();
    stage.in_sections();
    let (ready, wait) = ask_all(paths, &vault, &stage, coming);
    let mut ready = ready;
    let mut left_now = Vec::new();
    for (one, why) in wait.into_iter() {
        match why {
            Some(why) => left_now.push((one, why)),
            None => left_now.push((one, Why::NotSignedIn)),
        }
    }
    let (signing, others): (Vec<_>, Vec<_>) =
        left_now.into_iter().partition(|(_, why)| *why == Why::NotSignedIn);
    for (one, why) in others {
        brought.left.push(Left { title: one.title, name: one.found.name, why, apps: one.apps });
    }
    if !signing.is_empty() {
        let (signed, not, stopped) = sign_in_all(paths, &vault, &stage, signing);
        brought.is_stopped = stopped;
        ready.extend(signed);
        for one in not {
            let Coming { title, found, apps, .. } = one;
            brought.left.push(Left { title, name: found.name, why: Why::NotSignedIn, apps });
        }
    }
    if ready.is_empty() {
        return Ok(brought);
    }
    let mut kept = Vec::new();
    for (mut one, offer) in ready {
        vault.keep(&mut one.server, &one.values)?;
        let taken = add::same_in_apps(&one.found.draft, &one.values, apps::own_lists(paths));
        one.server.before = taken.iter().map(|(_, _, before)| before.clone()).collect();
        let taken = taken.into_iter().map(|(app, theirs, _)| (app, theirs)).collect();
        let is_of_project = matches!(one.found.origin, Origin::Project);
        brought.tools += offer.tools.len();
        brought.shared.push(one.title.clone());
        kept.push(Ready { server: one.server, offer, taken, is_wiped: false, is_of_project });
    }
    drop(stage);
    let placed = add::give(&desk, "Giving them to every agent", &kept)?;
    for (app, why) in &placed.failed {
        look::result(Mark::Stopped, &format!("{} does not have them", app.name()), "");
        look::detail(why);
    }
    Ok(brought)
}

/// Whether more than this many tools make agents look for theirs.
pub(in crate::screens) const fn is_many(tools: usize) -> bool {
    tools > GATEWAY
}

/// The servers that answered, with what they can do, and those that did not.
type Asked = (Vec<(Coming, Offer)>, Vec<(Coming, Option<Why>)>);

/// Asks each one what it can do. Those that want a sign-in come back with
/// `None`, the others that did not answer with why.
fn ask_all(paths: &Paths, vault: &Vault, stage: &Stage, coming: Vec<Coming>) -> Asked {
    let all = coming.len();
    let is_brief = all > ROWS;
    let done = AtomicUsize::new(0);
    let counting =
        is_brief.then(|| stage.act("Servers", &format!("Asking {all} servers, eight at a time")));
    let mut ready = Vec::new();
    let mut waits = Vec::new();
    let mut rest = coming.into_iter();
    loop {
        let some: Vec<Coming> = rest.by_ref().take(ASKED).collect();
        if some.is_empty() {
            break;
        }
        let answers: Vec<(Coming, std::result::Result<Offer, Trouble>, Duration)> =
            std::thread::scope(|scope| {
                let handles: Vec<_> = some
                    .into_iter()
                    .map(|mut one| {
                        let step = (!is_brief).then(|| {
                            stage.act("", &format!("Asking {} what it can do", one.title))
                        });
                        let done = &done;
                        let counting = counting.as_ref();
                        scope.spawn(move || {
                            let since = Instant::now();
                            let answer = ask(paths, vault, &mut one.server, &one.values);
                            let took = since.elapsed();
                            let now = done.fetch_add(1, Ordering::Relaxed) + 1;
                            if let Some(counting) = counting {
                                counting.doing(&format!("{now} of {all} servers answered"));
                            }
                            if let Some(step) = step {
                                step.shown();
                            }
                            (one, answer, took)
                        })
                    })
                    .collect();
                handles.into_iter().filter_map(|handle| handle.join().ok()).collect()
            });
        for (one, answer, took) in answers {
            match answer {
                Ok(offer) => {
                    if !is_brief {
                        let note = tools_note(&one, &offer);
                        stage.tell(Mark::Done, &one.title, &note, Some(took));
                    }
                    ready.push((one, offer));
                }
                Err(Trouble::SignIn) => waits.push((one, None)),
                Err(why) => {
                    if !is_brief {
                        stage.tell(Mark::Off, &one.title, &format!("did not answer · {why}"), None);
                    }
                    let why = Why::NoAnswer(why.to_string());
                    waits.push((one, Some(why)));
                }
            }
        }
    }
    if let Some(counting) = counting {
        counting.shown();
    }
    (ready, waits)
}

/// `25 tools · its key moved from Cursor to Keychain`
fn tools_note(one: &Coming, offer: &Offer) -> String {
    let tools = look::count(offer.tools.len(), "tool", "tools");
    let signed = if one.server.signs_in { "signed in · " } else { "" };
    if one.values.is_empty() {
        format!("{signed}{tools}")
    } else {
        format!("{signed}{tools} · its key moved out of {}", one.apps)
    }
}

/// One try, with the values that are only being tried. A server that once
/// spoke the older way at `/sse` is tried at `/mcp` first.
fn ask(
    paths: &Paths,
    vault: &Vault,
    server: &mut Server,
    values: &Values,
) -> std::result::Result<Offer, Trouble> {
    let trying = vault.trying(server, values).map_err(|why| Trouble::Other(why.to_string()))?;
    let around = Around::new(paths, trying, Arc::new(|_| {}));
    if let How::Address { url, .. } = &server.how
        && let Some(start) = url.strip_suffix("/sse")
    {
        let mut new = server.clone();
        if let How::Address { url, .. } = &mut new.how {
            *url = format!("{start}/mcp");
        }
        if let Ok(offer) = rv_mcp::look(&new, &around) {
            *server = new;
            return Ok(offer);
        }
    }
    rv_mcp::look(server, &around)
}

/// Opens the sign-in pages, a few at a time, and asks each server again once
/// the person is back. `s` or Esc leaves the rest in their apps.
fn sign_in_all(
    paths: &Paths,
    vault: &Vault,
    stage: &Stage,
    signing: Vec<(Coming, Why)>,
) -> (Vec<(Coming, Offer)>, Vec<Coming>, bool) {
    let titles: Vec<String> = signing.iter().map(|(one, _)| one.title.clone()).collect();
    let what = if titles.len() > SIGN_INS {
        format!("Opening {} sign-in pages in your browser, three at a time", titles.len())
    } else {
        format!("Opening sign-in for {} in your browser", look::and(&titles))
    };
    stage.print(&[look::info_line(&what)]);
    let is_over = AtomicBool::new(false);
    let mut signed = Vec::new();
    let mut not = Vec::new();
    let mut rest = signing.into_iter().map(|(one, _)| one);
    while !is_over.load(Ordering::Relaxed) {
        let some: Vec<Coming> = rest.by_ref().take(SIGN_INS).collect();
        if some.is_empty() {
            break;
        }
        let stops: Vec<Stop> = some.iter().map(|_| Stop::default()).collect();
        let on_key = |key: Key| {
            if matches!(key, Key::Leave | Key::Letter('s')) {
                is_over.store(true, Ordering::Relaxed);
                stops.iter().for_each(Stop::now);
            }
        };
        let work = || {
            std::thread::scope(|scope| {
                let handles: Vec<_> = some
                    .into_iter()
                    .zip(&stops)
                    .map(|(mut one, stop)| {
                        let doing = format!("Waiting for you to sign in to {}", one.title);
                        let step = stage.act("", &doing);
                        step.more(&["s leaves the rest in their apps"]);
                        scope.spawn(move || {
                            let since = Instant::now();
                            let answer = signs_in(paths, vault, stage, &mut one, stop);
                            let took = since.elapsed();
                            step.shown();
                            (one, answer, took)
                        })
                    })
                    .collect();
                let all: Vec<_> =
                    handles.into_iter().filter_map(|handle| handle.join().ok()).collect();
                all
            })
        };
        for (one, answer, took) in look::meanwhile(on_key, work) {
            match answer {
                Some(offer) => {
                    stage.tell(Mark::Done, &one.title, &tools_note(&one, &offer), Some(took));
                    signed.push((one, offer));
                }
                None => {
                    let note = format!("not signed in · stays in {}", one.apps);
                    stage.tell(Mark::Off, &one.title, &note, None);
                    // A sign-in that came without an answer is of no use.
                    let _ = vault.forget(&Server { signs_in: true, ..one.server.clone() });
                    not.push(one);
                }
            }
        }
    }
    not.extend(rest);
    (signed, not, is_over.load(Ordering::Relaxed))
}

/// The sign-in, and then what the server can do. `None` when either failed.
fn signs_in(
    paths: &Paths,
    vault: &Vault,
    stage: &Stage,
    one: &mut Coming,
    stop: &Stop,
) -> Option<Offer> {
    let trying = vault.trying(&mut one.server, &one.values).ok()?;
    let open = |page: &str| {
        if !apps::open_page(page) {
            let page = look::plain(page);
            stage.print(&[look::info_line(&format!("Sign in to {} here: {page}", one.title))]);
        }
    };
    let signed =
        rv_mcp::sign_in(&one.server.name, &one.server.how, &trying, TO_SIGN_IN, stop, open);
    if !matches!(signed, Ok(Ok(()))) {
        return None;
    }
    one.server.signs_in = true;
    one.server.signed_in = Some(Timestamp::now());
    ask(paths, vault, &mut one.server, &one.values).ok()
}
