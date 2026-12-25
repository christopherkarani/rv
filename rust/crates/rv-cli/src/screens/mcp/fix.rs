//! `rv mcp fix`: one word for every repair.

use std::process::ExitCode;

use rv_core::{Error, Paths, Result};
use rv_keys::Value;
use rv_mcp::{Server, Trouble, activity, offer};

use super::add::{Adding, No};
use super::{Person, apps, find, servers, title};
use crate::look::{self, Mark};

pub(super) fn fix(name: Option<&str>, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    person.is_here()?;
    let all = match name {
        Some(name) => match find(name, paths, person)? {
            Some(server) => vec![server],
            None => {
                look::detail("Nothing changed.");
                return Ok(ExitCode::SUCCESS);
            }
        },
        None => servers(paths).all()?.into_iter().filter(|server| server.on).collect(),
    };
    look::header(&name.map_or("mcp fix".to_owned(), |name| format!("mcp fix {name}")), "");
    if all.is_empty() {
        look::result(Mark::Off, "There are no servers to fix", "");
        look::next("Add one", "rv mcp add linear");
        return Ok(ExitCode::SUCCESS);
    }
    let adding = Adding { paths, person, vault: person.vault(paths) };
    let mut left = None;
    for server in all {
        if let Err(why) = one(&adding, &server)? {
            look::result(Mark::Stopped, &why, "");
            left.get_or_insert(server.name);
        }
    }
    let placed = apps::place(paths, &[]);
    apps::tell(&placed, person)?;
    match &left {
        Some(name) => look::next("Take it away", &format!("rv mcp remove {name}")),
        None => look::next("Every server", "rv mcp"),
    }
    let is_well = left.is_none() && placed.failed.is_empty();
    Ok(if is_well { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}

/// Tries a server as an agent would, and does what is missing.
fn one(adding: &Adding<'_>, server: &Server) -> Result<Result<(), String>> {
    let mut now = server.clone();
    let mut tried = adding.try_it(&mut now)?;
    // The sign-in that was there has ended: another one takes its place.
    if let Err(No::Trouble(Trouble::SignIn)) = &tried {
        adding.vault.forget(&Server { own: Vec::new(), signs_in: true, ..server.clone() })?;
        now.signs_in = true;
        tried = adding.try_it(&mut now)?;
    }
    if let Err(No::Trouble(Trouble::KeyRefused | Trouble::NoKey(_))) = &tried {
        match asks_again(adding, server)? {
            Ok(()) => tried = adding.try_it(&mut now)?,
            Err(why) => return Ok(Err(why)),
        }
    }
    match tried {
        Ok(offer) => {
            let folder = adding.paths.servers();
            offer::hear(&folder, &server.name, offer)?;
            activity::works(&folder, &server.name);
            if now.how != server.how || now.signs_in != server.signs_in {
                servers(adding.paths).edit(&server.name, |known| {
                    known.how.clone_from(&now.how);
                    known.signs_in = now.signs_in;
                })?;
            }
            look::result(Mark::Done, &format!("{} works", server.name), "");
            Ok(Ok(()))
        }
        Err(why) => Ok(Err(why.in_words(server))),
    }
}

/// A new value for each key of the server's own. One in `rv keys` may be in
/// use elsewhere, so that is where a person changes it.
fn asks_again(adding: &Adding<'_>, server: &Server) -> Result<Result<(), String>> {
    if let Some(key) = server.keys.first() {
        return Ok(Err(format!(
            "{} does not take {key}. Put a new one in: {} keys add {key}",
            server.name,
            rv_core::paths::COMMAND_NAME
        )));
    }
    for variable in &server.own {
        let question = format!("Paste a new {} key ({variable})", title(server));
        let value = adding.person.types(&question)?;
        let value = value.expose().trim();
        if value.is_empty() {
            return Err(Error::NotHere("Stopped. Nothing was changed.".to_owned()));
        }
        let value = Value::new(value.to_owned());
        adding.vault.keep_own(&server.name, &server.how, variable, &value)?;
    }
    Ok(Ok(()))
}
