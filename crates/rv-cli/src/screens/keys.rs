//! `rv keys`: the list, adding a key and removing one.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use jiff::Timestamp;
use rv_box::run::Run;
use rv_core::{Error, Host, Paths, Result, redact};
use rv_keys::index::{self, Kept};
use rv_keys::scrub::Scrubber;
use rv_keys::store::Store;
use rv_keys::{Key, KeyKind, Loan, Site, Value, hidden_or_none, known, store};
use rv_log::{Event, Log};
use serde_json::json;

use super::log;
use crate::args::Keys;
use crate::look::{self, List, Mark, Question, Row, Stage, Tone, ago, beside, bold, grey, pad};
use crate::person;

/// Lists the keys, or adds or removes one. A value is typed into rv, never
/// put on the command line.
pub(super) fn show(action: Option<Keys>, json: bool, paths: &Paths) -> Result<ExitCode> {
    match action {
        Some(Keys::List { json: true }) => as_json(paths, None),
        None | Some(Keys::List { .. }) if json => as_json(paths, None),
        None | Some(Keys::List { .. }) => list(paths),
        Some(Keys::One(words)) => match &*words {
            [word, option] if option == "--json" => as_json(paths, Some(word)),
            [word] if json => as_json(paths, Some(word)),
            words => one(words, paths),
        },
        Some(Keys::Add { name, site }) => {
            add(&name, site.as_deref(), &here()?, paths, &AtTheTerminal)
        }
        Some(Keys::Remove { name }) => remove(&name, paths, &AtTheTerminal),
    }
}

/// Whoever answers rv's questions, and the place their keys go.
trait Person {
    /// An error when no person can be asked. `deed` is what only they can do.
    fn check(&self, deed: &str) -> Result<()>;
    fn says_yes(&self, question: &Question<'_>) -> bool;
    /// Something that must not show. `None` when they gave up.
    fn types(&self, question: &str) -> Result<Option<Value>>;
    /// The store of this computer.
    fn store(&self, folder: &Path) -> Result<Box<dyn Store>>;
}

struct AtTheTerminal;

impl Person for AtTheTerminal {
    fn check(&self, deed: &str) -> Result<()> {
        person::check(deed)
    }

    fn says_yes(&self, question: &Question<'_>) -> bool {
        question.put() == 0
    }

    fn types(&self, question: &str) -> Result<Option<Value>> {
        let note = grey("it stays hidden · esc cancels");
        let value = hidden_or_none(&look::asking(&format!("{question}  {note}")))?;
        if let Some(value) = &value {
            look::instead(&look::asking(&format!("{question}  {}", grey(&ending(value)))));
        }
        Ok(value)
    }

    fn store(&self, folder: &Path) -> Result<Box<dyn Store>> {
        store::open(folder)
    }
}

/// `•••••••••••• ends in mnop`: enough to see that the right one was pasted.
fn ending(value: &Value) -> String {
    const SHOWN: usize = 4;
    let letters: Vec<char> = value.expose().chars().collect();
    let end = letters.len().checked_sub(SHOWN).filter(|hidden| *hidden >= 3 * SHOWN);
    let end = end.and_then(|at| letters.get(at..)).map(|end| end.iter().collect::<String>());
    match end {
        Some(end) => format!("•••••••••••• ends in {}", look::plain(&end)),
        None => "••••••••••••".to_owned(),
    }
}

/// How a screen calls a key.
struct Called {
    /// `Stripe`, or the site when rv does not know the service.
    name: String,
    /// `STRIPE_SECRET_KEY`
    variable: String,
}

impl Called {
    fn of(key: &Key) -> Self {
        let name = if key.kind == KeyKind::AwsSigning {
            "AWS".to_owned()
        } else if let Some(service) = known::service(&key.name) {
            service.name.to_owned()
        } else {
            let site = key.sites.first().map(ToString::to_string).unwrap_or_default();
            site.strip_prefix("api.").unwrap_or(&site).to_owned()
        };
        Self { name, variable: key.name.clone() }
    }

    /// `  Stripe  STRIPE_SECRET_KEY`
    fn line(&self) -> String {
        format!("  {}  {}", bold(&self.name), grey(&self.variable))
    }
}

/// By whom and when. No name for an app that is no agent.
type Used = (Option<Host>, Timestamp);

/// When each key was last used, and by whom.
fn last_uses(paths: &Paths) -> HashMap<String, Used> {
    let mut uses = HashMap::new();
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        if let Event::KeyUsed { key, .. } = entry.event {
            // The newest entry comes first.
            uses.entry(key).or_insert((entry.host, entry.at));
        }
    }
    uses
}

/// `in Keychain`, when that can be told without opening it.
fn held_in(paths: &Paths) -> &'static str {
    let is_sealed = paths.keys().join("values.age").exists();
    match (is_sealed, cfg!(target_os = "macos")) {
        (true, _) => " · in a sealed file",
        (false, true) => " · in Keychain",
        (false, false) => "",
    }
}

/// One object for each key. The value is nowhere in it.
fn as_json(paths: &Paths, only: Option<&str>) -> Result<ExitCode> {
    let here = here()?;
    let uses = last_uses(paths);
    let all = index::load(&paths.keys())?;
    let all = match only {
        Some(word) => vec![found(word, all).ok_or_else(no_such_key)?],
        None => all,
    };
    for kept in all {
        let used = uses.get(&kept.key.name);
        let sites: Vec<String> = kept.key.sites.iter().map(ToString::to_string).collect();
        let folders: Vec<_> = kept.folders.iter().map(|at| at.display().to_string()).collect();
        look::data(&log::escaped(&json!({
            "name": kept.key.name,
            "service": Called::of(&kept.key).name,
            "sites": sites,
            "folders": folders,
            "works_here": kept.works_in(&here),
            "used_at": used.map(|(_, at)| at),
            "used_by": used.and_then(|(host, _)| *host),
        })));
    }
    Ok(ExitCode::SUCCESS)
}

fn no_such_key() -> Error {
    Error::NotFound { what: "rv keeps no key by that name.".to_owned(), try_this: Some("rv keys") }
}

/// `rv keys stripe`: the page of one key.
fn one(words: &[String], paths: &Paths) -> Result<ExitCode> {
    let kept = match words {
        [word] => found(word, index::load(&paths.keys())?),
        _ => None,
    };
    let Some(kept) = kept else {
        return Err(no_such_key());
    };
    look::header("keys", "");
    page(&kept, &last_uses(paths), paths);
    Ok(ExitCode::SUCCESS)
}

/// The key a person means by its variable, or by its service when that has
/// only one here.
fn found(word: &str, all: Vec<Kept>) -> Option<Kept> {
    let word = if word == known::AWS_KEY_ID { known::AWS_SECRET } else { word };
    if let Some(at) = all.iter().position(|kept| kept.key.name == word) {
        return all.into_iter().nth(at);
    }
    let is_meant = |kept: &Kept| Called::of(&kept.key).name.eq_ignore_ascii_case(word);
    let mut meant = all.into_iter().filter(is_meant);
    meant.next().filter(|_| meant.next().is_none())
}

fn list(paths: &Paths) -> Result<ExitCode> {
    let all = index::load(&paths.keys())?;
    if all.is_empty() {
        look::header("keys", "");
        look::result(Mark::Off, "No keys yet", "");
        look::detail("An agent can use a key that rv keeps, and never sees it.");
        look::next("Add one", "rv keys add STRIPE_SECRET_KEY");
        return Ok(ExitCode::SUCCESS);
    }
    let here = here()?;
    let right = format!("{}{}", look::count(all.len(), "key", "keys"), held_in(paths));
    look::Header::new("keys", &right).tone(Tone::Green).print();

    let (work, elsewhere): (Vec<Kept>, Vec<Kept>) =
        all.into_iter().partition(|kept| kept.works_in(&here));
    let work_here = work.len();
    let all: Vec<Kept> = work.into_iter().chain(elsewhere).collect();
    let uses = last_uses(paths);
    let rows = rows(&all, work_here, &uses);
    if !person::is_here() {
        for row in rows {
            if !row.top.is_empty() {
                look::detail(&row.top);
            }
            look::say(&row.text);
        }
        use_them(&all, work_here);
        return Ok(ExitCode::SUCCESS);
    }
    let mut list = List::new(rows, "↑↓ move   ⏎ open   a add   x remove   esc");
    let (at, key) = list
        .wait(&[look::Key::Enter, look::Key::Letter('a'), look::Key::Letter('x')], &|_| Vec::new());
    let Some(kept) = all.get(at).filter(|_| key != look::Key::Leave) else {
        list.leave();
        use_them(&all, work_here);
        return Ok(ExitCode::SUCCESS);
    };
    list.clear();
    match key {
        look::Key::Letter('a') => ask_and_add(&here, paths),
        look::Key::Letter(_) => take_out(kept, paths, &AtTheTerminal),
        _ => {
            page(kept, &uses, paths);
            Ok(ExitCode::SUCCESS)
        }
    }
}

fn use_them(all: &[Kept], work_here: usize) {
    match all.first() {
        Some(kept) if work_here == 0 => {
            look::next("Use one here too", &format!("rv keys add {}", kept.key.name));
        }
        _ => look::next("Use them", &run_line(&here().unwrap_or_default())),
    }
}

/// `  ● Stripe    STRIPE_SECRET_KEY                       claude · 2m ago`
fn rows(all: &[Kept], work_here: usize, uses: &HashMap<String, Used>) -> Vec<Row> {
    const WIDEST: usize = 24;
    let called: Vec<Called> = all.iter().map(|kept| Called::of(&kept.key)).collect();
    let wide = called.iter().map(|one| one.name.chars().count()).max().unwrap_or(0);
    let wide = wide.clamp(8, WIDEST) + 2;
    let rows = called.iter().enumerate().map(|(at, one)| {
        let works = at < work_here;
        let top = match at {
            0 if works => "Work in this folder",
            _ if at == work_here => "Elsewhere",
            _ => "",
        };
        let mark = if works { Mark::On } else { Mark::Off };
        let used = grey(&last_use(uses.get(&one.variable)));
        let text = format!("  {mark} {}{}", pad(&one.name, wide), grey(&one.variable));
        Row { top: top.to_owned(), ..Row::new(beside(&text, &used)) }
    });
    rows.collect()
}

fn last_use(used: Option<&Used>) -> String {
    match used {
        Some((Some(host), at)) => format!("{} · {}", host.word(), ago(*at, Timestamp::now())),
        Some((None, at)) => ago(*at, Timestamp::now()),
        None => "not used yet".to_owned(),
    }
}

fn page(kept: &Kept, uses: &HashMap<String, Used>, paths: &Paths) {
    look::say(&Called::of(&kept.key).line());
    look::blank();
    look::fact("Goes to", &goes_to(&kept.key.sites));
    look::fact("Used", &last_use(uses.get(&kept.key.name)));
    look::fact("Programs", "get a stand-in, never the key");
    look::fact("Works in", &folders(kept, paths));
    look::next("Remove it", &format!("rv keys remove {}", kept.key.name));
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

/// Adds a key from the list, where its name was not typed yet.
fn ask_and_add(here: &Path, paths: &Paths) -> Result<ExitCode> {
    let ask = format!("Which variable holds it?  {}", grey("such as STRIPE_SECRET_KEY"));
    let Some(name) = look::words(&ask) else { return unchanged() };
    let is_known = known::service(&name).is_some() || redact::command(&name) != name;
    let site = if is_known || known::check_name(&name).is_err() {
        None
    } else {
        let ask = format!("Which site may it go to?  {}", grey("such as api.acme.com"));
        let Some(site) = look::words(&ask) else { return unchanged() };
        Some(site)
    };
    look::blank();
    add(&name, site.as_deref(), here, paths, &AtTheTerminal)
}

fn add(
    name: &str,
    site: Option<&str>,
    here: &Path,
    paths: &Paths,
    person: &dyn Person,
) -> Result<ExitCode> {
    if redact::command(name) != name {
        return Err(Error::Usage {
            what: "This looks like the key itself.\nType its name; rv then asks for the key."
                .to_owned(),
            try_this: Some("rv keys add STRIPE_SECRET_KEY"),
        });
    }
    // `rv keys add stripe` is about the variable that programs look for.
    let name = variable(name);
    known::check_name(name)?;
    let kind = known::kind(name);
    // The two halves of an AWS key are kept as one.
    let name = if kind == KeyKind::AwsSigning { known::AWS_SECRET } else { name };
    let folder = paths.keys();
    let project = index::project(here);
    let kept = index::load(&folder)?.into_iter().find(|kept| kept.key.name == name);
    let sites = match (site, &kept) {
        (Some(text), _) => {
            text.split(',').map(|one| known::site(one, kind)).collect::<Result<_>>()?
        }
        (None, Some(kept)) => kept.key.sites.clone(),
        (None, None) => usual_sites(name, kind)?,
    };
    let key = Key { name: name.to_owned(), sites, kind };
    let (place, called) = (place(&project, paths), Called::of(&key));
    person.check("add a key")?;

    look::header("keys add", &place);
    look::say(&called.line());
    look::blank();
    look::fact("Goes to", &goes_to(&key.sites));
    look::fact("Used by", &format!("programs in {place}, as a stand-in"));
    let same = kept.as_ref().filter(|kept| kept.key == key);
    let works = same.is_some_and(|kept| kept.works_in(&project));
    if works {
        look::fact("Now", "rv keeps it already, and it works here");
    } else if same.is_some() {
        look::fact("Now", "rv keeps it already, for other folders");
    }
    look::blank();
    // The command was typed for this already, and a key that is pasted into a
    // question would show. So rv asks for the key right away, and Esc cancels.
    if same.is_some() && !works {
        if !person.says_yes(&Question::yes("Let it work here too?")) {
            return unchanged();
        }
        index::allow(&folder, name, &project)?;
        look::success(&format!("{} is ready", called.name), &format!("in {place} too"));
        return added(&project);
    }

    let store = person.store(&folder)?;
    let value = match kind {
        KeyKind::Sent if kept.is_some() => person.types("Paste the new key")?,
        KeyKind::Sent => person.types("Paste the key")?,
        KeyKind::AwsSigning => {
            let id = person.types("Paste the access key id (AKIA…)")?;
            let secret = match id {
                Some(_) => person.types("Paste the secret access key")?,
                None => None,
            };
            let both = id.zip(secret);
            both.map(|(id, secret)| Value::new(format!("{}:{}", id.expose(), secret.expose())))
        }
    };
    let Some(value) = value else { return unchanged() };
    let place = in_store(store.as_ref());
    let stage = Stage::new();
    let step = stage.act("", &format!("Putting it {place}"));
    let put = store::add(&folder, store.as_ref(), &key, &value)
        .and_then(|()| index::allow(&folder, name, &project));
    if put.is_ok() {
        step.shown();
    }
    drop(stage);
    put?;
    look::success(&format!("{} is ready", called.name), &place);
    if let Ok(loan) = Loan::new(key, value) {
        for (file, _, line) in files_with_keys(&[loan], &project) {
            look::blank();
            let at = line.map(|line| format!(", on line {line}")).unwrap_or_default();
            look::bar(
                Tone::Amber,
                &format!("{file} still holds the real key{at}."),
                "",
                "Every program can read it there. Delete that line.",
            );
        }
    }
    added(&project)
}

/// `in Keychain`
fn in_store(store: &dyn Store) -> String {
    let called = store.called();
    let called = called.strip_prefix("The ").unwrap_or(called);
    match called.strip_prefix("This ") {
        Some(rest) => format!("in this {rest}"),
        None => format!("in {called}"),
    }
}

fn added(project: &Path) -> Result<ExitCode> {
    look::next("Use it", &run_line(project));
    Ok(ExitCode::SUCCESS)
}

fn run_line(project: &Path) -> String {
    let node = project.join("package.json").exists();
    if node { "rv run npm test" } else { "rv run <program>" }.to_owned()
}

fn unchanged() -> Result<ExitCode> {
    look::detail("Nothing changed.");
    Ok(ExitCode::SUCCESS)
}

fn remove(name: &str, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    let Some(kept) = found(name, index::load(&paths.keys())?) else {
        return Err(no_such_key());
    };
    person.check("remove a key")?;
    look::header("keys remove", "");
    take_out(&kept, paths, person)
}

/// Says who loses the key, asks, and takes it out.
fn take_out(kept: &Kept, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    let (folder, name) = (paths.keys(), &kept.key.name);
    let called = Called::of(&kept.key);
    person.check("remove a key")?;
    look::say(&called.line());
    look::point(&format!("{} {}", Mark::Partly, who_uses(kept, paths)));
    look::blank();
    if !person.says_yes(&Question::yes(&format!("Remove {name}?"))) {
        return unchanged();
    }
    let store = person.store(&folder)?;
    let stage = Stage::new();
    let place = in_store(store.as_ref());
    let step = stage.act("", &format!("Taking it out of {}", place.trim_start_matches("in ")));
    let gone = store::forget(&folder, store.as_ref(), name);
    if gone.is_ok() {
        step.shown();
    }
    drop(stage);
    gone?;
    let this = if cfg!(target_os = "macos") { "this Mac" } else { "this computer" };
    look::success(&format!("{} is gone from {this}", called.name), "");
    let places = places(&kept.key.sites);
    look::detail(&format!("It still works at {places} until you delete it there."));
    look::next("Put it back", &format!("rv keys add {name}"));
    Ok(ExitCode::SUCCESS)
}

/// `claude is using it now, in ~/shop`, or else who could.
fn who_uses(kept: &Kept, paths: &Paths) -> String {
    let boxes = Run::others(paths).map(|others| others.at_work).unwrap_or_default();
    let mut boxes = boxes.iter().map(|one| &one.record);
    if let Some(one) = boxes.find(|one| kept.works_in(&one.copy.project)) {
        let place = look::place(&one.copy.project, paths.home());
        return format!("{} is using it now, in {place}", one.host.word());
    }
    let folders = folders(kept, paths);
    match &*kept.folders {
        [] => "no folder can use it".to_owned(),
        _ if folders == EVERYWHERE => "every folder can use it".to_owned(),
        _ => format!("only {folders} can use it"),
    }
}

/// The sites of a service rv knows by the variable's name.
fn usual_sites(name: &str, kind: KeyKind) -> Result<Vec<Site>> {
    let refuse = |what: String, example| Err(Error::Usage { what, try_this: Some(example) });
    if kind == KeyKind::AwsSigning {
        return refuse(
            "Which part of AWS is it for?\nA key works for the ones you name, in their region."
                .to_owned(),
            "rv keys add AWS_SECRET_ACCESS_KEY --for s3.eu-central-1.amazonaws.com",
        );
    }
    match known::service(name) {
        Some(service) => Ok(service.hosts.iter().map(|host| Site::new(host)).collect()),
        None => refuse(
            format!("rv does not know what {name} opens.\nSay which site it may go to."),
            "rv keys add ACME_API_KEY --for api.acme.com",
        ),
    }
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

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex};

    use super::*;

    const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

    #[derive(Clone, Default)]
    struct Memory(Arc<Mutex<HashMap<String, Value>>>);

    impl Store for Memory {
        fn put(&self, name: &str, value: &Value) -> Result<()> {
            self.0.lock().unwrap().insert(name.to_owned(), value.clone());
            Ok(())
        }
        fn get(&self, name: &str) -> Result<Option<Value>> {
            Ok(self.0.lock().unwrap().get(name).cloned())
        }
        fn forget(&self, name: &str) -> Result<()> {
            self.0.lock().unwrap().remove(name);
            Ok(())
        }
        fn called(&self) -> &'static str {
            "This computer's keyring"
        }
    }

    /// Says yes and types these, and remembers what it was asked.
    struct Scripted {
        types: RefCell<Vec<&'static str>>,
        yes: bool,
        asked: RefCell<Vec<String>>,
        store: Memory,
    }

    impl Person for Scripted {
        fn check(&self, _: &str) -> Result<()> {
            Ok(())
        }
        fn says_yes(&self, question: &Question<'_>) -> bool {
            self.asked.borrow_mut().push(question.ask.to_owned());
            self.yes
        }
        fn types(&self, _: &str) -> Result<Option<Value>> {
            let mut types = self.types.borrow_mut();
            Ok((!types.is_empty()).then(|| Value::new(types.remove(0).to_owned())))
        }
        fn store(&self, _: &Path) -> Result<Box<dyn Store>> {
            Ok(Box::new(self.store.clone()))
        }
    }

    struct Home {
        folder: tempfile::TempDir,
        paths: Paths,
        store: Memory,
    }

    impl Home {
        fn new() -> Self {
            let folder = tempfile::tempdir().unwrap();
            for project in ["shop", "blog"] {
                std::fs::create_dir_all(folder.path().join(project).join(".git")).unwrap();
            }
            let paths = Paths::at(folder.path().join(".rv2"), folder.path());
            Self { folder, paths, store: Memory::default() }
        }

        /// Adds a key from this folder. What was asked, and how it ended.
        fn add(
            &self,
            (name, site, project): (&str, Option<&str>, &str),
            yes: bool,
            types: &[&'static str],
        ) -> (Vec<String>, Result<ExitCode>) {
            let person = self.person(yes, types);
            let here = self.folder.path().join(project).canonicalize().unwrap();
            let ended = add(name, site, &here, &self.paths, &person);
            (person.asked.take(), ended)
        }

        fn person(&self, yes: bool, types: &[&'static str]) -> Scripted {
            let (types, asked) = (RefCell::new(types.to_vec()), RefCell::default());
            Scripted { types, yes, asked, store: self.store.clone() }
        }

        fn kept(&self) -> Vec<Kept> {
            index::load(&self.paths.keys()).unwrap()
        }

        fn works(&self, project: &str) -> bool {
            let here = self.folder.path().join(project).canonicalize().unwrap();
            !store::known_in(&self.paths.keys(), &here).unwrap().is_empty()
        }
    }

    #[test]
    fn a_known_key_needs_only_its_name() {
        let home = Home::new();
        std::fs::write(home.folder.path().join("shop/.env"), format!("A=1\nK={REAL}\n")).unwrap();
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]);
        ended.unwrap();
        assert_eq!(asked, [""; 0], "a key pasted into a question would show");
        let kept = home.kept();
        assert_eq!(kept.len(), 1);
        let loan = store::lend(&home.store, &kept[0].key).unwrap();
        assert_eq!(loan.value.expose(), REAL);
        assert!(home.works("shop") && !home.works("blog"));
        let project = home.folder.path().join("shop");
        let warned = files_with_keys(&[loan], &project);
        assert_eq!(warned, [(".env".to_owned(), "STRIPE_SECRET_KEY".to_owned(), Some(2))]);
        list(&home.paths).unwrap();
    }

    #[test]
    fn another_project_gets_it_without_typing_it_again() {
        let home = Home::new();
        home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]).1.unwrap();
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "blog"), true, &[]);
        ended.unwrap();
        assert_eq!(asked, ["Let it work here too?"]);
        assert!(home.works("shop") && home.works("blog"));
        // Asked here once more, it is about a new value.
        const NEXT: &str = "sk_live_anotherVALUE1234567";
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "blog"), true, &[NEXT]);
        ended.unwrap();
        assert_eq!(asked, [""; 0]);
        let key = &home.kept()[0].key;
        assert_eq!(store::lend(&home.store, key).unwrap().value.expose(), NEXT);
        assert!(home.works("shop") && home.works("blog"));
    }

    #[test]
    fn a_pasted_key_shows_only_its_end() {
        assert_eq!(ending(&Value::new(REAL.to_owned())), "•••••••••••• ends in mnop");
        assert_eq!(ending(&Value::new("short-key".to_owned())), "••••••••••••");
    }

    #[test]
    fn no_means_no() {
        let home = Home::new();
        // Esc in place of the key.
        home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[]).1.unwrap();
        assert!(home.kept().is_empty() && !home.paths.keys().exists());
        home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]).1.unwrap();
        home.add(("STRIPE_SECRET_KEY", None, "blog"), false, &[]).1.unwrap();
        assert!(!home.works("blog"));
        remove("STRIPE_SECRET_KEY", &home.paths, &home.person(false, &[])).unwrap();
        assert!(home.works("shop"));
        remove("STRIPE_SECRET_KEY", &home.paths, &home.person(true, &[])).unwrap();
        assert!(home.kept().is_empty() && home.store.0.lock().unwrap().is_empty());
        let again = remove("STRIPE_SECRET_KEY", &home.paths, &home.person(true, &[]));
        assert_eq!(again.unwrap_err().exit_code(), 2);
    }

    #[test]
    fn a_service_stands_for_its_variable() {
        let home = Home::new();
        home.add(("stripe", None, "shop"), true, &[REAL]).1.unwrap();
        assert_eq!(home.kept()[0].key.name, "STRIPE_SECRET_KEY");
        assert_eq!(
            (variable("aws"), variable("ACME_API_KEY")),
            (known::AWS_SECRET, "ACME_API_KEY")
        );
        for word in ["stripe", "Stripe", "STRIPE_SECRET_KEY"] {
            assert!(found(word, home.kept()).is_some(), "{word}");
        }
        assert!(found("STRIPE", home.kept()).is_some() && found("github", home.kept()).is_none());
        // Two of one service: which is meant is not clear.
        home.add(("STRIPE_TEST_KEY", None, "shop"), true, &[REAL]).1.unwrap();
        assert!(found("stripe", home.kept()).is_none());
        remove("STRIPE_TEST_KEY", &home.paths, &home.person(true, &[])).unwrap();
        remove("stripe", &home.paths, &home.person(true, &[])).unwrap();
        assert!(home.kept().is_empty());
    }

    #[test]
    fn a_key_added_at_home_works_in_every_folder() {
        let home = Home::new();
        home.add(("GITHUB_TOKEN", None, "."), true, &["ghp_0123456789abcdefghij"]).1.unwrap();
        let kept = &home.kept()[0];
        assert_eq!(folders(kept, &home.paths), "every folder");
        assert_eq!(who_uses(kept, &home.paths), "every folder can use it");
        assert_eq!(
            goes_to(&kept.key.sites).split('\u{1b}').next().unwrap(),
            "api.github.com and github.com "
        );
        assert!(home.works("shop") && home.works("blog"));
    }

    #[test]
    fn an_aws_pair_is_one_key() {
        let home = Home::new();
        let sites = "s3.eu-central-1.amazonaws.com, sqs.eu-central-1.amazonaws.com";
        let pair = ["AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"];
        home.add(("AWS_ACCESS_KEY_ID", Some(sites), "shop"), true, &pair).1.unwrap();
        let key = home.kept().remove(0).key;
        assert_eq!((key.name.as_str(), key.sites.len()), ("AWS_SECRET_ACCESS_KEY", 2));
        assert_eq!(store::lend(&home.store, &key).unwrap().value.expose(), pair.join(":"));
        // One half in place of the other is noticed.
        let swapped = [pair[1], pair[0]];
        assert!(home.add(("AWS_ACCESS_KEY_ID", Some(sites), "shop"), true, &swapped).1.is_err());
    }

    #[test]
    fn what_makes_no_sense_is_refused_before_a_question() {
        let home = Home::new();
        for (name, site) in [
            (REAL, None),
            ("ghp_0123456789abcdefghijABCDEFGHIJ012345", None),
            ("ACME_API_KEY", None),
            ("ACME_API_KEY", Some("http://api.acme.com")),
            ("ACME_API_KEY", Some("*.acme.com")),
            ("AWS_SECRET_ACCESS_KEY", None),
            ("AWS_SECRET_ACCESS_KEY", Some("sts.amazonaws.com")),
            ("HTTPS_PROXY", Some("api.acme.com")),
        ] {
            let (asked, ended) = home.add((name, site, "shop"), true, &[]);
            let refused = ended.unwrap_err();
            assert_eq!((refused.exit_code(), asked.len()), (64, 0), "{refused}");
            assert!(!refused.to_string().contains(REAL) && !refused.to_string().contains("ghp_"));
        }
        // Not a key at all.
        assert!(
            home.add(("ACME_API_KEY", Some("api.acme.com"), "shop"), true, &["hunter2"]).1.is_err()
        );
        assert!(home.kept().is_empty());
    }
}
