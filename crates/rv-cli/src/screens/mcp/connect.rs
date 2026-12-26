//! The first talk with a server: its key, its sign-in, and what it can do.
//!
//! Nothing is kept before the server has answered. A paste is looked at
//! before it is sent anywhere.

use std::cell::RefCell;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::Result;
use rv_keys::{Value, known as services};
use rv_mcp::{Around, How, NoSignIn, Offer, Server, Stop, Trouble, Vault, known};

use super::find::{Origin, Values};
use super::{Desk, apps, clipboard, did, title};
use crate::look::{self, Key, Mark, Question, Stage, Tone, plain};
use crate::screens::keys::paste::{self, Whose};

/// How long a person has to sign in.
const TO_SIGN_IN: Duration = Duration::from_secs(5 * 60);

pub(super) struct Connecting<'a> {
    pub(super) desk: &'a Desk<'a>,
    pub(super) vault: Vault,
    /// What was pasted, as it still may stand in the clipboard.
    pasted: RefCell<Vec<Value>>,
}

/// Why a server is not there.
pub(super) enum No {
    Trouble(Trouble),
    /// The person has read why.
    SignIn,
    /// It neither lets rv in nor has a key.
    WantsKey,
    GaveUp,
}

impl No {
    /// What a person has not read yet.
    pub(super) fn in_words(&self, server: &str) -> Option<String> {
        match self {
            Self::Trouble(why) => Some(format!("{server} {why}")),
            Self::WantsKey => Some(NoSignIn::NotOffered.to_string()),
            Self::SignIn | Self::GaveUp => None,
        }
    }
}

/// A server that answered, and is kept.
pub(super) struct Connected {
    pub(super) server: Server,
    pub(super) offer: Offer,
    /// Whether what was pasted is out of the clipboard.
    pub(super) is_wiped: bool,
}

impl<'a> Connecting<'a> {
    pub(super) fn new(desk: &'a Desk<'a>) -> Self {
        Self { desk, vault: desk.vault(), pasted: RefCell::default() }
    }

    fn with(&self, vault: Vault) -> Self {
        Self { desk: self.desk, vault, pasted: RefCell::default() }
    }

    /// The values that a server needs: those it came with, those that rv has,
    /// and those that a person pastes now. `None` when they gave up.
    pub(super) fn values(
        &self,
        server: &mut Server,
        given: Values,
        missing: &[String],
        origin: &Origin,
    ) -> Result<Option<Values>> {
        let mut values = given;
        for variable in missing {
            if values.iter().any(|(known, _)| known == variable) {
                continue;
            }
            if self.has_it(server, variable, origin)? {
                continue;
            }
            let ask = format!("Paste your {} key", whose_key(variable, server));
            let Some(value) = self.asks_for(server, variable, &ask)? else { return Ok(None) };
            values.push((variable.clone(), value));
        }
        Ok(Some(values))
    }

    /// Whether the server uses a key that rv has.
    fn has_it(&self, server: &mut Server, variable: &str, origin: &Origin) -> Result<bool> {
        let Some(key) = self.vault.key(variable)? else { return Ok(false) };
        // A program gets a stand-in, which works only at the key's own sites.
        if let Some(site) = server.how.site().filter(|site| !key.sites.contains(site)) {
            // GitHub's own server may have the key of GitHub.
            let its_own = matches!(origin, Origin::Known(known) if services::of(&key)
                .is_some_and(|service| service.name == known.title));
            let ask = format!("Give {site} the {variable} that rv keeps?");
            if !its_own && !self.desk.person.agrees(&Question::no(&ask)) {
                return Ok(false);
            }
            self.vault.let_have(server, &key)?;
        }
        server.keys.push(variable.to_owned());
        look::result(Mark::Done, "rv has its key already", variable);
        Ok(true)
    }

    /// Asks until something is pasted that can be this key. Nothing else is
    /// sent anywhere. `None` when the person gave up.
    pub(super) fn asks_for(
        &self,
        server: &Server,
        variable: &str,
        ask: &str,
    ) -> Result<Option<Value>> {
        let wanted = services::service(variable);
        let called = whose_key(variable, server);
        loop {
            let Some(text) = self.desk.person.types(ask)? else { return Ok(None) };
            let value = match paste::read(text.expose()) {
                Ok(paste) => paste.value,
                Err(why) => {
                    look::point(&format!("{} {why} Try once more.", Mark::Partly));
                    continue;
                }
            };
            let other = match paste::whose(value.expose()) {
                Whose::Service(service) if wanted.is_some_and(|w| w.name == service.name) => None,
                Whose::Service(service) if service.name == called => None,
                Whose::Service(service) => Some(format!("{} key", service.name)),
                Whose::Aws => Some("AWS key".to_owned()),
                Whose::Webhook => Some("webhook secret".to_owned()),
                Whose::Public => Some("publishable key".to_owned()),
                Whose::Unknown => None,
            };
            let Some(other) = other else {
                self.pasted.borrow_mut().push(text);
                return Ok(Some(value));
            };
            look::blank();
            let what = format!("That is {} {other}, not {} {called} one.", a(&other), a(&called));
            look::bar(Tone::Amber, &what, "", "rv did not send it anywhere, and kept nothing.");
            look::blank();
            if !self.desk.person.agrees(&Question::yes("Paste again?")) {
                return Ok(None);
            }
        }
    }

    /// Tries the server with these values, and keeps them when it answers.
    /// When it does not, nothing of it stays.
    pub(super) fn connect(
        &self,
        mut server: Server,
        mut values: Values,
    ) -> Result<Result<Connected, No>> {
        let why = match self.tries(&mut server, &mut values) {
            Ok(Ok(offer)) => {
                self.vault.keep(&mut server, &values)?;
                return Ok(Ok(Connected { server, offer, is_wiped: self.wipes() }));
            }
            Ok(Err(why)) => Ok(Err(why)),
            Err(why) => Err(why),
        };
        self.vault.forget(&Server { signs_in: true, ..server })?;
        why
    }

    /// Takes what was pasted out of the clipboard. Whether it was there.
    pub(super) fn wipes(&self) -> bool {
        let pasted = self.pasted.take();
        // Each of them, although one is enough to say so.
        pasted.iter().filter(|text| self.desk.person.wipes(text.expose())).count() > 0
    }

    /// Tries a server that rv has with other values, and keeps none.
    pub(super) fn tries_with(
        &self,
        server: &mut Server,
        values: &Values,
    ) -> Result<Result<Offer, No>> {
        self.with(self.vault.trying(server, values)?).try_it(server)
    }

    fn tries(&self, server: &mut Server, values: &mut Values) -> Result<Result<Offer, No>> {
        let mut tried = self.tries_with(server, values)?;
        if let Err(No::WantsKey) = tried {
            // It has no sign-in. A key in the usual place is what is left.
            let variable = format!("{}_KEY", server.name.to_uppercase().replace('-', "_"));
            look::point(&format!("{} has no sign-in for rv. It wants a key.", title(server)));
            let ask = format!("Paste your {} key", title(server));
            let Some(value) = self.asks_for(server, &variable, &ask)? else {
                return Ok(Err(No::GaveUp));
            };
            if let How::Address { headers, .. } = &mut server.how {
                headers.insert("Authorization".to_owned(), format!("Bearer ${{{variable}}}"));
            }
            server.signs_in = false;
            values.push((variable, value));
            tried = self.tries_with(server, values)?;
        }
        while let Err(No::Trouble(Trouble::KeyRefused)) = &tried
            && !self.pasted.borrow().is_empty()
            && let Some((variable, value)) = values.last_mut()
        {
            let called = title(server);
            let refused = format!("{called} did not take this key");
            look::result(Mark::Partly, &refused, "rv kept nothing");
            if !self.desk.person.agrees(&Question::yes("Paste again?")) {
                return Ok(Err(No::GaveUp));
            }
            let ask = format!("Paste your {} key", whose_key(variable, server));
            let Some(new) = self.asks_for(server, variable, &ask)? else {
                return Ok(Err(No::GaveUp));
            };
            *value = new;
            tried = self.tries_with(server, values)?;
        }
        Ok(tried)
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
        let asking = stage.act("", &format!("Asking {} what it can do", title(server)));
        if server.how.url().is_none() {
            asking.when_slow("A program that is new here may have to be downloaded first.");
        }
        let around = Around::new(self.desk.paths, self.vault.clone(), Arc::new(|_| {}));
        let offer = rv_mcp::look(server, &around)?;
        asking.shown();
        Ok(offer)
    }

    /// Waits for the browser. A no there, or nobody who came, ends in a
    /// question.
    fn sign_in(&self, server: &mut Server) -> Result<Result<(), No>> {
        // The store may ask something first, on the same terminal.
        self.vault.store()?;
        let called = title(server);
        loop {
            let since = Instant::now();
            let why = match self.waits_for(server, &called)? {
                Ok(()) => {
                    server.signed_in = Some(Timestamp::now());
                    did(&format!("Signed in to {called}"), "", since.elapsed());
                    return Ok(Ok(()));
                }
                Err(NoSignIn::NotOffered) if server.own.is_empty() && server.keys.is_empty() => {
                    return Ok(Err(No::WantsKey));
                }
                Err(why) => why,
            };
            let (note, more) = match &why {
                NoSignIn::Stopped => ("you stopped it", None),
                NoSignIn::Closed => ("the page said no", None),
                NoSignIn::Waited => ("nobody came back from the page", None),
                other => ("", Some(other.to_string())),
            };
            look::result(Mark::Off, &format!("Not signed in to {called}"), note);
            more.iter().for_each(|more| look::detail(&plain(more)));
            let is_over = matches!(why, NoSignIn::Stopped | NoSignIn::NotOffered);
            // Another failure is mostly before there is a page.
            let ask = if note.is_empty() { "Try again?" } else { "Open the page again?" };
            if is_over || !self.desk.person.agrees(&Question::yes(ask)) {
                return Ok(Err(No::SignIn));
            }
        }
    }

    fn waits_for(&self, server: &Server, called: &str) -> Result<Result<(), NoSignIn>> {
        let stage = Stage::new();
        let doing = format!("Waiting for you to sign in to {called}, in your browser");
        let waiting = stage.act("", &doing);
        waiting.more(&["  ⏎ open the page again   c copy its address   esc stop"]);
        let (stop, page) = (Stop::default(), Mutex::new(String::new()));
        let now = || page.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let open = |address: &str| {
            address.clone_into(&mut page.lock().unwrap_or_else(PoisonError::into_inner));
            if !self.desk.person.opens(address) {
                stage.hold(1, || {
                    look::point(&format!("Open this page to sign in: {}", plain(address)));
                });
            }
        };
        let on_key = |key: Key| {
            let address = now();
            let said = match key {
                Key::Leave => return stop.now(),
                _ if address.is_empty() => return,
                Key::Enter if apps::open_page(&address) => "opened again",
                Key::Letter('c') if clipboard::put(&address) => "address copied",
                _ => return,
            };
            waiting.doing(&format!("{doing} · {said}"));
        };
        let sign_in =
            || rv_mcp::sign_in(&server.name, &server.how, &self.vault, TO_SIGN_IN, &stop, open);
        look::meanwhile(on_key, sign_in)
    }
}

/// `GitHub` for `GITHUB_TOKEN`, or the server's own name.
fn whose_key(variable: &str, server: &Server) -> String {
    let service = services::service(variable).map(|service| service.name.to_owned());
    service.unwrap_or_else(|| {
        known::same_as(&server.how).map_or_else(|| title(server), |known| known.title.to_owned())
    })
}

/// `an OpenAI key`
fn a(name: &str) -> &'static str {
    if name.starts_with(['A', 'E', 'I', 'O', 'X', 'a', 'e', 'i', 'o']) { "an" } else { "a" }
}
