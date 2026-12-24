//! `rv keys`, `rv keys add`, `rv keys forget`. Lane C.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use anstream::{eprintln, println};
use anstyle::{AnsiColor, Style};
use rv_core::{Error, Paths, Result, redact};
use rv_keys::index::{self, Kept};
use rv_keys::scrub::Scrubber;
use rv_keys::store::Store;
use rv_keys::{Key, KeyKind, Loan, Site, Value, hidden, known, store};

use crate::args::Keys;
use crate::look::{self, BOLD, GREY};
use crate::person;

/// Needs a look.
const AMBER: Style = AnsiColor::Yellow.on_default();

/// Lists the keys, or adds or forgets one. A value is typed into rv, never
/// put on the command line.
pub(super) fn show(action: Option<Keys>, paths: &Paths) -> Result<ExitCode> {
    match action {
        None => list(paths),
        Some(Keys::Add { name, site }) => {
            add(&name, site.as_deref(), &here()?, paths, &AtTheTerminal)
        }
        Some(Keys::Forget { name }) => forget(&name, paths, &AtTheTerminal),
    }
}

/// Whoever answers rv's questions, and the place their keys go.
trait Person {
    /// Yes or no. An error when no person can be asked.
    fn agrees(&self, question: &str) -> Result<bool>;
    /// Something that must not show.
    fn types(&self, question: &str) -> Result<Value>;
    /// The store of this computer.
    fn store(&self, folder: &Path) -> Result<Box<dyn Store>>;
}

struct AtTheTerminal;

impl Person for AtTheTerminal {
    fn agrees(&self, question: &str) -> Result<bool> {
        person::agrees(question)
    }

    fn types(&self, question: &str) -> Result<Value> {
        hidden(question)
    }

    fn store(&self, folder: &Path) -> Result<Box<dyn Store>> {
        store::open(folder)
    }
}

fn list(paths: &Paths) -> Result<ExitCode> {
    let all = index::load(&paths.keys())?;
    look::header("keys");
    if all.is_empty() {
        println!("No keys yet. An agent can use a key that rv keeps, and never sees it.");
        look::next("Add one:", "rv keys add STRIPE_SECRET_KEY");
        return Ok(ExitCode::SUCCESS);
    }
    let here = here()?;
    let wide = |text: &dyn Fn(&Kept) -> String| all.iter().map(|k| text(k).chars().count()).max();
    let names = wide(&|kept| kept.key.name.clone()).unwrap_or(0);
    let sites = wide(&|kept| places(&kept.key.sites)).unwrap_or(0);
    let mut works_here = None;
    for kept in &all {
        let mark = if kept.works_in(&here) { "●" } else { "○" };
        works_here = works_here.or(kept.works_in(&here).then_some(kept));
        let (name, at) = (&kept.key.name, places(&kept.key.sites));
        let folders = folders(kept, paths);
        println!("{mark} {BOLD}{name:names$}{BOLD:#}  {at:sites$}  {GREY}{folders}{GREY:#}");
    }
    println!("\n{GREY}● works in this folder  ○ only elsewhere{GREY:#}");
    match (works_here, all.first()) {
        (Some(_), _) => look::next("Use what works here:", "rv run <program>"),
        (None, Some(kept)) => {
            look::next("Use one here too:", &format!("rv keys add {}", kept.key.name));
        }
        (None, None) => {}
    }
    Ok(ExitCode::SUCCESS)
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
            what: "This looks like the key itself. Type its name; rv then asks for the key."
                .to_owned(),
            try_this: Some("rv keys add STRIPE_SECRET_KEY"),
        });
    }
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
    let (place, only) = (place(&project, paths), places(&key.sites));

    look::header(&format!("keys add {name}"));
    if let Some(kept) = kept.filter(|kept| kept.key == key) {
        if !kept.works_in(&project) {
            let ask = format!(
                "rv keeps {name} already. Let programs in {place} use it too, only at {only}?"
            );
            if !person.agrees(&ask)? {
                return unchanged();
            }
            index::allow(&folder, name, &project)?;
            println!();
            look::done(&format!("{name} works in {place}"));
            return added(&project);
        }
        if !person
            .agrees(&format!("{name} works in {place} already. Put a new key in its place?"))?
        {
            return unchanged();
        }
    } else if !person.agrees(&format!("Let programs in {place} use {name}, only at {only}?"))? {
        return unchanged();
    }

    let store = person.store(&folder)?;
    let value = match kind {
        KeyKind::Sent => person.types("Paste the key")?,
        KeyKind::AwsSigning => {
            let id = person.types("Paste the access key id (AKIA…)")?;
            let secret = person.types("Paste the secret access key")?;
            Value::new(format!("{}:{}", id.expose(), secret.expose()))
        }
    };
    store::add(&folder, store.as_ref(), &key, &value)?;
    index::allow(&folder, name, &project)?;
    println!();
    look::done(&format!("{name} is kept"));
    look::detail(&format!("{} holds it. It goes only to {only}.", store.called()));
    look::detail(&format!("Programs in {place} get a stand-in for it."));
    if let Ok(loan) = Loan::new(key, value) {
        warn_about_files(&[loan], &project);
    }
    added(&project)
}

fn added(project: &Path) -> Result<ExitCode> {
    let node = project.join("package.json").exists();
    look::next("Use it:", if node { "rv run npm test" } else { "rv run <program>" });
    Ok(ExitCode::SUCCESS)
}

fn unchanged() -> Result<ExitCode> {
    println!("\nNothing changed.");
    Ok(ExitCode::SUCCESS)
}

fn forget(name: &str, paths: &Paths, person: &dyn Person) -> Result<ExitCode> {
    let name = if name == known::AWS_KEY_ID { known::AWS_SECRET } else { name };
    let folder = paths.keys();
    let Some(kept) = index::load(&folder)?.into_iter().find(|kept| kept.key.name == name) else {
        return Err(Error::NotFound {
            what: "rv keeps no key by that name.".to_owned(),
            try_this: Some("rv keys"),
        });
    };
    look::header(&format!("keys forget {name}"));
    let folders = folders(&kept, paths);
    if !person.agrees(&format!("Forget {name}? It works in {folders}."))? {
        return unchanged();
    }
    let store = person.store(&folder)?;
    store::forget(&folder, store.as_ref(), name)?;
    println!();
    look::done(&format!("{name} is gone from this computer"));
    let places = places(&kept.key.sites);
    look::detail(&format!("The key itself still works at {places}. Revoke it there if you must."));
    look::next("What is left:", "rv keys");
    Ok(ExitCode::SUCCESS)
}

/// The sites of a service rv knows by the variable's name.
fn usual_sites(name: &str, kind: KeyKind) -> Result<Vec<Site>> {
    let refuse = |what: String, example| Err(Error::Usage { what, try_this: Some(example) });
    if kind == KeyKind::AwsSigning {
        return refuse(
            "Which part of AWS is it for? A key works for the ones you name, in their region."
                .to_owned(),
            "rv keys add AWS_SECRET_ACCESS_KEY --for s3.eu-central-1.amazonaws.com",
        );
    }
    match known::service(name) {
        Some(service) => Ok(service.hosts.iter().map(|host| Site::new(host)).collect()),
        None => refuse(
            format!("rv does not know what {name} opens. Say which site it may go to."),
            "rv keys add ACME_API_KEY --for api.acme.com",
        ),
    }
}

/// Says so when a file in the project holds the real key: then an agent can
/// read it there, whatever rv does.
pub(super) fn warn_about_files(loans: &[Loan], project: &Path) {
    for (file, name) in files_with_keys(loans, project) {
        eprintln!(
            "{AMBER}◐{AMBER:#} {BOLD}{file} still holds the real {name}.{BOLD:#} {GREY}Every \
             program can read it there. Take that line out.{GREY:#}"
        );
    }
}

/// The `.env` files right in this folder that hold a real value.
fn files_with_keys(loans: &[Loan], folder: &Path) -> Vec<(String, String)> {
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
            let mut scrubber = Scrubber::new([loan]);
            let _ = scrubber.whole(&text);
            if scrubber.found > 0 {
                found.push((file.clone(), loan.key.name.clone()));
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
    sentence(&all)
}

/// `a, b and c`
pub(super) fn sentence(words: &[String]) -> String {
    match words {
        [] => "nowhere".to_owned(),
        [one] => one.clone(),
        [first @ .., last] => format!("{} and {last}", first.join(", ")),
    }
}

fn folders(kept: &Kept, paths: &Paths) -> String {
    let all: Vec<String> = kept.folders.iter().map(|folder| place(folder, paths)).collect();
    if all.is_empty() { "no folder yet".to_owned() } else { sentence(&all) }
}

/// `~/work/shop`, or what the home folder and those above it stand for.
fn place(folder: &Path, paths: &Paths) -> String {
    let home = paths.home().canonicalize();
    let home = home.as_deref().unwrap_or(paths.home());
    if home.starts_with(folder) {
        return "every folder".to_owned();
    }
    match folder.strip_prefix(home) {
        Ok(inside) => format!("~/{}", inside.display()),
        Err(_) => folder.display().to_string(),
    }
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
        fn agrees(&self, question: &str) -> Result<bool> {
            std::println!("{question} (y/N) {}", if self.yes { "y" } else { "n" });
            self.asked.borrow_mut().push(question.to_owned());
            Ok(self.yes)
        }
        fn types(&self, question: &str) -> Result<Value> {
            std::println!("{question}: ••••••••");
            Ok(Value::new(self.types.borrow_mut().remove(0).to_owned()))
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
        std::fs::write(home.folder.path().join("shop/.env"), format!("K={REAL}\n")).unwrap();
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]);
        ended.unwrap();
        assert_eq!(
            asked,
            ["Let programs in ~/shop use STRIPE_SECRET_KEY, only at api.stripe.com?"]
        );
        let kept = home.kept();
        assert_eq!(kept.len(), 1);
        let loan = store::lend(&home.store, &kept[0].key).unwrap();
        assert_eq!(loan.value.expose(), REAL);
        assert!(home.works("shop") && !home.works("blog"));
        let project = home.folder.path().join("shop");
        let warned = files_with_keys(&[loan], &project);
        assert_eq!(warned, [(".env".to_owned(), "STRIPE_SECRET_KEY".to_owned())]);
        list(&home.paths).unwrap();
    }

    #[test]
    fn another_project_gets_it_without_typing_it_again() {
        let home = Home::new();
        home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]).1.unwrap();
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "blog"), true, &[]);
        ended.unwrap();
        assert!(asked[0].contains("already") && asked[0].contains("~/blog"), "{asked:?}");
        assert!(home.works("shop") && home.works("blog"));
        // Asked here once more, it is about a new value.
        const NEXT: &str = "sk_live_anotherVALUE1234567";
        let (asked, ended) = home.add(("STRIPE_SECRET_KEY", None, "blog"), true, &[NEXT]);
        ended.unwrap();
        assert!(asked[0].contains("Put a new key in its place?"), "{asked:?}");
        let key = &home.kept()[0].key;
        assert_eq!(store::lend(&home.store, key).unwrap().value.expose(), NEXT);
        assert!(home.works("shop") && home.works("blog"));
    }

    #[test]
    fn no_means_no() {
        let home = Home::new();
        home.add(("STRIPE_SECRET_KEY", None, "shop"), false, &[]).1.unwrap();
        assert!(home.kept().is_empty() && !home.paths.keys().exists());
        home.add(("STRIPE_SECRET_KEY", None, "shop"), true, &[REAL]).1.unwrap();
        home.add(("STRIPE_SECRET_KEY", None, "blog"), false, &[]).1.unwrap();
        assert!(!home.works("blog"));
        forget("STRIPE_SECRET_KEY", &home.paths, &home.person(false, &[])).unwrap();
        assert!(home.works("shop"));
        forget("STRIPE_SECRET_KEY", &home.paths, &home.person(true, &[])).unwrap();
        assert!(home.kept().is_empty() && home.store.0.lock().unwrap().is_empty());
        let again = forget("STRIPE_SECRET_KEY", &home.paths, &home.person(true, &[]));
        assert_eq!(again.unwrap_err().exit_code(), 2);
    }

    #[test]
    fn a_key_for_every_folder_is_asked_about_as_such() {
        let home = Home::new();
        let (asked, ended) =
            home.add(("GITHUB_TOKEN", None, "."), true, &["ghp_0123456789abcdefghij"]);
        ended.unwrap();
        assert_eq!(
            asked,
            [
                "Let programs in every folder use GITHUB_TOKEN, only at api.github.com and github.com?"
            ]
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
