//! `rv keys`: the list, and what a person can do with a key.

mod add;
pub(super) mod bring;
mod copy;
mod env;
mod list;
mod page;
pub(super) mod paste;
mod remove;
mod swap;
#[cfg(test)]
mod tests;
pub(super) mod uses;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;

use rv_box::run::{Record, Run};
use rv_core::{Error, Paths, Result};
use rv_keys::index::{self, Kept};
use rv_keys::known::{self, Service};
use rv_keys::scrub::Scrubber;
use rv_keys::store::{self, Store};
use rv_keys::{Key, KeyKind, Loan, Site, Value, hidden_or_none};
use rv_mcp::{Server, Servers};
use serde_json::json;

use super::{clipboard, log, mcp};
use crate::args::Keys;
use crate::look::{self, Key as Press, List, Question, Row, Stage, blue, bold, grey, typed};
use crate::{person, typo};

use paste::notes;

/// Lists the keys, or does something with one. A value is typed into rv,
/// never put on the command line.
pub(super) fn show(action: Option<Keys>, json: bool, paths: &Paths) -> Result<ExitCode> {
    let desk = Desk::new(paths, &AtTheTerminal, here()?);
    match action {
        Some(Keys::List { json: true }) => as_json(&desk, None),
        None | Some(Keys::List { .. }) if json => as_json(&desk, None),
        None | Some(Keys::List { .. }) => list::show(&desk, None),
        Some(Keys::One(words)) => match &*words {
            [word, option] if option == "--json" => as_json(&desk, Some(word)),
            [word] if json => as_json(&desk, Some(word)),
            words => one(words, &desk),
        },
        Some(Keys::Add { name, site }) => match name.as_deref() {
            Some(file) if env::is_file(file) => env::add(&desk, Path::new(file), None),
            name => add::add(&desk, name, site.as_deref()),
        }
        .map(|()| ExitCode::SUCCESS),
        Some(Keys::Swap { name }) => with(&desk, &name, "swap", swap::swap),
        Some(Keys::Copy { name }) => with(&desk, &name, "copy", copy::copy),
        Some(Keys::Remove { name }) => with(&desk, &name, "remove", remove::remove),
    }
}

/// Whoever answers rv's questions, and the place their keys go.
trait Person {
    /// An error when no person can be asked. `deed` is what only they can do.
    fn check(&self, deed: &str) -> Result<()>;
    /// The answer's place in the question's list.
    fn answers(&self, question: &Question<'_>) -> usize;
    /// Something that must not show. `None` when they gave up.
    fn types(&self, question: &str) -> Result<Option<Value>>;
    /// Something that may show, such as a site. `None` when they gave up.
    fn says(&self, question: &str, hint: &str) -> Option<String>;
    /// Which of these rows. `rows` draws them, `below` says what stands under
    /// them. `None` when they gave up.
    fn picks(&self, rows: Rows<'_>, picked: Vec<bool>, below: &str) -> Option<Vec<bool>>;
    /// The store of this computer.
    fn store(&self, folder: &Path) -> Result<Arc<dyn Store>>;
    /// Empties the clipboard when it holds this. Whether it did.
    fn wipes(&self, copied: &str) -> bool;
    /// Opens a page in their browser. Whether that worked.
    fn opens(&self, page: &str) -> bool;
}

type Rows<'a> = &'a dyn Fn(&[bool]) -> Vec<Row>;

struct AtTheTerminal;

impl Person for AtTheTerminal {
    fn check(&self, deed: &str) -> Result<()> {
        person::check(deed)
    }

    fn answers(&self, question: &Question<'_>) -> usize {
        question.put()
    }

    fn types(&self, question: &str) -> Result<Option<Value>> {
        let hidden = paste::with_hint(question, "it stays hidden · esc cancels");
        let value = hidden_or_none(&look::asking(&hidden))?;
        if let Some(value) = &value {
            let shown = paste::with_hint(question, &paste::ending(value));
            look::instead(&look::asking(&shown));
        }
        Ok(value)
    }

    fn says(&self, question: &str, hint: &str) -> Option<String> {
        look::text(question, hint)
    }

    fn picks(&self, rows: Rows<'_>, mut picked: Vec<bool>, below: &str) -> Option<Vec<bool>> {
        let mut list = List::new(rows(&picked), "↑↓ move   space pick   ⏎ add them   esc");
        let below = if below.is_empty() { Vec::new() } else { vec![format!("  {}", grey(below))] };
        loop {
            let (at, press) = list.wait(&[Press::Enter, Press::Letter(' ')], &|_| below.clone());
            match press {
                Press::Letter(_) => {
                    if let Some(one) = picked.get_mut(at) {
                        *one = !*one;
                    }
                    list.change(rows(&picked));
                }
                Press::Enter => {
                    list.leave();
                    return Some(picked);
                }
                _ => {
                    list.leave();
                    return None;
                }
            }
        }
    }

    fn store(&self, folder: &Path) -> Result<Arc<dyn Store>> {
        store::open(folder).map(Arc::from)
    }

    fn wipes(&self, copied: &str) -> bool {
        clipboard::wipe_if(copied)
    }

    fn opens(&self, page: &str) -> bool {
        mcp::open_page(page)
    }
}

/// Where a person works on their keys.
struct Desk<'a> {
    paths: &'a Paths,
    person: &'a dyn Person,
    /// The folder they are in.
    here: PathBuf,
    /// The project it belongs to.
    project: PathBuf,
    /// The list comes back after each step, so no step says what to type
    /// next.
    stays: bool,
}

impl<'a> Desk<'a> {
    fn new(paths: &'a Paths, person: &'a dyn Person, here: PathBuf) -> Self {
        let project = index::project(&here);
        Self { paths, person, here, project, stays: false }
    }

    fn keys(&self) -> Result<Vec<Kept>> {
        index::load(&self.paths.keys())
    }

    fn store(&self) -> Result<Arc<dyn Store>> {
        self.person.store(&self.paths.keys())
    }

    /// `~/shop`
    fn place(&self) -> String {
        place(&self.project, self.paths)
    }

    fn next(&self, say: &str, command: &str) {
        if !self.stays {
            look::next(say, command);
        }
    }

    fn unchanged(&self) -> Result<()> {
        look::detail("Nothing changed.");
        Ok(())
    }

    /// The boxes that use this key now.
    fn boxes(&self, kept: &Kept) -> Vec<Record> {
        let boxes = Run::others(self.paths).map(|others| others.at_work).unwrap_or_default();
        let all = self.keys().unwrap_or_default();
        let uses = |record: &Record| {
            let serving = index::serving(all.clone(), &record.copy.project);
            serving.iter().any(|one| one.key == kept.key)
        };
        boxes.into_iter().map(|one| one.record).filter(uses).collect()
    }

    /// The MCP servers with a value of their own under this name. rv gave it
    /// to them when they were added, and it is not the one in the list.
    fn copies(&self, kept: &Kept) -> Option<String> {
        self.servers_with(|server| server.own.contains(&kept.key.name))
    }

    /// The MCP servers that rv gives a key by this name: `the stripe MCP
    /// server`.
    fn servers(&self, kept: &Kept) -> Option<String> {
        self.servers_with(|server| server.keys.contains(&kept.key.name))
    }

    fn servers_with(&self, is_one: impl Fn(&Server) -> bool) -> Option<String> {
        let all = Servers::at(self.paths.servers()).all().unwrap_or_default();
        let needs = all.iter().filter(|server| is_one(server));
        let names: Vec<String> = needs.map(|server| look::plain(&server.name)).collect();
        match &*names {
            [] => None,
            [one] => Some(format!("the {one} MCP server")),
            all => Some(format!("the {} MCP servers", look::and(all))),
        }
    }

    /// Whether the service did not take this key lately.
    fn is_turned_away(&self, kept: &Kept) -> bool {
        let all = self.keys().unwrap_or_default();
        let used = uses::of(&all, self.paths);
        all.iter().zip(used).any(|(one, used)| one.key == kept.key && used.is_turned_away())
    }

    /// Says that the old value still opens the service, and offers the page
    /// where a person deletes it.
    fn still_works(&self, key: &Key, what: &str) {
        let service = known::of(key);
        let at = service.map_or_else(|| places(&key.sites), |service| service.name.to_owned());
        look::blank();
        let still = bold(&format!("{what} still works at {at}"));
        look::point(
            look::bar_line(look::Tone::Amber, &format!("{still} until you delete it there."))
                .trim_start(),
        );
        let Some(page) = service.map(|service| service.page).filter(|page| !page.is_empty()) else {
            return;
        };
        look::blank();
        if self.person.answers(&Question::yes(&format!("Open {at}'s key page?"))) == 0 {
            let page_name = page.trim_start_matches("https://").trim_start_matches("www.");
            let said = if self.person.opens(page) { "Opened" } else { "No browser opened. It is" };
            look::detail(&format!("{said} {page_name}"));
        }
    }
}

/// `Stripe`
pub(super) fn called(key: &Key) -> String {
    Called::of(key).name
}

/// How a screen calls a key.
struct Called {
    /// `Stripe`, or `Acme` for `ACME_API_KEY`.
    name: String,
    /// `STRIPE_SECRET_KEY`
    variable: String,
}

impl Called {
    fn of(key: &Key) -> Self {
        let name = if key.kind == KeyKind::AwsSigning {
            "AWS".to_owned()
        } else if let Some(service) = known::of(key) {
            service.name.to_owned()
        } else {
            title(&key.name).unwrap_or_else(|| {
                let site = key.sites.first().map(ToString::to_string).unwrap_or_default();
                site.strip_prefix("api.").unwrap_or(&site).to_owned()
            })
        };
        Self { name, variable: key.name.clone() }
    }

    /// `  Stripe  now ends in mnop`
    fn with(&self, note: &str) -> String {
        format!("  {}  {}", bold(&self.name), grey(note))
    }
}

/// `Acme` for `ACME_API_KEY`. `None` when the name says nothing else.
fn title(variable: &str) -> Option<String> {
    const NO_NAMES: [&str; 10] =
        ["API", "KEY", "TOKEN", "SECRET", "ACCESS", "AUTH", "PRIVATE", "BOT", "PAT", "ID"];
    let words = variable.split('_').filter(|word| {
        !word.is_empty() && !NO_NAMES.iter().any(|other| word.eq_ignore_ascii_case(other))
    });
    let name = words.map(|word| look::sentence(&word.to_ascii_lowercase())).collect::<Vec<_>>();
    (!name.is_empty()).then(|| name.join(" "))
}

/// What a person types for a key: `stripe`, or the variable when that is not
/// clear among these.
pub(super) fn word_for(key: &Key, all: &[&Key]) -> String {
    let called = Called::of(key).name;
    let word = called.to_lowercase();
    let is_usual = known::service(&word).is_some_and(|service| service.variable == key.name);
    let others = all.iter().filter(|other| other.name != key.name);
    let is_alone = others.into_iter().all(|other| Called::of(other).name != called);
    if is_usual && is_alone && !word.contains(' ') { word } else { key.name.clone() }
}

/// `test key`, or nothing.
const fn sort(looks: &index::Looks) -> &'static str {
    if looks.is_test { "test key" } else { "" }
}

/// `ends in mnop`, or nothing.
fn ends(looks: &index::Looks) -> String {
    looks.ending.as_ref().map(|end| format!("ends in {}", look::plain(end))).unwrap_or_default()
}

/// One object for each key. The value is nowhere in it.
fn as_json(desk: &Desk<'_>, only: Option<&str>) -> Result<ExitCode> {
    let all = desk.keys()?;
    let all = match only {
        Some(word) => match found(word, &all, &desk.here) {
            Found::One(kept) => vec![*kept],
            other => return other.refuse("keys"),
        },
        None => all,
    };
    let serving = index::serving(desk.keys()?, &desk.here);
    for (kept, used) in all.iter().zip(uses::of(&all, desk.paths)) {
        let sites: Vec<String> = kept.key.sites.iter().map(ToString::to_string).collect();
        let folders: Vec<_> = kept.folders.iter().map(|at| at.display().to_string()).collect();
        look::data(&log::escaped(&json!({
            "name": kept.key.name,
            "service": Called::of(&kept.key).name,
            "sites": sites,
            "folders": folders,
            "works_here": serving.iter().any(|one| one.key == kept.key),
            "is_test": kept.looks.is_test,
            "since": kept.since,
            "used_at": used.last.map(|(_, at)| at),
            "used_by": used.last.and_then(|(host, _)| host),
            "turned_away": used.is_turned_away(),
        })));
    }
    Ok(ExitCode::SUCCESS)
}

/// `rv keys stripe`: the page of one key.
fn one(words: &[String], desk: &Desk<'_>) -> Result<ExitCode> {
    let word = if let [word] = words { word } else { "" };
    match found(word, &desk.keys()?, &desk.here) {
        Found::One(kept) => list::show(desk, Some(*kept)),
        Found::Near(_, right, command) if look::is_for_a_person() && person::is_here() => {
            look::wrong(NO_SUCH_KEY);
            let ask = format!("Open {}?", blue(&typed(&command)));
            if desk.person.answers(&Question::yes(&ask)) == 0 {
                look::blank();
                return list::show(desk, Some(*right));
            }
            look::next("Your keys", "rv keys");
            Ok(ExitCode::from(NOT_FOUND))
        }
        other => other.refuse("keys"),
    }
}

/// Does something with the key that this word means.
fn with(
    desk: &Desk<'_>,
    word: &str,
    verb: &str,
    act: impl Fn(&Desk<'_>, &Kept) -> Result<()>,
) -> Result<ExitCode> {
    match found(word, &desk.keys()?, &desk.here) {
        Found::One(kept) => {
            desk.person.check(&format!("{verb} a key"))?;
            act(desk, &kept).map(|()| ExitCode::SUCCESS)
        }
        other => other.refuse(&format!("keys {verb}")),
    }
}

const NO_SUCH_KEY: &str = "rv keeps no key by that name.";
/// As for every other error about something that is not there.
const NOT_FOUND: u8 = 2;

/// What a word means among the keys.
enum Found {
    One(Box<Kept>),
    /// These all go by it.
    Many(Vec<String>),
    /// Nothing. Its name is nearly this, with the key and `rv keys stripe`.
    Near(String, Box<Kept>, String),
    Nothing,
}

impl Found {
    /// Says why no key is meant. `words` stand between `rv` and the name.
    fn refuse(self, words: &str) -> Result<ExitCode> {
        let see = ("See your keys".to_owned(), "rv keys".to_owned());
        let (message, (say, command)) = match self {
            Self::Many(names) => {
                (format!("More than one key goes by that name: {}.", look::and(&names)), see)
            }
            Self::Near(name, _, command) => {
                let command = command.replacen("rv keys", &format!("rv {words}"), 1);
                (NO_SUCH_KEY.to_owned(), (format!("Did you mean {name}?"), command))
            }
            _ => (NO_SUCH_KEY.to_owned(), see),
        };
        look::unknown("not_found", &message, Some((&say, &command)));
        Ok(ExitCode::from(NOT_FOUND))
    }
}

/// The key a person means by its variable, or by its service. The one that
/// works where they are comes before those of other projects.
fn found(word: &str, all: &[Kept], here: &Path) -> Found {
    let word = if word == known::AWS_KEY_ID { known::AWS_SECRET } else { word };
    let is_named = |kept: &&Kept| kept.key.name == word;
    let is_called = |kept: &&Kept| Called::of(&kept.key).name.eq_ignore_ascii_case(word);
    let mut meant: Vec<Kept> = all.iter().filter(is_named).cloned().collect();
    if meant.is_empty() {
        meant = all.iter().filter(is_called).cloned().collect();
    }
    let works = index::serving(meant.clone(), here);
    let mut meant = if works.is_empty() { meant } else { works };
    if meant.len() == 1 {
        return meant.pop().map_or(Found::Nothing, |kept| Found::One(Box::new(kept)));
    }
    if !meant.is_empty() {
        let mut names: Vec<String> = meant.into_iter().map(|kept| kept.key.name).collect();
        names.dedup();
        return Found::Many(names);
    }
    let slips = |kept: &Kept| {
        let called = Called::of(&kept.key).name.to_lowercase();
        let typed = word.to_lowercase();
        typo::slips(&typed, &called).min(typo::slips(&typed, &kept.key.name.to_lowercase()))
    };
    // Two letters of `exa` are nearly all of it.
    let most = if word.chars().count() > 4 { 2 } else { 1 };
    let near = all.iter().min_by_key(|kept| slips(kept)).filter(|kept| slips(kept) <= most);
    near.map_or(Found::Nothing, |kept| {
        let keys: Vec<&Key> = all.iter().map(|kept| &kept.key).collect();
        let command = format!("rv keys {}", word_for(&kept.key, &keys));
        Found::Near(Called::of(&kept.key).name, Box::new(kept.clone()), command)
    })
}

/// `in Keychain`, without opening it.
fn held_in(paths: &Paths) -> &'static str {
    let is_sealed = paths.keys().join("values.age").exists();
    match (is_sealed, cfg!(target_os = "macos")) {
        (true, _) => "in a sealed file",
        (false, true) => "in Keychain",
        (false, false) => "in your keyring",
    }
}

/// `in Keychain`
pub(super) fn in_store(store: &dyn Store) -> String {
    let called = store.called();
    let called = called.strip_prefix("The ").unwrap_or(called);
    match called.strip_prefix("This ") {
        Some(rest) => format!("in this {rest}"),
        None => format!("in {called}"),
    }
}

/// Shows what rv does while the store works.
pub(super) fn while_it<T>(doing: &str, work: impl FnOnce() -> Result<T>) -> Result<T> {
    let stage = Stage::new();
    let step = stage.act("", doing);
    let done = work();
    if done.is_ok() {
        step.shown();
    }
    drop(stage);
    done
}

/// `stripe` is `STRIPE_SECRET_KEY`. Everything else is a name already.
fn variable(name: &str) -> &str {
    if name.eq_ignore_ascii_case("aws") {
        return known::AWS_SECRET;
    }
    let service = known::service(name).filter(|_| !name.contains('_'));
    service.map_or(name, |service| service.variable)
}

fn goes_to(sites: &[Site]) -> String {
    format!("{} {}", places(sites), grey("and nowhere else"))
}

fn hosts(service: &Service) -> Vec<Site> {
    service.hosts.iter().map(|host| Site::new(host)).collect()
}

/// The `.env` files right in this folder that hold a real value: then an
/// agent can read it there, whatever rv does. The file, the key's name and
/// the line.
pub(super) fn files_with_keys(
    loans: &[Loan],
    folder: &Path,
) -> Vec<(String, String, Option<usize>)> {
    const LARGEST: u64 = 1024 * 1024;
    let mut found = Vec::new();
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let file = entry.file_name().to_string_lossy().into_owned();
        let small = entry.metadata().is_ok_and(|m| m.is_file() && m.len() <= LARGEST);
        if !file.starts_with(".env") || !small {
            continue;
        }
        let Ok(text) = std::fs::read(entry.path()) else { continue };
        for loan in loans {
            let holds = |text: &[u8]| {
                let mut scrubber = Scrubber::new([loan]);
                let _ = scrubber.whole(text);
                scrubber.found > 0
            };
            if holds(&text) {
                let line = text.split(|byte| *byte == b'\n').position(holds);
                let file = look::plain(&file);
                found.push((file, loan.key.name.clone(), line.map(|line| line + 1)));
            }
        }
    }
    found.sort();
    found
}

/// Where the person is, without links on the way.
pub(super) fn here() -> Result<PathBuf> {
    std::env::current_dir()
        .and_then(std::fs::canonicalize)
        .map_err(Error::file("Finding", Path::new("this folder")))
}

/// `api.github.com and github.com`
pub(super) fn places(sites: &[Site]) -> String {
    let all: Vec<String> = sites.iter().map(ToString::to_string).collect();
    if all.is_empty() { "nowhere".to_owned() } else { look::and(&all) }
}

const EVERYWHERE: &str = "every folder";

/// `~/shop and ~/blog`
fn folders(kept: &Kept, paths: &Paths) -> String {
    let all: Vec<String> = kept.folders.iter().map(|folder| place(folder, paths)).collect();
    if all.iter().any(|one| one == EVERYWHERE) {
        return EVERYWHERE.to_owned();
    }
    if all.is_empty() { "no folder yet".to_owned() } else { look::and(&all) }
}

/// `~/work/shop`, or what the home folder and those above it stand for.
fn place(folder: &Path, paths: &Paths) -> String {
    let home = paths.home().canonicalize();
    let home = home.as_deref().unwrap_or(paths.home());
    if home.starts_with(folder) { EVERYWHERE.to_owned() } else { look::place(folder, home) }
}

/// `since 3 Dec`
fn since(kept: &Kept) -> String {
    kept.since.map(|at| format!(" since {}", look::short_date(at))).unwrap_or_default()
}
