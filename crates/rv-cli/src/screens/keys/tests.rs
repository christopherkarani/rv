use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use super::*;

const BODY: &str = "51H8abcdefGHIJKLmnop";

fn stripe() -> String {
    format!("sk_test_{BODY}")
}

fn other_stripe() -> String {
    format!("sk_live_{BODY}Xy12")
}

fn openai() -> String {
    format!("sk-proj-{BODY}wxyz")
}

#[derive(Default)]
struct Memory {
    values: Mutex<HashMap<String, Value>>,
    /// It says that it kept a value, and did not.
    is_losing: AtomicBool,
}

impl Store for Memory {
    fn put(&self, name: &str, value: &Value) -> Result<()> {
        if !self.is_losing.load(Ordering::SeqCst) {
            self.values.lock().unwrap().insert(name.to_owned(), value.clone());
        }
        Ok(())
    }
    fn get(&self, name: &str) -> Result<Option<Value>> {
        Ok(self.values.lock().unwrap().get(name).cloned())
    }
    fn forget(&self, name: &str) -> Result<()> {
        self.values.lock().unwrap().remove(name);
        Ok(())
    }
    fn called(&self) -> &'static str {
        "The Keychain"
    }
}

/// Gives these answers in turn, and remembers what it was asked.
#[derive(Default)]
struct Scripted {
    pastes: RefCell<Vec<String>>,
    says: RefCell<Vec<String>>,
    answers: RefCell<Vec<usize>>,
    /// Rows to turn, counted from 0. `None` gives up.
    turns: Option<Vec<usize>>,
    asked: RefCell<Vec<String>>,
    opened: RefCell<Vec<String>>,
    wiped: Cell<usize>,
    store: Arc<Memory>,
}

impl Scripted {
    fn pastes(mut self, all: &[&str]) -> Self {
        self.pastes = RefCell::new(all.iter().rev().map(|one| (*one).to_owned()).collect());
        self
    }
    fn says(mut self, all: &[&str]) -> Self {
        self.says = RefCell::new(all.iter().rev().map(|one| (*one).to_owned()).collect());
        self
    }
    fn answers(mut self, all: &[usize]) -> Self {
        self.answers = RefCell::new(all.iter().rev().copied().collect());
        self
    }
    fn turns(mut self, all: &[usize]) -> Self {
        self.turns = Some(all.to_vec());
        self
    }
}

impl Person for Scripted {
    fn check(&self, _: &str) -> Result<()> {
        Ok(())
    }
    fn answers(&self, question: &Question<'_>) -> usize {
        self.asked.borrow_mut().push(question.ask.to_owned());
        self.answers.borrow_mut().pop().unwrap_or(question.answers.len() - 1)
    }
    fn types(&self, question: &str) -> Result<Option<Value>> {
        self.asked.borrow_mut().push(question.to_owned());
        Ok(self.pastes.borrow_mut().pop().map(Value::new))
    }
    fn says(&self, question: &str, _: &str) -> Option<String> {
        self.asked.borrow_mut().push(question.to_owned());
        self.says.borrow_mut().pop()
    }
    fn picks(&self, rows: Rows<'_>, mut picked: Vec<bool>, _: &str) -> Option<Vec<bool>> {
        assert_eq!(rows(&picked).len(), picked.len());
        for at in self.turns.as_ref()? {
            picked[*at] = !picked[*at];
        }
        Some(picked)
    }
    fn store(&self, _: &Path) -> Result<Arc<dyn Store>> {
        Ok(Arc::<Memory>::clone(&self.store) as Arc<dyn Store>)
    }
    fn wipes(&self, _: &str) -> bool {
        self.wiped.set(self.wiped.get() + 1);
        true
    }
    fn opens(&self, page: &str) -> bool {
        self.opened.borrow_mut().push(page.to_owned());
        true
    }
}

struct Home {
    folder: tempfile::TempDir,
    paths: Paths,
    store: Arc<Memory>,
}

impl Home {
    fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        for project in ["shop", "blog", "docs"] {
            std::fs::create_dir_all(folder.path().join(project).join(".git")).unwrap();
        }
        let paths = Paths::at(folder.path().join(".rv2"), folder.path());
        Self { folder, paths, store: Arc::default() }
    }

    fn at(&self, project: &str) -> PathBuf {
        self.folder.path().join(project).canonicalize().unwrap()
    }

    fn person(&self) -> Scripted {
        Scripted { store: Arc::clone(&self.store), ..Scripted::default() }
    }

    /// What was asked, and how it ended.
    fn add(
        &self,
        (name, site, project): (Option<&str>, Option<&str>, &str),
        person: Scripted,
    ) -> (Vec<String>, Result<()>) {
        let desk = Desk::new(&self.paths, &person, self.at(project));
        let ended = add::add(&desk, name, site);
        assert!(person.pastes.borrow().is_empty() || ended.is_err(), "not all was asked for");
        (person.asked.take(), ended)
    }

    fn add_stripe(&self, project: &str) {
        self.add((Some("stripe"), None, project), self.person().pastes(&[&stripe()])).1.unwrap();
    }

    fn kept(&self) -> Vec<Kept> {
        index::load(&self.paths.keys()).unwrap()
    }

    /// The values that a program there gets.
    fn values(&self, project: &str) -> Vec<(String, String)> {
        let keys = store::known_in(&self.paths.keys(), &self.at(project)).unwrap();
        keys.iter()
            .map(|key| {
                let loan = store::lend(&*self.store, key).unwrap();
                (loan.key.name, loan.value.expose().to_owned())
            })
            .collect()
    }

    fn value(&self, project: &str) -> Option<String> {
        self.values(project).pop().map(|(_, value)| value)
    }

    fn one(&self, word: &str, project: &str) -> Option<Kept> {
        match found(word, &self.kept(), &self.at(project)) {
            Found::One(kept) => Some(*kept),
            _ => None,
        }
    }

    fn remove(&self, word: &str, project: &str, answers: &[usize]) -> Vec<String> {
        let person = self.person().answers(answers);
        let desk = Desk::new(&self.paths, &person, self.at(project));
        remove::remove(&desk, &self.one(word, project).unwrap()).unwrap();
        person.asked.take()
    }
}

#[test]
fn a_paste_alone_is_enough() {
    let home = Home::new();
    let (asked, ended) = home.add((None, None, "shop"), home.person().pastes(&[&stripe()]));
    ended.unwrap();
    assert_eq!(asked, ["Paste the key"]);
    let kept = &home.kept()[0];
    assert_eq!(
        (&*kept.key.name, places(&kept.key.sites)),
        ("STRIPE_SECRET_KEY", "api.stripe.com".into())
    );
    assert_eq!((ends(&kept.looks), kept.looks.is_test), ("ends in mnop".to_owned(), true));
    assert_eq!((home.value("shop"), home.value("blog")), (Some(stripe()), None));
    // The same one again changes nothing, and asks nothing.
    let (asked, ended) = home.add((None, None, "shop"), home.person().pastes(&[&stripe()]));
    ended.unwrap();
    assert_eq!((asked.len(), home.kept()), (1, vec![kept.clone()]));
    // In another project it works there too.
    home.add((None, None, "blog"), home.person().pastes(&[&stripe()])).1.unwrap();
    assert_eq!((home.kept().len(), home.value("blog")), (1, Some(stripe())));
}

#[test]
fn a_whole_line_brings_its_own_name() {
    let home = Home::new();
    let line = format!("export PAYMENTS_KEY=\"{}\"", stripe());
    home.add((None, None, "shop"), home.person().pastes(&[&line])).1.unwrap();
    assert_eq!(home.values("shop"), [("PAYMENTS_KEY".to_owned(), stripe())]);
    assert_eq!(home.kept()[0].key.sites, [Site::new("api.stripe.com")]);
    assert_eq!(Called::of(&home.kept()[0].key).name, "Stripe");
}

#[test]
fn a_key_that_says_nothing_is_asked_about() {
    let home = Home::new();
    let person =
        home.person().pastes(&[BODY]).says(&["ACME KEY", "ACME_API_KEY", "acme", "api.acme.com"]);
    let (asked, ended) = home.add((None, None, "shop"), person);
    ended.unwrap();
    let (name, site) = ("Which variable holds it?", "Which site is it for?");
    assert_eq!(asked, ["Paste the key", name, name, site, site]);
    let key = &home.kept()[0].key;
    assert_eq!((&*key.name, places(&key.sites)), ("ACME_API_KEY", "api.acme.com".to_owned()));
    assert_eq!(Called::of(key).name, "Acme");
    // Giving up at any question keeps nothing.
    let home = Home::new();
    for says in [&[][..], &["ACME_API_KEY"]] {
        let (_, ended) = home.add((None, None, "shop"), home.person().pastes(&[BODY]).says(says));
        ended.unwrap();
        assert!(home.kept().is_empty() && !home.paths.keys().exists());
    }
}

#[test]
fn a_name_asks_for_the_site_before_the_key() {
    let home = Home::new();
    let person = home.person().pastes(&[BODY]).says(&["api.acme.com, files.acme.com"]);
    let (asked, ended) = home.add((Some("ACME_API_KEY"), None, "shop"), person);
    ended.unwrap();
    assert_eq!(asked, ["Which site is it for?", "Paste the key"]);
    assert_eq!(home.kept()[0].key.sites.len(), 2);
}

#[test]
fn the_same_key_with_another_site_goes_there_from_now_on() {
    let home = Home::new();
    let add = |site| {
        let person = home.person().pastes(&[BODY]);
        home.add((Some("TAVILY_API_KEY"), Some(site), "shop"), person).1.unwrap();
        let kept = home.kept();
        assert_eq!(kept.len(), 1);
        places(&kept[0].key.sites)
    };
    assert_eq!(add("tavily.com"), "tavily.com");
    assert_eq!(add("api.tavily.com"), "api.tavily.com");
    assert_eq!(home.value("shop").as_deref(), Some(BODY));
}

#[test]
fn another_services_key_is_not_kept_under_this_name() {
    let home = Home::new();
    home.add_stripe("shop");
    // No.
    let person = home.person().pastes(&[&openai()]);
    let (asked, ended) = home.add((Some("stripe"), None, "shop"), person);
    ended.unwrap();
    assert_eq!(asked, ["Paste the new key", "Keep it as OpenAI?"]);
    assert_eq!(home.values("shop"), [("STRIPE_SECRET_KEY".to_owned(), stripe())]);
    // The right one after it.
    let person = home.person().pastes(&[&openai(), &other_stripe()]).answers(&[1]);
    home.add((Some("stripe"), None, "shop"), person).1.unwrap();
    assert_eq!(home.values("shop"), [("STRIPE_SECRET_KEY".to_owned(), other_stripe())]);
    // As what it is.
    let person = home.person().pastes(&[&openai()]).answers(&[0]);
    home.add((Some("stripe"), None, "shop"), person).1.unwrap();
    assert_eq!(
        home.values("shop"),
        [("OPENAI_API_KEY".to_owned(), openai()), ("STRIPE_SECRET_KEY".to_owned(), other_stripe())]
    );
    // Neither for a site that was asked for.
    let person = home.person().pastes(&[&openai()]).says(&["api.acme.com"]);
    let (asked, _) = home.add((Some("ACME_API_KEY"), None, "shop"), person);
    assert_eq!(asked.last().unwrap(), "Keep it as OpenAI?");
    assert_eq!(home.kept().len(), 2);
    // Whoever types the site knows better.
    let person = home.person().pastes(&[&openai()]);
    home.add((Some("GATEWAY_KEY"), Some("llm.acme.com"), "shop"), person).1.unwrap();
    assert_eq!(home.kept().len(), 3);
}

#[test]
fn what_is_no_key_is_asked_for_again() {
    let home = Home::new();
    let (webhook, public) = (format!("whsec_{BODY}"), format!("pk_live_{BODY}"));
    let line = format!("STRIPE_SECRET_KEY={}", stripe());
    let person = home.person().pastes(&["sk_test_5", "two words", &webhook, &public, &line]);
    let (asked, ended) = home.add((Some("stripe"), None, "shop"), person);
    ended.unwrap();
    assert_eq!((asked.len(), home.value("shop")), (5, Some(stripe())));
}

#[test]
fn a_second_project_takes_the_same_or_its_own() {
    let home = Home::new();
    home.add_stripe("shop");
    let question = "Which key for ~/blog?";
    let (asked, ended) = home.add((Some("stripe"), None, "blog"), home.person());
    ended.unwrap();
    assert_eq!((asked, home.value("blog")), (vec![question.to_owned()], None), "no means no");

    let person = home.person().answers(&[1]).pastes(&[&other_stripe()]);
    let (asked, ended) = home.add((Some("stripe"), None, "blog"), person);
    ended.unwrap();
    assert_eq!(asked, [question, "Paste the key for ~/blog"]);
    assert_eq!((home.value("shop"), home.value("blog")), (Some(stripe()), Some(other_stripe())));
    // A third one says which.
    home.add((Some("stripe"), None, "docs"), home.person().answers(&[1])).1.unwrap();
    assert_eq!(home.value("docs"), Some(other_stripe()));

    // Each word means the key of the project where it is typed.
    assert_eq!(home.one("stripe", "blog").unwrap().key.which.as_deref(), Some("blog"));
    assert_eq!(home.one("stripe", "shop").unwrap().key.which, None);
}

#[test]
fn a_new_key_for_one_of_two_projects_leaves_the_other_alone() {
    for (answer, blog) in [(0, stripe()), (1, other_stripe())] {
        let home = Home::new();
        home.add_stripe("shop");
        home.add((Some("stripe"), None, "blog"), home.person().answers(&[0])).1.unwrap();
        let person = home.person().answers(&[answer]).pastes(&[&other_stripe()]);
        let (asked, ended) = home.add((Some("stripe"), None, "shop"), person);
        ended.unwrap();
        assert_eq!(asked[0], "Where is the new key for?");
        assert_eq!((home.value("shop"), home.value("blog")), (Some(other_stripe()), Some(blog)));
    }
}

#[test]
fn swap_changes_the_value_and_nothing_else() {
    let home = Home::new();
    home.add_stripe("shop");
    home.add((Some("stripe"), None, "blog"), home.person().answers(&[0])).1.unwrap();
    let before = home.kept().remove(0);
    // The one that is there is no new one.
    let person = home.person().pastes(&[&stripe(), &other_stripe()]).answers(&[0]);
    let desk = Desk::new(&home.paths, &person, home.at("blog"));
    swap::swap(&desk, &before).unwrap();
    assert_eq!(person.asked.take().last().unwrap(), "Open Stripe's key page?");
    assert_eq!(person.opened.take(), ["https://dashboard.stripe.com/apikeys"]);
    assert_eq!(person.wiped.get(), 1);
    let after = home.kept().remove(0);
    assert_eq!((&after.key, &after.folders), (&before.key, &before.folders));
    assert_eq!(ends(&after.looks), "ends in Xy12");
    assert_eq!(
        (home.value("shop"), home.value("blog")),
        (Some(other_stripe()), Some(other_stripe()))
    );
    // Esc.
    let person = home.person();
    swap::swap(&Desk::new(&home.paths, &person, home.at("shop")), &after).unwrap();
    assert_eq!(home.value("shop"), Some(other_stripe()));
}

#[test]
fn remove_takes_it_from_here_or_from_everywhere() {
    let home = Home::new();
    home.add_stripe("shop");
    home.add((Some("stripe"), None, "blog"), home.person().answers(&[0])).1.unwrap();
    assert_eq!(home.remove("stripe", "shop", &[2]), ["Take it away from?"]);
    assert!(home.value("shop").is_some());
    home.remove("stripe", "shop", &[0]);
    assert_eq!((home.value("shop"), home.value("blog")), (None, Some(stripe())));
    // The only project that is left. `no` comes first.
    assert_eq!(home.remove("stripe", "blog", &[]), ["Remove Stripe?"]);
    assert!(home.value("blog").is_some());
    // From a folder where it does not work.
    assert_eq!(home.remove("stripe", "docs", &[]), ["Remove Stripe from ~/blog?"]);
    home.remove("stripe", "blog", &[0, 1]);
    assert!(home.kept().is_empty() && home.store.values.lock().unwrap().is_empty());

    home.add_stripe("shop");
    home.add((Some("stripe"), None, "blog"), home.person().answers(&[0])).1.unwrap();
    home.remove("stripe", "shop", &[1, 1]);
    assert!(home.kept().is_empty() && home.store.values.lock().unwrap().is_empty());
}

#[test]
fn a_removed_copy_leaves_the_other_projects_key() {
    let home = Home::new();
    home.add_stripe("shop");
    let person = home.person().answers(&[1]).pastes(&[&other_stripe()]);
    home.add((Some("stripe"), None, "blog"), person).1.unwrap();
    home.remove("stripe", "blog", &[0]);
    assert_eq!((home.value("shop"), home.value("blog")), (Some(stripe()), None));
    assert_eq!(home.store.values.lock().unwrap().len(), 1);
}

#[test]
fn the_keys_of_a_file_move_and_leave_a_note() {
    let home = Home::new();
    let file = home.at("shop").join(".env");
    let text = format!(
        "PORT=3000\nSTRIPE_SECRET_KEY={}\nACME_API_KEY={BODY}7c5b\nOPENAI_API_KEY={}\n",
        stripe(),
        openai()
    );
    std::fs::write(&file, &text).unwrap();
    let env = |person: &Scripted| {
        env::add(&Desk::new(&home.paths, person, home.at("shop")), Path::new(".env"), None)
    };
    // Esc, and nothing picked.
    env(&home.person()).unwrap();
    env(&home.person().turns(&[0, 2])).unwrap();
    assert!(home.kept().is_empty() && !home.paths.keys().exists());

    // Unless the person says so, the file stays as it is.
    let person = home.person().turns(&[]);
    env(&person).unwrap();
    assert_eq!(person.asked.take(), ["Take them out of .env?"]);
    assert_eq!((home.kept().len(), std::fs::read_to_string(&file).unwrap()), (2, text));

    let person = home.person().turns(&[1]).says(&["api.acme.com"]).answers(&[0]);
    env(&person).unwrap();
    assert_eq!(person.asked.take(), ["Which site is ACME_API_KEY for?", "Take them out of .env?"]);
    assert_eq!(home.values("shop").len(), 3);
    let note = "# STRIPE_SECRET_KEY, ACME_API_KEY, OPENAI_API_KEY are in rv";
    assert_eq!(std::fs::read_to_string(&file).unwrap(), format!("PORT=3000\n{note}\n"));

    let missing =
        env::add(&Desk::new(&home.paths, &home.person(), home.at("blog")), Path::new(".env"), None);
    assert_eq!(missing.unwrap_err().exit_code(), 2);
}

/// The file may have the only copy of a key.
#[test]
fn a_file_keeps_what_rv_does_not_have() {
    let home = Home::new();
    let file = home.at("shop").join(".env");
    // The first one is another key, and only the last one counts.
    let text = format!(
        "OPENAI_API_KEY={}\nSTRIPE_SECRET_KEY={}\nPORT=3000\nSTRIPE_SECRET_KEY={}\n",
        openai(),
        other_stripe(),
        stripe()
    );
    std::fs::write(&file, &text).unwrap();
    let env = |person: &Scripted| {
        env::add(&Desk::new(&home.paths, person, home.at("shop")), Path::new(".env"), None)
    };

    let person = home.person().turns(&[]).answers(&[0]);
    home.store.is_losing.store(true, Ordering::SeqCst);
    let refused = env(&person).unwrap_err().to_string();
    assert!(refused.contains("could not read OPENAI_API_KEY back"), "{refused}");
    assert_eq!(std::fs::read_to_string(&file).unwrap(), text);

    home.store.is_losing.store(false, Ordering::SeqCst);
    env(&home.person().turns(&[]).answers(&[0])).unwrap();
    assert_eq!(home.value("shop"), Some(stripe()));
    let left = format!(
        "# OPENAI_API_KEY, STRIPE_SECRET_KEY are in rv\nSTRIPE_SECRET_KEY={}\nPORT=3000\n",
        other_stripe()
    );
    assert_eq!(std::fs::read_to_string(&file).unwrap(), left);
}

#[test]
fn a_file_never_changes_another_projects_key() {
    let home = Home::new();
    home.add_stripe("shop");
    home.add((Some("stripe"), None, "blog"), home.person().answers(&[0])).1.unwrap();
    let text = format!("STRIPE_SECRET_KEY={}\n", other_stripe());
    std::fs::write(home.at("blog").join(".env"), text).unwrap();
    // rv has another one here, so a person has to pick it.
    let person = home.person().turns(&[0]);
    let desk = Desk::new(&home.paths, &person, home.at("blog"));
    env::add(&desk, Path::new(".env"), None).unwrap();
    assert_eq!((home.value("shop"), home.value("blog")), (Some(stripe()), Some(other_stripe())));
}

#[test]
fn a_word_finds_its_key_or_the_nearest_one() {
    let home = Home::new();
    home.add_stripe("shop");
    for word in ["stripe", "Stripe", "STRIPE_SECRET_KEY"] {
        assert!(home.one(word, "shop").is_some(), "{word}");
    }
    assert_eq!((variable("aws"), variable("ACME_API_KEY")), (known::AWS_SECRET, "ACME_API_KEY"));
    let near = |word: &str| match found(word, &home.kept(), &home.at("shop")) {
        Found::Near(name, _, command) => Some((name, command)),
        _ => None,
    };
    let stripe = Some(("Stripe".to_owned(), "rv keys stripe".to_owned()));
    assert_eq!((near("stirpe"), near("strip")), (stripe.clone(), stripe));
    assert_eq!((near("github"), near("")), (None, None));
    // Two of one service: which is meant is not clear.
    let person = home.person().pastes(&[&other_stripe()]);
    home.add((Some("STRIPE_LIVE_KEY"), None, "shop"), person).1.unwrap();
    assert!(
        matches!(found("stripe", &home.kept(), &home.at("shop")), Found::Many(names) if names.len() == 2)
    );
}

#[test]
fn a_key_added_at_home_works_in_every_folder() {
    let home = Home::new();
    let github = format!("ghp_{BODY}");
    home.add((Some("GITHUB_TOKEN"), None, "."), home.person().pastes(&[&github])).1.unwrap();
    let kept = &home.kept()[0];
    assert_eq!(folders(kept, &home.paths), "every folder");
    assert!(goes_to(&kept.key.sites).starts_with("api.github.com and github.com "));
    assert_eq!(
        (home.value("shop"), home.value("blog")),
        (Some(github.clone()), Some(github.clone()))
    );
    // One project can have its own beside it, and falls back when it goes.
    let own = format!("ghp_{BODY}wxyz");
    let person = home.person().answers(&[0]).pastes(&[&own]);
    let (asked, ended) = home.add((Some("github"), None, "shop"), person);
    ended.unwrap();
    assert_eq!(asked, ["Where is the new key for?", "Paste the new key"]);
    assert_eq!((home.value("shop"), home.value("blog")), (Some(own), Some(github.clone())));
    home.remove("github", "shop", &[0]);
    assert_eq!(home.value("shop"), Some(github));
}

#[test]
fn an_aws_pair_is_one_key() {
    let sites = "s3.eu-central-1.amazonaws.com, sqs.eu-central-1.amazonaws.com";
    let id = concat!("AKIA", "IOSFODNN7EXAMPLE");
    let secret = concat!("wJalrXUtnFEMI/K7MDENG", "/bPxRfiCYEXAMPLEKEY");
    // By its name, and by its first half alone.
    for (name, site) in
        [(Some("AWS_ACCESS_KEY_ID"), Some(sites)), (Some("aws"), None), (None, None)]
    {
        let home = Home::new();
        let person = home.person().pastes(&[id, secret]);
        let person = if site.is_none() { person.says(&["acme.com", sites]) } else { person };
        home.add((name, site, "shop"), person).1.unwrap();
        let key = home.kept().remove(0).key;
        assert_eq!((key.name.as_str(), key.sites.len()), ("AWS_SECRET_ACCESS_KEY", 2));
        assert_eq!(home.value("shop").unwrap(), format!("{id}:{secret}"));
    }
    // One half in place of the other is noticed.
    let home = Home::new();
    let person = home.person().pastes(&[secret, id]);
    assert!(home.add((Some("aws"), Some(sites), "shop"), person).1.is_err());
}

#[test]
fn what_makes_no_sense_is_refused_before_a_question() {
    let home = Home::new();
    let (key, github) = (stripe(), format!("ghp_{BODY}ABCDEFGHIJ012345"));
    for (name, site) in [
        (&*key, None),
        (&*github, None),
        ("ACME_API_KEY", Some("http://api.acme.com")),
        ("ACME_API_KEY", Some("*.acme.com")),
        ("AWS_SECRET_ACCESS_KEY", Some("sts.amazonaws.com")),
        ("HTTPS_PROXY", Some("api.acme.com")),
    ] {
        let (asked, ended) = home.add((Some(name), site, "shop"), home.person());
        let refused = ended.unwrap_err();
        assert_eq!((refused.exit_code(), asked.len()), (64, 0), "{refused}");
        assert!(!refused.to_string().contains(BODY));
    }
    assert!(home.kept().is_empty());
}
