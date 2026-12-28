//! `rv mcp fix`: one word for every repair.

use std::process::ExitCode;

use rv_core::Result;
use rv_keys::index::{self, Looks};
use rv_keys::{known as services, store};
use rv_mcp::{Offer, Server, Trouble, activity, known, offer};

use super::connect::{Connecting, No};
use super::page::said;
use super::{Desk, apps, change, during, find, place, title, tools};
use crate::look::{self, Mark, Question, bold, grey};
use crate::screens::keys::in_store;
use crate::screens::keys::paste::notes;

pub(super) fn fix(desk: &Desk<'_>, name: Option<&str>) -> Result<ExitCode> {
    desk.person.is_here()?;
    let all = match name {
        Some(name) => match find(desk, name)? {
            Some(server) => vec![server],
            None => return Ok(change::unchanged()),
        },
        None => desk.servers().all()?.into_iter().filter(|server| server.on).collect(),
    };
    look::header("mcp fix", &desk.place());
    if all.is_empty() {
        look::result(Mark::Off, "There are no servers to fix", "");
        desk.next("Add one", "rv mcp add");
        return Ok(ExitCode::SUCCESS);
    }
    let mut left = None;
    let is_one = name.is_some();
    for server in all {
        if is_one {
            let at = grey(&place(&server.how));
            look::say(&format!("  {}  {at}", bold(&title(&server))));
            look::blank();
        }
        if !one(desk, &server)? {
            left.get_or_insert(server.name);
        }
    }
    let placed = apps::place(desk.paths, &[]);
    apps::tell(&placed, desk.person);
    match &left {
        Some(name) => desk.next("Take it away", &format!("rv mcp remove {name}")),
        None => desk.next("Your servers", "rv mcp"),
    }
    Ok(if left.is_none() { placed.code() } else { ExitCode::FAILURE })
}

/// Tries a server as an agent would, and does what is missing. Whether it
/// works.
fn one(desk: &Desk<'_>, server: &Server) -> Result<bool> {
    let connecting = Connecting::new(desk);
    let title = title(server);
    let mut now = server.clone();
    let mut tried = connecting.try_it(&mut now)?;
    // The sign-in that was there has ended: another one takes its place.
    if let Err(No::Trouble(Trouble::SignIn)) = &tried {
        let old = Server { own: Vec::new(), keys: Vec::new(), signs_in: true, ..server.clone() };
        connecting.vault.forget(&old)?;
        look::result(Mark::Partly, &format!("{title} wants you to sign in again"), "");
        now.signs_in = true;
        tried = connecting.try_it(&mut now)?;
    }
    let mut note = "";
    if let Err(No::Trouble(why @ (Trouble::KeyRefused | Trouble::NoKey(_)))) = &tried {
        if !says_what_is_wrong(desk, server, why)? {
            return Ok(false);
        }
        let Some((new, offer)) = asks_again(&connecting, server)? else { return Ok(false) };
        (now, tried, note) = (new, Ok(offer), "agents have it at their next call");
    }
    match tried {
        Ok(offer) => {
            works(desk, server, &now, offer, note)?;
            Ok(true)
        }
        Err(why) => {
            if let Some(why) = why.in_words(&title) {
                look::result(Mark::Stopped, &why, "");
            }
            let known = known::same_as(&server.how).filter(|known| !known.hint.is_empty());
            known.iter().for_each(|known| look::point(known.hint));
            Ok(false)
        }
    }
}

fn works(desk: &Desk<'_>, server: &Server, now: &Server, offer: Offer, note: &str) -> Result<()> {
    let folder = desk.paths.servers();
    let was_well = activity::trouble(&folder, &server.name).is_none() && note.is_empty();
    let (count, _) = tools::sum(&offer.tools);
    offer::hear(&folder, &server.name, offer)?;
    activity::works(&folder, &server.name);
    if now != server {
        desk.servers().edit(&server.name, |known| {
            known.how.clone_from(&now.how);
            known.keys.clone_from(&now.keys);
            known.own.clone_from(&now.own);
            known.signs_in = now.signs_in;
            known.signed_in = now.signed_in;
        })?;
    }
    let title = title(server);
    if was_well {
        look::result(Mark::Done, &format!("{title} works"), &count);
    } else {
        look::success(&format!("{title} works again"), if note.is_empty() { &count } else { note });
    }
    // The key of a server is the one that programs here get.
    if !note.is_empty()
        && let Some(name) = now.keys.first()
        && index::load(&desk.paths.keys())?
            .iter()
            .any(|kept| kept.key.name == *name && kept.works_in(&desk.here))
    {
        let run = look::typed("rv run");
        look::detail(&format!("{run} in {} uses the new one too.", desk.place()));
    }
    Ok(())
}

/// Says what is wrong with the key. Whether rv can put another in its place.
fn says_what_is_wrong(desk: &Desk<'_>, server: &Server, why: &Trouble) -> Result<bool> {
    let title = title(server);
    let Some(variable) = server.keys.first().or(server.own.first()) else {
        look::result(Mark::Stopped, &format!("{title} {}.", said(why)), "");
        return Ok(false);
    };
    if let Trouble::KeyRefused = why {
        let end = ending(desk, server, variable);
        let note = notes(&["401", &end]);
        look::result(Mark::Partly, &format!("{title} turned its key away"), &note);
        let page = services::service(variable).map(|service| service.page).unwrap_or_default();
        let page = page.trim_start_matches("https://").trim_start_matches("www.");
        let new = match page {
            "" => format!("Make a new one at {title}."),
            page => format!("Make a new one at {page}."),
        };
        look::detail(&format!("It is too old, or was deleted. {new}"));
    } else {
        look::result(Mark::Partly, &format!("{title} has no key any more"), variable);
    }
    look::blank();
    Ok(true)
}

/// `ends in 3456`, or nothing.
fn ending(desk: &Desk<'_>, server: &Server, variable: &str) -> String {
    let vault = desk.vault();
    let key = vault.key(variable).ok().flatten().filter(|_| server.own.is_empty());
    let value = key.and_then(|key| store::lend(&*vault.store().ok()?, &key).ok());
    let end = value.and_then(|loan| Looks::of(&loan.value).ending);
    end.map(|end| format!("ends in {}", look::plain(&end))).unwrap_or_default()
}

/// Asks for a new key, and puts it in the place of the old one once the
/// server has said yes to it. `None` when the person gave up.
fn asks_again(connecting: &Connecting<'_>, server: &Server) -> Result<Option<(Server, Offer)>> {
    let title = title(server);
    let mut values = Vec::new();
    loop {
        for variable in server.keys.iter().chain(&server.own) {
            let ask = match server.keys.len() + server.own.len() {
                1 => "Paste the new key".to_owned(),
                _ => format!("Paste the new {variable}"),
            };
            let Some(value) = connecting.asks_for(server, variable, &ask)? else {
                look::detail("Nothing changed.");
                return Ok(None);
            };
            values.push((variable.clone(), value));
        }
        let mut now = server.clone();
        match connecting.tries_with(&mut now, &values)? {
            Ok(offer) => {
                look::result(Mark::Done, &format!("{title} takes it"), &tools::sum(&offer.tools).0);
                let store = in_store(&*connecting.vault.store()?);
                // As it was before the try, which wrote down other places.
                let mut now = Server { how: now.how, signs_in: now.signs_in, ..server.clone() };
                during(&format!("Swapping it {store}"), || {
                    values.iter().try_for_each(|(variable, value)| {
                        connecting.vault.renew(&mut now, variable, value)
                    })
                })?;
                connecting.wipes();
                return Ok(Some((now, offer)));
            }
            Err(No::Trouble(Trouble::KeyRefused)) => {
                look::result(Mark::Partly, &format!("{title} did not take this one either"), "");
                look::detail("rv kept nothing of it. The old one is as it was.");
            }
            Err(why) => {
                if let Some(why) = why.in_words(&title) {
                    look::result(Mark::Stopped, &why, "");
                }
                look::detail("Nothing changed.");
                return Ok(None);
            }
        }
        values.clear();
        if !connecting.desk.person.agrees(&Question::yes("Paste again?")) {
            look::detail("Nothing changed.");
            return Ok(None);
        }
    }
}
