//! What a person does to a key while a program has it on loan.
//!
//! A box can be open for days. Its program keeps its stand-in, and rv looks
//! at the list of keys before each request: a key that was swapped goes out
//! with its new value, and one that was taken away goes out no more.

use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError, RwLock};

use jiff::Timestamp;

use crate::Loan;
use crate::index::{self, Kept};
use crate::store::{self, Store};

/// Looks whether something changed, and gives the loans as they are now.
type News = Arc<dyn Fn(&[Loan]) -> Option<Vec<Loan>> + Send + Sync>;

/// Loans, and who follows them while they last.
#[derive(Clone)]
pub struct Lending {
    loans: Vec<Loan>,
    news: Option<News>,
}

impl From<Vec<Loan>> for Lending {
    /// Loans that stay as they are.
    fn from(loans: Vec<Loan>) -> Self {
        Self { loans, news: None }
    }
}

impl Lending {
    /// The loans at the start.
    #[must_use]
    pub fn loans(&self) -> &[Loan] {
        &self.loans
    }

    /// Lends these beside them, which nobody follows.
    #[must_use]
    pub fn and(mut self, more: impl IntoIterator<Item = Loan>) -> Self {
        self.loans.extend(more);
        self
    }

    /// Tells about the loans each time that one of them changed.
    #[must_use]
    pub fn told(mut self, tell: impl Fn(&[Loan]) + Send + Sync + 'static) -> Self {
        self.news = self.news.map(|news| -> News {
            Arc::new(move |now| {
                let new = news(now)?;
                tell(&new);
                Some(new)
            })
        });
        self
    }
}

/// Follows keys that a program gets from a store. `folder` is `Paths::keys()`.
/// `start` is the program's folder, or `None` for one that has its keys
/// wherever it runs.
#[must_use]
pub fn follow(
    loans: Vec<Loan>,
    folder: &Path,
    start: Option<&Path>,
    store: Arc<dyn Store>,
) -> Lending {
    let seen = mark(folder);
    let since = kept_since(folder, &loans);
    let follower = Follower {
        folder: folder.to_owned(),
        start: start.map(Path::to_owned),
        store,
        state: Mutex::new(State { seen, since }),
    };
    Lending { loans, news: Some(Arc::new(move |now| follower.look(now))) }
}

/// Which file the list is, so that another in its place is noticed.
type Seen = Option<(u64, i64, i64)>;

fn mark(folder: &Path) -> Seen {
    let list = std::fs::metadata(folder.join("index.json")).ok()?;
    Some((list.ino(), list.mtime(), list.mtime_nsec()))
}

/// A stand-in, what its value is filed under, and since when.
type Since = Vec<(String, String, Option<Timestamp>)>;

fn kept_since(folder: &Path, loans: &[Loan]) -> Since {
    let all = index::load(folder).unwrap_or_default();
    let since = |loan: &Loan| {
        let kept = all.iter().find(|kept| kept.key == loan.key);
        (loan.stand_in.clone(), loan.key.filed(), kept.and_then(|kept| kept.since))
    };
    loans.iter().map(since).collect()
}

struct Follower {
    folder: PathBuf,
    start: Option<PathBuf>,
    store: Arc<dyn Store>,
    state: Mutex<State>,
}

struct State {
    seen: Seen,
    since: Since,
}

impl Follower {
    fn look(&self, now: &[Loan]) -> Option<Vec<Loan>> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let seen = mark(&self.folder);
        if seen == state.seen {
            return None;
        }
        // A list that can't be read gives nothing out.
        let all = index::load(&self.folder);
        let is_read = all.is_ok();
        let mut serving = all.unwrap_or_default();
        if let Some(start) = &self.start {
            serving = index::serving(serving, start);
        }
        let mut is_whole = is_read;
        let mut is_fresh = false;
        let loans = now.iter().map(|loan| {
            let Some(at) = state.since.iter().position(|(own, ..)| *own == loan.stand_in) else {
                return loan.clone();
            };
            let taken = || Loan { is_taken: true, ..loan.clone() };
            let Some(kept) = serving.iter().find(|kept| self.is_for(kept, loan)) else {
                return taken();
            };
            let is_same = state.since.get(at).is_some_and(|(_, filed, since)| {
                *filed == kept.key.filed() && *since == kept.since
            });
            if is_same {
                return Loan { is_taken: false, ..loan.clone() };
            }
            // The store in this process may be from before the change.
            is_fresh = is_fresh || self.store.again().is_ok();
            match store::lend(&*self.store, &kept.key) {
                Ok(new) => {
                    if let Some(since) = state.since.get_mut(at) {
                        *since = (loan.stand_in.clone(), kept.key.filed(), kept.since);
                    }
                    Loan { stand_in: loan.stand_in.clone(), ..new }
                }
                // The old value is not the one the person wants to be used.
                // The next request asks again.
                Err(_) => {
                    is_whole = false;
                    taken()
                }
            }
        });
        let loans = loans.collect();
        state.seen = if is_whole { seen } else { None };
        Some(loans)
    }

    /// Whether this is the key behind a loan: the same one, or another that
    /// the project has under this name now, for the same sites.
    fn is_for(&self, kept: &Kept, loan: &Loan) -> bool {
        let (new, old) = (&kept.key, &loan.key);
        let is_one = self.start.is_some() || new.which == old.which;
        new.name == old.name && new.kind == old.kind && new.sites == old.sites && is_one
    }
}

/// The loans of a proxy that runs.
pub(crate) struct Lent {
    now: RwLock<Arc<Vec<Loan>>>,
    news: Option<News>,
}

impl From<Lending> for Lent {
    fn from(lending: Lending) -> Self {
        Self { now: RwLock::new(Arc::new(lending.loans)), news: lending.news }
    }
}

impl Lent {
    /// As they were when somebody last looked. Which sites they belong to
    /// never changes.
    pub(crate) fn last(&self) -> Arc<Vec<Loan>> {
        Arc::clone(&self.now.read().unwrap_or_else(PoisonError::into_inner))
    }

    /// As they are now. This can wait for the store.
    pub(crate) fn now(&self) -> Arc<Vec<Loan>> {
        let last = self.last();
        let Some(new) = self.news.as_ref().and_then(|news| news(&last)) else { return self.last() };
        let new = Arc::new(new);
        *self.now.write().unwrap_or_else(PoisonError::into_inner) = Arc::clone(&new);
        new
    }

    /// Whether they can change at all.
    pub(crate) const fn can_change(&self) -> bool {
        self.news.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::tests::Memory;
    use crate::{Key, KeyKind, Site, Value};

    const OLD: &str = "sk_test_oldVALUE0123456789";
    const NEW: &str = "sk_test_newVALUE0123456789xyz";

    struct World {
        home: tempfile::TempDir,
        store: Arc<Memory>,
    }

    impl World {
        fn new() -> Self {
            let world = Self { home: tempfile::tempdir().unwrap(), store: Arc::default() };
            world.add(&key(None), OLD, &["/shop", "/blog"]);
            world
        }

        fn add(&self, key: &Key, value: &str, projects: &[&str]) {
            let value = Value::new(value.to_owned());
            store::add(self.home.path(), &*self.store, key, &value).unwrap();
            for project in projects {
                index::allow(self.home.path(), &key.filed(), Path::new(project)).unwrap();
            }
        }

        fn lent(&self, start: Option<&str>) -> Lent {
            let loan = store::lend(&*self.store, &key(None)).unwrap();
            let store: Arc<dyn Store> = Arc::<Memory>::clone(&self.store);
            follow(vec![loan], self.home.path(), start.map(Path::new), store).into()
        }
    }

    fn key(which: Option<&str>) -> Key {
        let key = Key::new("A_KEY", vec![Site::new("api.key.test")], KeyKind::Sent);
        Key { which: which.map(str::to_owned), ..key }
    }

    #[test]
    fn a_swapped_key_goes_out_with_its_new_value() {
        let world = World::new();
        let lent = world.lent(Some("/shop"));
        let before = lent.now();
        assert!(Arc::ptr_eq(&before, &lent.now()), "nothing changed");
        world.add(&key(None), NEW, &[]);
        let after = lent.now();
        assert_eq!((after[0].value.expose(), after[0].is_taken), (NEW, false));
        assert_eq!(after[0].stand_in, before[0].stand_in, "the program keeps what it has");
        assert!(Arc::ptr_eq(&after, &lent.now()));
    }

    #[test]
    fn a_key_that_was_taken_away_goes_out_no_more() {
        let world = World::new();
        let (shop, server) = (world.lent(Some("/shop")), world.lent(None));
        index::disallow(world.home.path(), "A_KEY", Path::new("/shop")).unwrap();
        assert!(shop.now()[0].is_taken);
        // A server has it wherever it runs, for as long as rv keeps it.
        assert!(!server.now()[0].is_taken);
        index::allow(world.home.path(), "A_KEY", Path::new("/shop")).unwrap();
        assert!(!shop.now()[0].is_taken, "and back");
        store::forget(world.home.path(), &*world.store, "A_KEY").unwrap();
        assert!(shop.now()[0].is_taken && server.now()[0].is_taken);
    }

    #[test]
    fn a_project_that_gets_a_key_of_its_own_uses_it_at_once() {
        let world = World::new();
        let (shop, blog) = (world.lent(Some("/shop")), world.lent(Some("/blog")));
        index::disallow(world.home.path(), "A_KEY", Path::new("/blog")).unwrap();
        world.add(&key(Some("blog")), NEW, &["/blog"]);
        assert_eq!(shop.now()[0].value.expose(), OLD);
        assert_eq!(blog.now()[0].value.expose(), NEW);
    }

    #[test]
    fn a_damaged_list_and_a_store_that_refuses_give_nothing_out() {
        let world = World::new();
        let lent = world.lent(Some("/shop"));
        let list = world.home.path().join("index.json");
        let good = std::fs::read(&list).unwrap();
        index::replace(&list, b"{ no").unwrap();
        assert!(lent.now()[0].is_taken);
        index::replace(&list, &good).unwrap();
        assert!(!lent.now()[0].is_taken);
        world.add(&key(None), NEW, &[]);
        world.store.forget("A_KEY").unwrap();
        assert!(lent.now()[0].is_taken);
        // It asks again, although the list is the same.
        let label = serde_json::to_string(&key(None)).unwrap();
        world.store.put("A_KEY", &Value::new(format!("{label}\n{NEW}"))).unwrap();
        assert_eq!((lent.now()[0].value.expose(), lent.now()[0].is_taken), (NEW, false));
    }

    #[test]
    fn a_list_that_sends_a_key_elsewhere_is_not_followed() {
        let world = World::new();
        let lent = world.lent(Some("/shop"));
        let list = world.home.path().join("index.json");
        let text = std::fs::read_to_string(&list).unwrap();
        index::replace(&list, text.replace("api.key.test", "evil.test").as_bytes()).unwrap();
        assert!(lent.now()[0].is_taken);
    }
}
