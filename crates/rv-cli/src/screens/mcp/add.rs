//! `rv mcp add`.
//!
//! Nothing is added before the server has answered: a failed sign-in or a
//! wrong key leaves nothing behind but the address, so that the same command
//! tries again.

use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use rv_core::{App, Error, Paths, Result};
use rv_hooks::wiring::servers::Theirs;
use rv_keys::Value;
use rv_mcp::copied::{self, Draft};
use rv_mcp::known::{self, Known, Needs};
use rv_mcp::servers::Before;
use rv_mcp::servers::{is_here as is_on_this_computer, tidy_name};
use rv_mcp::{
    Around, Catalog, How, InBoxes, NoSignIn, Offer, Server, Trouble, Vault, activity, offer,
};

use super::{Boxes, Person, apps, place, servers, some, title};
use crate::look::{self, Mark, Question, Stage, plain};

/// How long a person has to sign in.
const TO_SIGN_IN: Duration = Duration::from_secs(5 * 60);

/// Where rv knows a server from.
#[derive(Clone, Copy)]
enum Origin {
    /// rv's own list, which was checked against the makers' sites.
    Known(&'static Known),
    /// An app has it already.
    App(App),
    /// The person copied it.
    Copied,
    /// It was here before.
    Again,
    Typed,
}

struct Found {
    draft: Draft,
    origin: Origin,
    signs_in: bool,
}

/// Values by the variable they are for.
type Values = Vec<(String, Value)>;

pub(super) fn add(
    what: &[String],
    name: Option<&str>,
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    person.is_here()?;
    let typed = name.or(match what {
        [one] if tidy_name(one).as_deref() == Some(&one.to_lowercase()) => Some(one),
        _ => None,
    });
    let typed = typed.map(|name| tidy_name(name).ok_or_else(no_name)).transpose()?;
    look::header(
        typed.as_deref().map_or("mcp add".into(), |n| format!("mcp add {n}")).as_str(),
        "",
    );

    if let Some(there) =
        typed.as_deref().filter(|_| name.is_none()).and_then(|name| servers(paths).get(name).ok())
    {
        return Ok(has_it(&there));
    }
    let own = apps::own_lists(paths);
    let Some(found) = find(what, typed.as_deref(), &own, paths, person)? else {
        return Ok(ExitCode::FAILURE);
    };
    check_address(&found.draft.how)?;
    let all = servers(paths).all()?;
    if let Some(there) = all.iter().find(|server| server.how == found.draft.how) {
        return Ok(has_it(there));
    }
    let name = typed.or_else(|| found.draft.called()).ok_or_else(no_name)?;
    if all.iter().any(|server| server.name == name) {
        return Err(Error::NotHere(format!(
            "rv has another server called {name}. Give this one a name of its own: \
             {} mcp add --name …",
            rv_core::paths::COMMAND_NAME
        )));
    }
    if !say_what_it_is(&name, &found, person)? {
        look::detail("Nothing was added.");
        return Ok(ExitCode::SUCCESS);
    }
    let mut server = Server::new(&name, found.draft.how.clone());
    server.signs_in = found.signs_in;
    if server.how.url().is_none() {
        server.path = std::env::var("PATH").ok();
    }
    // From here on its name alone brings it back.
    let given = found.draft.secrets.iter().map(|(name, _)| name);
    let wanted = given.chain(&found.draft.missing).cloned().collect();
    servers(paths).remember(&Server { own: wanted, ..server.clone() })?;

    let adding = Adding { paths, person, vault: person.vault(paths) };
    let values = adding.values(&mut server, &found)?;
    let taken = same_in_apps(&found.draft, &values, own);
    server.before = taken.iter().map(|(_, _, before)| before.clone()).collect();
    match adding.connect(server, values)? {
        Ok((server, offer)) => {
            let taken = taken.into_iter().map(|(app, one, _)| (app, one)).collect::<Vec<_>>();
            finish(&server, offer, &taken, paths, person)
        }
        Err(why) => {
            look::result(Mark::Stopped, &format!("{why} Nothing was added."), "");
            look::next("Try again", &format!("rv mcp add {name}"));
            Ok(ExitCode::FAILURE)
        }
    }
}

fn no_name() -> Error {
    Error::Usage {
        what: "Give it a name: letters, digits and dashes.".to_owned(),
        try_this: Some("rv mcp add --name acme https://mcp.acme.com/mcp"),
    }
}

fn has_it(server: &Server) -> ExitCode {
    let name = &server.name;
    if server.on {
        look::result(Mark::Done, &format!("Your agents already have {name}"), "");
        look::next("More about it", &format!("rv mcp {name}"));
    } else {
        look::result(Mark::Off, &format!("rv has {name}, and it is off"), "");
        look::next("Turn it on", &format!("rv mcp {name} on"));
    }
    ExitCode::SUCCESS
}

/// The server that is meant: one that an app has, one that was here before,
/// one from rv's list, an address, a command, or whatever is copied next.
fn find(
    what: &[String],
    typed: Option<&str>,
    own: &[(App, Theirs)],
    paths: &Paths,
    person: &dyn Person,
) -> Result<Option<Found>> {
    let found = |draft: Draft, origin| Found { draft, origin, signs_in: false };
    let [word] = what else {
        if what.is_empty() {
            return wait_for_a_copy(typed, person);
        }
        let draft = copied::typed(what).ok_or_else(|| Error::Usage {
            what: "rv does not understand this setup.".to_owned(),
            try_this: Some("rv mcp add https://mcp.acme.com/mcp"),
        })?;
        return Ok(Some(found(draft, Origin::Typed)));
    };
    let is_name = tidy_name(word).as_deref() == Some(&word.to_lowercase());
    if is_name {
        for (app, one) in own.iter().filter(|(_, one)| tidy_name(&one.name) == tidy_name(word)) {
            if let Some(draft) = copied::entry(Some(&one.name), &one.entry) {
                return Ok(Some(found(draft, Origin::App(*app))));
            }
        }
        if let Some(gone) = servers(paths).recall(&word.to_lowercase())? {
            let missing = gone.keys.iter().chain(&gone.own).cloned().collect();
            let draft = Draft {
                name: Some(gone.name),
                how: gone.how,
                secrets: vec![],
                missing,
                off: false,
            };
            return Ok(Some(Found { signs_in: gone.signs_in, ..found(draft, Origin::Again) }));
        }
        if let Some(known) = known::find(word) {
            let missing =
                if let Needs::Key(key) = known.needs { vec![key.to_owned()] } else { vec![] };
            let (name, how) = (Some(known.name.to_owned()), known.how());
            let draft = Draft { name, how, secrets: vec![], missing, off: false };
            let signs_in = known.needs == Needs::SignIn;
            return Ok(Some(Found { signs_in, ..found(draft, Origin::Known(known)) }));
        }
        look::point(&format!("{word} isn't on rv's checked list."));
        return wait_for_a_copy(typed, person);
    }
    let address = if word.contains("://") {
        word.clone()
    } else if ["localhost", "127."].iter().any(|here| word.starts_with(here)) {
        format!("http://{word}")
    } else {
        format!("https://{word}")
    };
    let is_address = !word.starts_with(['/', '.', '~']) && word.contains(['.', ':']);
    let draft = copied::typed(&[if is_address { address } else { word.clone() }]);
    let draft = draft.ok_or_else(|| Error::Usage {
        what: "rv does not understand this address.".to_owned(),
        try_this: Some("rv mcp add https://mcp.acme.com/mcp"),
    })?;
    Ok(Some(found(draft, Origin::Typed)))
}

/// Waits for an address or a setup from the server's own site.
fn wait_for_a_copy(name: Option<&str>, person: &dyn Person) -> Result<Option<Found>> {
    look::point("Copy its address or setup from its site.");
    let stage = Stage::new();
    let waiting = stage.act("Copied", "Waiting for you to copy it");
    let all = loop {
        let Some(text) = person.copies() else {
            drop(waiting);
            drop(stage);
            look::result(Mark::Off, "Nothing was copied that rv could see", "");
            look::next("Put the address behind it", "rv mcp add https://mcp.acme.com/mcp");
            return Ok(None);
        };
        let all = copied::read(&text);
        if !all.is_empty() {
            break all;
        }
        waiting.doing("That was no address or setup of a server. Waiting for the next one");
    };
    let count = all.len();
    let named = |draft: &Draft| name.is_some() && draft.called().as_deref() == name;
    let is_only = count == 1;
    let calls: Vec<String> = all.iter().filter_map(Draft::called).collect();
    let Some(draft) = all.into_iter().find(|draft| is_only || named(draft)) else {
        return Err(Error::NotHere(format!(
            "There are {count} servers in it: {}. Copy the part for one of them.",
            look::and(&calls)
        )));
    };
    let holds_a_key = !draft.secrets.is_empty();
    if holds_a_key {
        person.wipes_the_copy();
    }
    let with = if holds_a_key { ", and the key inside it · clipboard emptied" } else { "" };
    waiting.done(&format!("{}{with}", place(&draft.how)));
    Ok(Some(Found { draft, origin: Origin::Copied, signs_in: false }))
}

/// A key or a sign-in in plain `http` is anyone's on the way.
fn check_address(how: &How) -> Result<()> {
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

/// Says what is about to be added. Whether to go on: a program that came out
/// of the clipboard is started only after a yes.
fn say_what_it_is(name: &str, found: &Found, person: &dyn Person) -> Result<bool> {
    let place = place(&found.draft.how);
    match found.origin {
        Origin::Known(known) if found.draft.how.url().is_some() => {
            look::result(Mark::Done, &format!("{}'s own server · {place}", known.title), "");
        }
        Origin::Known(known) => look::result(Mark::Done, &format!("{} · {place}", known.title), ""),
        Origin::App(app) => {
            look::result(
                Mark::Done,
                &format!("{name} · already in {}, now for every agent", app.name()),
                "",
            );
        }
        Origin::Again => look::result(Mark::Done, &format!("{name}, as it was · {place}"), ""),
        // Nobody has asked it anything yet.
        Origin::Typed => look::point(&format!("{name} · {place}")),
        Origin::Copied if found.draft.how.url().is_some() => {}
        Origin::Copied => {
            look::point("It is a program that runs on this computer, outside any box:");
            look::bar(look::Tone::Amber, &place, "", "");
            look::blank();
            return person.agrees(&Question::no("Start it for your agents?"));
        }
    }
    Ok(true)
}

/// The same server in the apps' own lists, which rv has for them from now on.
/// Only an entry whose every secret rv holds can be given back as it was.
fn same_in_apps(
    draft: &Draft,
    values: &Values,
    own: Vec<(App, Theirs)>,
) -> Vec<(App, Theirs, Before)> {
    let is_held = |value: &Value| values.iter().any(|(_, known)| known.expose() == value.expose());
    let same = own.into_iter().filter_map(|(app, one)| {
        let theirs = copied::entry(Some(&one.name), &one.entry)?;
        let is_same = theirs.how == draft.how && theirs.secrets.iter().all(|(_, v)| is_held(v));
        is_same.then(|| {
            let entry = copied::hide(&one.entry, values);
            let before = Before { app, file: one.file.clone(), name: one.name.clone(), entry };
            (app, one, before)
        })
    });
    same.collect()
}

pub(super) struct Adding<'a> {
    pub(super) paths: &'a Paths,
    pub(super) person: &'a dyn Person,
    pub(super) vault: Vault,
}

impl Adding<'_> {
    /// The values the server needs: those it came with, those rv has, and
    /// those a person pastes now.
    fn values(&self, server: &mut Server, found: &Found) -> Result<Values> {
        let mut values = found.draft.secrets.clone();
        for variable in &found.draft.missing {
            if values.iter().any(|(known, _)| known == variable) {
                continue;
            }
            if let Some(key) = self.vault.key(variable)? {
                let Some(site) = server.how.site() else {
                    // A program gets a stand-in, which works only at the
                    // key's own sites.
                    server.keys.push(variable.clone());
                    look::result(Mark::Done, &format!("{variable} · the one in rv keys"), "");
                    continue;
                };
                if key.sites.contains(&site) {
                    server.keys.push(variable.clone());
                    look::result(Mark::Done, &format!("{variable} · the one in rv keys"), "");
                    continue;
                }
                let question = format!("Give {site} the {variable} that rv keeps?");
                if self.person.agrees(&Question::no(&question))? {
                    values.push((variable.clone(), self.vault.value(&key)?));
                    continue;
                }
            }
            values.push((variable.clone(), self.asks_for(server, variable)?));
        }
        Ok(values)
    }

    fn asks_for(&self, server: &Server, variable: &str) -> Result<Value> {
        let value = self.person.types(&format!("Paste your {} key ({variable})", title(server)))?;
        let value = value.expose().trim();
        if value.is_empty() {
            return Err(Error::NotHere("Stopped. Nothing was changed.".to_owned()));
        }
        Ok(Value::new(value.to_owned()))
    }

    /// Keeps the values, signs in where that is wanted, and asks the server
    /// what it has. When it does not work, nothing of it stays in the store.
    pub(super) fn connect(
        &self,
        mut server: Server,
        values: Values,
    ) -> Result<Result<(Server, Offer), String>> {
        let mut new = self.vault.keep(&mut server, &values)?;
        let mut tried = self.try_it(&mut server);
        if let Ok(Err(No::WantsKey)) = tried {
            // It has no sign-in. A key in the usual place is what is left.
            let variable = format!("{}_KEY", server.name.to_uppercase().replace('-', "_"));
            look::point(&format!("{} has no sign-in for rv. It wants a key.", title(&server)));
            tried = self.asks_for(&server, &variable).and_then(|value| {
                if let How::Address { headers, .. } = &mut server.how {
                    let bearer = format!("Bearer ${{{variable}}}");
                    headers.insert("Authorization".to_owned(), bearer);
                }
                server.signs_in = false;
                new.extend(self.vault.keep(&mut server, &[(variable, value)])?);
                self.try_it(&mut server)
            });
        }
        let why = match tried {
            Ok(Ok(offer)) => return Ok(Ok((server, offer))),
            Ok(Err(why)) => Ok(Err(why.in_words(&server))),
            Err(why) => Err(why),
        };
        self.vault.forget(&Server { signs_in: true, ..server })?;
        self.vault.take_back(&new)?;
        why
    }

    /// One try, with a sign-in when the server asks for one.
    pub(super) fn try_it(&self, server: &mut Server) -> Result<Result<Offer, No>> {
        if server.signs_in
            && !self.vault.is_signed_in(server)?
            && let Err(why) = self.sign_in(server)?
        {
            return Ok(Err(why));
        }
        let old_kind = server.how.url().is_some_and(|url| url.ends_with("/sse"));
        if old_kind {
            match self.at_the_new_address(server)? {
                Err(No::Trouble(_)) => {}
                done => return Ok(done),
            }
        }
        match self.ask(server) {
            Err(Trouble::SignIn) => {}
            Err(why) => return Ok(Err(No::Trouble(why))),
            Ok(offer) => return Ok(Ok(offer)),
        }
        server.signs_in = true;
        if let Err(why) = self.sign_in(server)? {
            return Ok(Err(why));
        }
        Ok(self.ask(server).map_err(No::Trouble))
    }

    /// Servers that once spoke the older way at `/sse` speak today's at
    /// `/mcp`, and their sites still show the old address.
    fn at_the_new_address(&self, server: &mut Server) -> Result<Result<Offer, No>> {
        let mut new = server.clone();
        if let How::Address { url, .. } = &mut new.how
            && let Some(start) = url.strip_suffix("/sse")
        {
            *url = format!("{start}/mcp");
        }
        let tried = self.try_it(&mut new)?;
        if tried.is_ok() {
            *server = new;
        }
        Ok(tried)
    }

    fn ask(&self, server: &Server) -> Result<Offer, Trouble> {
        let stage = Stage::new();
        let asking = stage.act("Tools", &format!("Asking {} what it can do", server.name));
        asking.when_slow("A program that is new here may have to be downloaded first.");
        let around = Around::new(self.paths, self.vault.clone(), Arc::new(|_| {}));
        let offer = rv_mcp::look(server, &around)?;
        asking.done(&look::count(offer.tools.len(), "tool", "tools"));
        Ok(offer)
    }

    fn sign_in(&self, server: &Server) -> Result<Result<(), No>> {
        // The store may ask something first, on the same terminal.
        self.vault.store()?;
        let stage = Stage::new();
        let waiting = stage.act("Signed in", "Waiting for you to sign in, in your browser");
        let open = |page: &str| {
            if !self.person.opens(page) {
                stage.hold(1, || {
                    look::point(&format!("Open this page to sign in: {}", plain(page)))
                });
            }
        };
        let done = rv_mcp::sign_in(&server.name, &server.how, &self.vault, TO_SIGN_IN, open)?;
        Ok(match done {
            Ok(()) => {
                waiting.done("in your browser");
                Ok(())
            }
            Err(NoSignIn::NotOffered) if server.own.is_empty() => Err(No::WantsKey),
            Err(why) => Err(No::SignIn(why)),
        })
    }
}

/// Why a server is not there.
pub(super) enum No {
    Trouble(Trouble),
    SignIn(NoSignIn),
    /// It neither lets rv in nor has a key.
    WantsKey,
}

impl No {
    pub(super) fn in_words(&self, server: &Server) -> String {
        match self {
            Self::Trouble(why) => format!("{} {why}", title(server)),
            Self::SignIn(why) => why.to_string(),
            Self::WantsKey => NoSignIn::NotOffered.to_string(),
        }
    }
}

/// The server works: writes it down and gives it to every app.
fn finish(
    server: &Server,
    offer: Offer,
    taken: &[(App, Theirs)],
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    let (folder, tools) = (paths.servers(), offer.tools.len());
    offer::save(&folder, &server.name, &Catalog::new(offer))?;
    activity::works(&folder, &server.name);
    servers(paths).put(server)?;
    let placed = apps::place(paths, taken);
    let all: Vec<App> = placed.already.iter().chain(&placed.new).copied().collect();
    if all.is_empty() && placed.failed.is_empty() {
        look::result(Mark::Partly, &format!("rv keeps {}", server.name), "");
        look::detail(&apps::nobody().to_string());
        return Ok(ExitCode::SUCCESS);
    }
    let tools = look::count(tools, "tool", "tools");
    if placed.new.is_empty() {
        look::success("Every agent has it now", &format!("{tools}, no restart"));
    } else {
        look::success("Every agent has it", &tools);
    }
    let boxes = Boxes::here(paths);
    let in_boxes = match boxes.have(server) {
        InBoxes::Not(_) => String::new(),
        _ => format!(" · {}", boxes.called(paths)),
    };
    look::detail(&format!("{}{in_boxes}", some(&all)));
    apps::tell(&placed, person)?;
    look::next("What it can touch", &format!("rv mcp {}", server.name));
    Ok(if placed.failed.is_empty() { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}
