//! `rv keys add`: paste first, or with the name of the key.

use std::path::Path;

use rv_core::{Error, Result, redact};
use rv_keys::index::{self, Kept, Looks};
use rv_keys::known::{self, Service};
use rv_keys::store::{self, Store};
use rv_keys::{Key, KeyKind, Loan, Site, Value};

use super::paste::{self, Paste, Whose, notes};
use super::{
    Called, Desk, ends, files_with_keys, goes_to, hosts, in_store, place, sort, title, variable,
    while_it, word_for,
};
use crate::look::{self, Mark, Question, Tone, bold, grey};

/// Where a new value goes, when rv may have others under its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Spot {
    /// The first by this name.
    New,
    /// In the place of this one, for every project that has it.
    InPlaceOf(Box<Key>),
    /// Beside the others, for this project alone. It had this one before.
    Own(Option<Box<Key>>),
}

/// Adds a key. Without a name rv reads whose it is from the key itself.
pub(super) fn add(desk: &Desk<'_>, name: Option<&str>, site: Option<&str>) -> Result<()> {
    let Some(name) = name else {
        if site.is_some() {
            return Err(Error::Usage {
                what: "Which variable holds the key for that site?".to_owned(),
                try_this: Some("rv keys add ACME_API_KEY --for api.acme.com"),
            });
        }
        desk.person.check("add a key")?;
        look::header("keys add", &desk.place());
        let Some(paste) = paste::ask(desk, "Paste the key")? else { return desk.unchanged() };
        look::blank();
        if let Some((kept, value)) = keep_found(desk, paste, false)? {
            look::blank();
            look::fact("Name", &kept.key.name);
            finish(desk, &kept, &value, true);
        }
        return Ok(());
    };
    if redact::command(name) != name {
        return Err(Error::Usage {
            what: "This looks like the key itself.\nType rv keys add alone; rv then asks for the \
                   key, and it stays hidden."
                .to_owned(),
            try_this: Some("rv keys add"),
        });
    }
    // `rv keys add stripe` is about the variable that programs look for.
    let name = variable(name);
    known::check_name(name)?;
    let kind = known::kind(name);
    // The two halves of an AWS key are kept as one.
    let name = if kind == KeyKind::AwsSigning { known::AWS_SECRET } else { name };
    let site = site.map(|text| sites(text, kind)).transpose()?;
    named(desk, name, kind, site)
}

fn named(desk: &Desk<'_>, name: &str, kind: KeyKind, site: Option<Vec<Site>>) -> Result<()> {
    let all = Named::read(desk, name)?;
    let is_open = site.is_none();
    let sites = site
        .or_else(|| all.mine.as_ref().or_else(|| all.others.first()).map(|k| k.key.sites.clone()))
        .or_else(|| known::service(name).map(hosts));
    desk.person.check("add a key")?;
    look::header("keys add", &desk.place());
    let mut key = Key::new(name, sites.clone().unwrap_or_default(), kind);
    let called = known::service(name).map(|service| service.name.to_owned());
    let called = called.or_else(|| title(name)).unwrap_or_else(|| Called::of(&key).name);
    look::say(&format!("  {}  {}", bold(&called), grey(name)));
    look::blank();
    let asks_site = sites.is_none();
    if asks_site {
        let (ask, hint) = site_question(kind);
        let Some(sites) = ask_site(desk, ask, hint, kind) else { return desk.unchanged() };
        key.sites = sites;
    }

    let mut spot = all.spot();
    let mut ask = "Paste the key".to_owned();
    match &all.mine {
        Some(mine) if all.is_shared => {
            let Some(chosen) = whose_turn(desk, mine) else { return desk.unchanged() };
            spot = chosen;
            "Paste the new key".clone_into(&mut ask);
        }
        Some(_) => "Paste the new key".clone_into(&mut ask),
        None if all.others.is_empty() => {}
        None => {
            match the_same(desk, &all.others) {
                Which::Same(kept) => {
                    index::allow(&desk.paths.keys(), &kept.key.filed(), &desk.project)?;
                    look::success(&format!("{called} works in {} too", desk.place()), "");
                    start_with_it(desk);
                    return Ok(());
                }
                Which::Different => {}
                Which::No => return desk.unchanged(),
            }
            ask = format!("Paste the key for {}", desk.place());
        }
    }

    let value = loop {
        if kind == KeyKind::AwsSigning {
            let Some(id) = desk.person.types("Paste the access key id (AKIA…)")? else {
                return desk.unchanged();
            };
            let Some(pair) = secret_for(desk, &id)? else { return desk.unchanged() };
            break pair;
        }
        let Some(paste) = paste::ask(desk, &ask)? else { return desk.unchanged() };
        let wanted = known::of(&key);
        match elsewhere(&paste, wanted, is_open) {
            None => break paste.value,
            Some(service) => match not_that_one(desk, service, &called, all.mine.is_some()) {
                Instead::KeepIt => {
                    let paste = Paste { variable: None, ..paste };
                    if let Some((kept, value)) = keep_found(desk, paste, true)? {
                        still_in_a_file(desk, &kept.key, &value);
                        let word = word_for(&key, &[]);
                        desk.next(&format!("Now the {called} one"), &format!("rv keys add {word}"));
                    }
                    return Ok(());
                }
                Instead::Again => {}
                Instead::No => return desk.unchanged(),
            },
        }
    };
    look::blank();
    let Some(kept) = keep(desk, &key, &value, &spot, "")? else { return Ok(()) };
    let with_facts = asks_site || !is_open;
    if with_facts {
        look::blank();
    }
    finish(desk, &kept, &value, with_facts);
    Ok(())
}

/// The keys by one name, and which of them works here.
pub(super) struct Named {
    pub(super) mine: Option<Kept>,
    pub(super) others: Vec<Kept>,
    /// Whether the one that works here works in other projects too.
    pub(super) is_shared: bool,
}

impl Named {
    pub(super) fn read(desk: &Desk<'_>, name: &str) -> Result<Self> {
        let mut others: Vec<Kept> =
            desk.keys()?.into_iter().filter(|kept| kept.key.name == name).collect();
        let mine = index::serving(others.clone(), &desk.here).pop();
        others.retain(|kept| mine.as_ref().is_none_or(|mine| mine.key != kept.key));
        let is_shared = mine
            .as_ref()
            .is_some_and(|mine| mine.folders.iter().any(|folder| *folder != desk.project));
        Ok(Self { mine, others, is_shared })
    }

    /// Where a value goes when nobody is asked.
    pub(super) fn spot(&self) -> Spot {
        match &self.mine {
            Some(mine) => Spot::InPlaceOf(Box::new(mine.key.clone())),
            None if self.others.is_empty() => Spot::New,
            None => Spot::Own(None),
        }
    }
}

enum Which<'a> {
    Same(&'a Kept),
    Different,
    No,
}

/// The project has no key by this name, and others do.
fn the_same<'a>(desk: &Desk<'_>, others: &'a [Kept]) -> Which<'a> {
    for kept in others {
        let has = match (sort(&kept.looks), &kept.looks.ending) {
            ("", None) => "has one".to_owned(),
            ("", Some(_)) => format!("has one that {}", ends(&kept.looks)),
            (sort, None) => format!("has a {sort}"),
            (sort, Some(end)) => format!("has a {sort} ending in {}", look::plain(end)),
        };
        look::fact(&super::folders(kept, desk.paths), &has);
    }
    look::blank();
    let same: Vec<String> = match others {
        [_] => vec!["The same".to_owned()],
        all => all.iter().map(|one| format!("as in {}", super::folders(one, desk.paths))).collect(),
    };
    let answers: Vec<&str> =
        same.iter().map(String::as_str).chain(["a different one", "no"]).collect();
    let ask = format!("Which key for {}?", desk.place());
    let answer =
        desk.person.answers(&Question { ask: &ask, answers: &answers, usual: 0, note: "" });
    match others.get(answer) {
        Some(kept) => Which::Same(kept),
        None if answer == others.len() => Which::Different,
        None => Which::No,
    }
}

/// The key that works here works elsewhere too. `None` when the person wants
/// neither.
fn whose_turn(desk: &Desk<'_>, mine: &Kept) -> Option<Spot> {
    look::fact("Works in", &super::folders(mine, desk.paths));
    look::blank();
    let here = desk.place();
    let question = Question {
        ask: "Where is the new key for?",
        answers: &[&format!("only {here}"), "everywhere it works", "no"],
        usual: 0,
        note: "",
    };
    let old = Box::new(mine.key.clone());
    match desk.person.answers(&question) {
        0 => Some(Spot::Own(Some(old))),
        1 => Some(Spot::InPlaceOf(old)),
        _ => None,
    }
}

/// The service this key belongs to, when that is not the one it was pasted
/// for. A person who named the site knows better than rv.
pub(super) fn elsewhere(
    paste: &Paste,
    wanted: Option<&Service>,
    is_open: bool,
) -> Option<&'static Service> {
    let Whose::Service(service) = paste::whose(paste.value.expose()) else { return None };
    let is_other = wanted.is_none_or(|wanted| wanted.name != service.name);
    (is_open && is_other).then_some(service)
}

pub(super) enum Instead {
    KeepIt,
    Again,
    No,
}

/// Says that this is another service's key, and asks what to do with it.
pub(super) fn not_that_one(
    desk: &Desk<'_>,
    service: &Service,
    wanted: &str,
    has_one: bool,
) -> Instead {
    let (a, name) = (article(service.name), service.name);
    let not = article(wanted);
    let left = if has_one {
        format!("Nothing was kept, and your {wanted} key is as it was.")
    } else {
        "Nothing was kept.".to_owned()
    };
    look::blank();
    look::bar(Tone::Amber, &format!("That is {a} {name} key, not {not} {wanted} one."), "", &left);
    look::blank();
    let ask = format!("Keep it as {name}?");
    let question =
        Question { ask: &ask, answers: &["Yes", "paste again", "no"], usual: 0, note: "" };
    match desk.person.answers(&question) {
        0 => Instead::KeepIt,
        1 => Instead::Again,
        _ => Instead::No,
    }
}

fn article(name: &str) -> &'static str {
    if name.starts_with(['A', 'E', 'I', 'O', 'X']) { "an" } else { "a" }
}

/// For a key that was pasted in the place of another service's.
pub(super) fn keep_instead(desk: &Desk<'_>, paste: Paste) -> Result<()> {
    if let Some((kept, value)) = keep_found(desk, Paste { variable: None, ..paste }, true)? {
        still_in_a_file(desk, &kept.key, &value);
        start_with_it(desk);
    }
    Ok(())
}

/// Keeps a key by what it says about itself, and asks for what it does not.
/// `None` when it was not kept, and that was said. `says_name` is whether the
/// line about it has its variable.
fn keep_found(desk: &Desk<'_>, paste: Paste, says_name: bool) -> Result<Option<(Kept, Value)>> {
    let nothing = || desk.unchanged().map(|()| None);
    let named = paste.variable.as_deref().filter(|name| known::check_name(name).is_ok());
    let (key, value) = match paste::whose(paste.value.expose()) {
        Whose::Service(service) => {
            let name = named.unwrap_or(service.variable);
            (Key::new(name, hosts(service), KeyKind::Sent), paste.value)
        }
        Whose::Aws => {
            let Some(value) = secret_for(desk, &paste.value)? else { return nothing() };
            let kind = KeyKind::AwsSigning;
            let (ask, hint) = site_question(kind);
            let Some(sites) = ask_site(desk, ask, hint, kind) else { return nothing() };
            (Key::new(known::AWS_SECRET, sites, kind), value)
        }
        _ => {
            let name = match named {
                Some(name) => name.to_owned(),
                None => match ask_name(desk) {
                    Some(name) => name,
                    None => return nothing(),
                },
            };
            let sites = match known::service(&name) {
                Some(service) => hosts(service),
                None => {
                    let (ask, hint) = site_question(KeyKind::Sent);
                    match ask_site(desk, ask, hint, KeyKind::Sent) {
                        Some(sites) => sites,
                        None => return nothing(),
                    }
                }
            };
            (Key::new(&name, sites, KeyKind::Sent), paste.value)
        }
    };
    let all = Named::read(desk, &key.name)?;
    let mut spot = all.spot();
    let store = desk.store()?;
    let holds = |kept: &Kept| is_value(&*store, kept, &value);
    if let Some(mine) = &all.mine {
        if holds(mine) {
            already(mine);
            return Ok(None);
        }
        if all.is_shared {
            let Some(chosen) = whose_turn(desk, mine) else { return nothing() };
            spot = chosen;
        } else {
            let called = Called::of(&mine.key).name;
            let which = notes(&["", &ends(&mine.looks)]);
            let which = if which.is_empty() { which } else { format!(" that {which}") };
            let ask = format!("Replace the {called} key{which}?");
            if desk.person.answers(&Question::yes(&ask)) != 0 {
                return nothing();
            }
        }
    } else if let Some(same) = all.others.iter().find(|kept| holds(kept)) {
        index::allow(&desk.paths.keys(), &same.key.filed(), &desk.project)?;
        let called = Called::of(&same.key).name;
        look::success(&format!("{called} works in {} too", desk.place()), "");
        start_with_it(desk);
        return Ok(None);
    }
    drop(store);
    let name = if says_name { &*key.name } else { "" };
    let kept = keep(desk, &key, &value, &spot, name)?;
    Ok(kept.map(|kept| (kept, value)))
}

pub(super) fn already(kept: &Kept) {
    let called = Called::of(&kept.key).name;
    look::result(Mark::On, &format!("rv has this {called} key already"), "it works here");
}

/// Whether a key has this value. One that cannot be read has not.
pub(super) fn is_value(store: &dyn Store, kept: &Kept, value: &Value) -> bool {
    store::lend(store, &kept.key).is_ok_and(|loan| loan.value.expose() == value.expose())
}

fn ask_name(desk: &Desk<'_>) -> Option<String> {
    loop {
        let name = desk.person.says("Which variable holds it?", "such as ACME_API_KEY")?;
        // Somebody who types `stripe` means its variable.
        let name = variable(name.trim()).to_owned();
        if redact::command(&name) == name && known::check_name(&name).is_ok() {
            return Some(name);
        }
        let why = "That can't be a variable. It has letters, digits and _, like ACME_API_KEY.";
        look::point(&format!("{} {why}", Mark::Partly));
    }
}

const fn site_question(kind: KeyKind) -> (&'static str, &'static str) {
    match kind {
        KeyKind::Sent => ("Which site is it for?", "such as api.acme.com"),
        KeyKind::AwsSigning => {
            ("Which part of AWS is it for?", "such as s3.eu-central-1.amazonaws.com")
        }
    }
}

/// Asks until it is the full name of a site.
pub(super) fn ask_site(desk: &Desk<'_>, ask: &str, hint: &str, kind: KeyKind) -> Option<Vec<Site>> {
    loop {
        let text = desk.person.says(ask, hint)?;
        let example = hint.trim_start_matches("such as ");
        let why = match sites(&text, kind) {
            Ok(sites) if kind == KeyKind::AwsSigning && !are_amazons(&sites) => {
                format!("That is not a part of AWS. It looks like {example}.")
            }
            Ok(sites) => return Some(sites),
            Err(_) if !text.contains("://") && !text.contains('.') => {
                format!("That is not a full name. It looks like {example}.")
            }
            Err(why) => why.to_string().lines().next().unwrap_or_default().to_owned(),
        };
        look::point(&format!("{} {}", Mark::Partly, look::plain(&why)));
    }
}

fn are_amazons(sites: &[Site]) -> bool {
    sites.iter().all(|site| site.host.contains(".amazonaws.com"))
}

fn sites(text: &str, kind: KeyKind) -> Result<Vec<Site>> {
    text.split(',').map(|one| known::site(one, kind)).collect()
}

/// Asks for the second half of an AWS key.
fn secret_for(desk: &Desk<'_>, id: &Value) -> Result<Option<Value>> {
    let secret = desk.person.types("Paste the secret access key")?;
    Ok(secret.map(|secret| Value::new(format!("{}:{}", id.expose(), secret.expose()))))
}

/// Puts a value into the store and lets this project use it. The key as it is
/// filed.
pub(super) fn put(
    desk: &Desk<'_>,
    store: &dyn Store,
    key: &Key,
    value: &Value,
    spot: &Spot,
) -> Result<Key> {
    let folder = desk.paths.keys();
    let which = match spot {
        Spot::New => None,
        Spot::InPlaceOf(old) => old.which.clone(),
        Spot::Own(_) => Some(own_word(&desk.project, &desk.keys()?, &key.name)),
    };
    let key = Key { which, ..key.clone() };
    store::add(&folder, store, &key, value)?;
    index::allow(&folder, &key.filed(), &desk.project)?;
    if let Spot::Own(Some(old)) = spot {
        index::disallow(&folder, &old.filed(), &desk.project)?;
    }
    Ok(key)
}

/// Puts a value into the store, lets this project use it, and says so. `None`
/// when rv had it already. `name` stands beside it.
fn keep(
    desk: &Desk<'_>,
    key: &Key,
    value: &Value,
    spot: &Spot,
    name: &str,
) -> Result<Option<Kept>> {
    let store = desk.store()?;
    let there = in_store(&*store);
    if let Spot::InPlaceOf(old) = spot {
        let is_same = store::lend(&*store, old)
            .is_ok_and(|l| l.value.expose() == value.expose() && l.key.sites == key.sites);
        if is_same {
            let kept = desk.keys()?.into_iter().find(|kept| kept.key == **old);
            kept.iter().for_each(already);
            return Ok(None);
        }
    }
    let key = while_it(&format!("Putting it {there}"), || put(desk, &*store, key, value, spot))?;
    let looks = Looks::of(value);
    let called = Called::of(&key).name;
    let wiped = if desk.person.wipes(value.expose()) { "clipboard emptied" } else { "" };
    if matches!(spot, Spot::Own(_)) {
        let ready = format!("{called} is ready in {}", desk.place());
        look::success(&ready, &notes(&[name, sort(&looks), &ends(&looks), wiped]));
        let others = Named::read(desk, &key.name)?.others;
        look::detail(&match &*others {
            [one] => format!("{} keeps its own.", super::folders(one, desk.paths)),
            _ => "The other projects keep theirs.".to_owned(),
        });
    } else {
        look::success(&format!("{called} is ready"), &notes(&[name, sort(&looks), &there, wiped]));
    }
    if let Some(service) = known::of(&key).filter(|_| key.kind == KeyKind::Sent)
        && !paste::is_usual(service, value.expose())
    {
        let starts = service.starts.first().copied().unwrap_or_default();
        look::point(&format!(
            "{} It does not look like the keys of {}, which start with {starts}. Check it with \
             one call.",
            Mark::Partly,
            service.name
        ));
    }
    Ok(desk.keys()?.into_iter().find(|kept| kept.key == key))
}

/// Every program can read it there.
fn still_in_a_file(desk: &Desk<'_>, key: &Key, value: &Value) {
    let Ok(loan) = Loan::new(key.clone(), value.clone()) else { return };
    let Some((file, _, line)) = files_with_keys(&[loan], &desk.here).into_iter().next() else {
        return;
    };
    let at = line.map(|line| format!(", on line {line}")).unwrap_or_default();
    look::blank();
    look::bar(
        Tone::Amber,
        &format!("{file} still holds the real key{at}."),
        "",
        &format!("Every program can read it there. {} takes it out.", {
            look::typed(&format!("rv keys add {file}"))
        }),
    );
}

/// A word for the key that only this project has: its folder's name.
fn own_word(project: &Path, all: &[Kept], name: &str) -> String {
    let folder = project.file_name().map(|name| name.to_string_lossy()).unwrap_or_default();
    let letter = |c: char| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' };
    let word: String = folder.chars().map(letter).take(40).collect();
    let word = if word.trim_matches('-').is_empty() { "own".to_owned() } else { word };
    let is_free = |word: &str| {
        all.iter().all(|kept| kept.key.name != name || kept.key.which.as_deref() != Some(word))
    };
    let more = (2..).map(|number| format!("{word}-{number}"));
    std::iter::once(word.clone()).chain(more).find(|word| is_free(word)).unwrap_or(word)
}

/// What a new key does, and what to type now.
fn finish(desk: &Desk<'_>, kept: &Kept, value: &Value, with_facts: bool) {
    if with_facts {
        look::fact("Goes to", &goes_to(&kept.key.sites));
        look::fact("Works in", &place(&desk.project, desk.paths));
    }
    still_in_a_file(desk, &kept.key, value);
    start_with_it(desk);
}

fn start_with_it(desk: &Desk<'_>) {
    desk.next("Start an agent with it", "rv claude");
}
