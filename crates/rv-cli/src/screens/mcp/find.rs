//! What a person means by the words behind `rv mcp add`.

use rv_core::{App, Error, Result};
use rv_keys::Value;
use rv_mcp::copied::{self, Draft};
use rv_mcp::known::{self, Known, Needs};
use rv_mcp::servers::tidy_name;
use rv_mcp::{How, Server};

use super::own::{self, From, Own};
use super::{Desk, nearest, place};
use crate::look::{self, Mark, Question, blue, grey, plain, typed};

/// Where rv knows a server from.
#[derive(Clone)]
pub(super) enum Origin {
    /// rv's own list, which was checked against the makers' sites.
    Known(&'static Known),
    /// Apps have it already.
    Apps(Vec<App>),
    /// It came with the project.
    Project,
    /// The person copied it.
    Copied,
    /// It was here before.
    Again,
    Typed,
}

/// A server that is not in rv yet.
pub(super) struct Found {
    pub(super) name: String,
    pub(super) draft: Draft,
    pub(super) origin: Origin,
    pub(super) signs_in: bool,
}

impl Found {
    fn new(name: &str, draft: Draft, origin: Origin) -> Self {
        Self { name: name.to_owned(), draft, origin, signs_in: false }
    }

    pub(super) fn known(known: &'static Known) -> Self {
        let missing = if let Needs::Key(key) = known.needs { vec![key.to_owned()] } else { vec![] };
        let (name, how) = (Some(known.name.to_owned()), known.how());
        let draft = Draft { name, how, secrets: vec![], missing, off: false };
        let signs_in = known.needs == Needs::SignIn;
        Self { signs_in, ..Self::new(known.name, draft, Origin::Known(known)) }
    }

    pub(super) fn own(own: Own) -> Self {
        let origin = match own.from {
            From::Apps(apps) => Origin::Apps(apps),
            From::Project(_) => Origin::Project,
        };
        Self::new(&own.name, own.draft, origin)
    }

    /// Whether nobody but the person themselves has looked at it. A program
    /// like this is started only after a yes.
    pub(super) const fn is_unchecked(&self) -> bool {
        matches!(self.origin, Origin::Copied | Origin::Project)
    }
}

/// What a word stands for.
pub(super) enum Meant {
    /// rv has it.
    There(Box<Server>),
    New(Box<Found>),
}

/// The server by this name: one that rv has, one of an app, of the project,
/// one that was here before, or one that rv knows.
pub(super) fn by_name(desk: &Desk<'_>, word: &str) -> Result<Option<Meant>> {
    let Some(name) = tidy_name(word) else { return Ok(None) };
    let all = desk.servers().all()?;
    // `jira` is Atlassian's.
    let known = known::find(&name);
    let is_it = |other: &str| other == name || known.is_some_and(|known| known.name == other);
    if let Some(server) = all.iter().find(|server| is_it(&server.name)) {
        return Ok(Some(Meant::There(Box::new(server.clone()))));
    }
    let new = |found| Ok(Some(Meant::New(Box::new(found))));
    if let Some(own) = own::outside(desk, &all).into_iter().find(|own| {
        is_it(&own.name) || own.draft.name.as_deref().and_then(tidy_name).as_deref() == Some(&name)
    }) {
        return new(Found::own(own));
    }
    // One that rv knows is that one, also after a try that failed.
    let is_known = |gone: &Server| known.is_some_and(|known| known.how() == gone.how);
    if let Some(gone) = desk.servers().recall(&name)?.filter(|gone| !is_known(gone)) {
        let missing = gone.keys.iter().chain(&gone.own).cloned().collect();
        let given = Some(gone.name.clone());
        let draft = Draft { name: given, how: gone.how, secrets: vec![], missing, off: false };
        let again = Found::new(&gone.name, draft, Origin::Again);
        return new(Found { signs_in: gone.signs_in, ..again });
    }
    known.map_or(Ok(None), |known| new(Found::known(known)))
}

/// The name that was nearly typed, among all that `add` understands.
pub(super) fn near(desk: &Desk<'_>, word: &str) -> Result<Option<String>> {
    let mut names: Vec<String> =
        known::in_order().iter().map(|known| known.name.to_owned()).collect();
    let all = desk.servers().all()?;
    names.extend(own::outside(desk, &all).into_iter().map(|own| own.name));
    names.extend(all.into_iter().map(|server| server.name));
    Ok(nearest(word, names.iter().map(String::as_str)).map(str::to_owned))
}

/// Whether a word is a name, and not an address or a program's file.
pub(super) fn is_name(word: &str) -> bool {
    tidy_name(word).as_deref() == Some(&word.to_lowercase())
}

/// Whether these words are the names of servers, one behind the other, and
/// not a program with its words.
pub(super) fn are_names(desk: &Desk<'_>, words: &[String]) -> Result<bool> {
    if words.len() < 2 || !words.iter().all(|word| is_name(word)) {
        return Ok(false);
    }
    for word in words {
        let is_one = known::closed(word).is_some() || by_name(desk, word)?.is_some();
        if !is_one && near(desk, word)?.is_none() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Offers the name that was nearly typed. `None` when it is not the one.
pub(super) fn offers(desk: &Desk<'_>, word: &str, near: &str) -> Option<String> {
    look::wrong(&format!("rv knows no server called {}.", plain(word)));
    let is_meant = desk.person.agrees(&Question::yes(&format!("Add {}?", blue(near))));
    is_meant.then(|| near.to_owned())
}

/// Says that a service lets rv not in.
pub(super) fn is_closed(title: &str) {
    look::result(Mark::Stopped, &format!("{title} lets in only apps it has approved"), "");
    look::detail("rv is not one of them yet, so nothing was added.");
}

/// The server at an address, or the one that a command starts.
pub(super) fn typed_out(words: &[String], name: Option<&str>) -> Result<Found> {
    let draft = match words {
        [word] => {
            let address = if word.contains("://") {
                word.clone()
            } else if ["localhost", "127."].iter().any(|here| word.starts_with(here)) {
                format!("http://{word}")
            } else {
                format!("https://{word}")
            };
            let is_address = !word.starts_with(['/', '.', '~']) && word.contains(['.', ':']);
            let draft = copied::typed(&[if is_address { address } else { word.clone() }]);
            draft.ok_or("rv does not understand this address.")
        }
        words => copied::typed(words).ok_or("rv does not understand this setup."),
    };
    let draft = draft.map_err(|what| Error::Usage {
        what: what.to_owned(),
        try_this: Some("rv mcp add https://mcp.acme.com/mcp"),
    })?;
    let name = name.map(str::to_owned).or_else(|| draft.called()).ok_or_else(no_name)?;
    Ok(Found::new(&name, draft, Origin::Typed))
}

pub(super) fn no_name() -> Error {
    Error::Usage {
        what: "Give it a name: letters, digits and dashes.".to_owned(),
        try_this: Some("rv mcp add --name acme https://mcp.acme.com/mcp"),
    }
}

/// Asks for an address or a setup from the server's own site. `None` when the
/// person gave up.
pub(super) fn given(desk: &Desk<'_>, name: Option<&str>) -> Result<Option<Meant>> {
    let ask = match name {
        Some(_) => "Paste it, or just copy it there",
        None => "Paste its address or setup, or just copy it",
    };
    let mut all = loop {
        let Some(text) = desk.person.gives(ask, "any app's setup works · esc cancels") else {
            return Ok(None);
        };
        // Somebody who types `stripe` means the one that rv knows.
        if name.is_none()
            && is_name(text.trim())
            && let Some(meant) = by_name(desk, text.trim())?
        {
            return Ok(Some(meant));
        }
        let all = copied::read(&text);
        if !all.is_empty() {
            if all.iter().any(|draft| !draft.secrets.is_empty()) && desk.person.wipes(&text) {
                look::detail("There is a key in it, so rv emptied the clipboard.");
            }
            break all;
        }
        let why = "That is no address or setup of a server. Try once more.";
        look::point(&format!("{} {why}", Mark::Partly));
    };
    let calls = |draft: &Draft| draft.called().unwrap_or_else(|| place(&draft.how));
    let named = all.iter().position(|draft| name.is_some() && draft.called().as_deref() == name);
    let at = match (all.len(), named) {
        (1, _) => 0,
        (_, Some(at)) => at,
        (count, None) => {
            look::point(&format!("There are {count} servers in it. Which one?"));
            look::blank();
            let names: Vec<String> = all.iter().map(calls).collect();
            let Some(at) = desk.person.picks(&names) else { return Ok(None) };
            at
        }
    };
    let draft = all.swap_remove(at.min(all.len().saturating_sub(1)));
    let name = name.map(str::to_owned).or_else(|| draft.called()).ok_or_else(no_name)?;
    Ok(Some(Meant::New(Box::new(Found::new(&name, draft, Origin::Copied)))))
}

/// `a program · npx -y acme-mcp`, or `mcp.acme.com`.
pub(super) fn kind_and_place(how: &How) -> String {
    match how {
        How::Program { .. } => format!("a program · {}", place(how)),
        How::Address { .. } => place(how),
    }
}

/// The first line about a server: `  Linear  its own server · mcp.linear.app`.
pub(super) fn introduces(found: &Found, title: &str) -> String {
    let at = kind_and_place(&found.draft.how);
    let is_site = found.draft.how.url().is_some();
    let what = match &found.origin {
        Origin::Known(_) if is_site => format!("its own server · {at}"),
        Origin::Known(_) | Origin::Copied | Origin::Typed => at,
        Origin::Apps(apps) => {
            format!("already in {}, now for every agent · {at}", super::names(apps))
        }
        Origin::Project => format!("came with this project · {at}"),
        Origin::Again => format!("as it was · {at}"),
    };
    format!("  {}  {}", look::bold(title), grey(&what))
}

/// Values by the variable they are for.
pub(super) type Values = Vec<(String, Value)>;

/// What to type for one that rv does not know.
pub(super) fn for_example() -> String {
    typed("rv mcp add https://mcp.acme.com/mcp")
}
