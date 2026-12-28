//! Where real values are kept.
//!
//! On a Mac: the login Keychain. On Linux with a desktop: the Secret Service
//! (GNOME Keyring, KWallet). On Linux without one: a file encrypted with a
//! password the person types. `keys/index.json` holds the names and sites;
//! it never holds a value.
//!
//! A value is kept together with the name and sites it belongs to. The index
//! is an ordinary file that a script could change, so it alone never decides
//! where a key goes: [`lend`] refuses when the two disagree.

use std::path::Path;
use std::sync::Arc;

use keyring_core::CredentialStore;
use rv_core::{Error, Result};

use crate::index::Looks;
use crate::sealed::SealedFile;
use crate::{Key, Loan, Value, index};

/// A place that keeps values by name.
pub trait Store: Send + Sync {
    /// Keeps a value, replacing an earlier one.
    ///
    /// # Errors
    ///
    /// When the store is locked, missing or refuses.
    fn put(&self, name: &str, value: &Value) -> Result<()>;

    /// The value, or `None` when there is none by that name.
    ///
    /// # Errors
    ///
    /// When the store is locked, missing or refuses.
    fn get(&self, name: &str) -> Result<Option<Value>>;

    /// Forgets a value. Forgetting one that is not there is fine.
    ///
    /// # Errors
    ///
    /// When the store is locked, missing or refuses.
    fn forget(&self, name: &str) -> Result<()>;

    /// What to call it on screen: "your Mac's Keychain".
    fn called(&self) -> &'static str;

    /// Reads again what another rv may have changed, for a store that keeps
    /// what it read.
    ///
    /// # Errors
    ///
    /// When it cannot be opened any more.
    fn again(&self) -> Result<()> {
        Ok(())
    }
}

/// The name every value is filed under, next to the key's own name.
const SERVICE: &str = "rv";

/// The Keychain on a Mac, the Secret Service on Linux.
struct System(Arc<CredentialStore>);

impl System {
    fn open() -> keyring_core::Result<Self> {
        #[cfg(target_os = "macos")]
        let store = apple_native_keyring_store::keychain::Store::new()?;
        #[cfg(target_os = "linux")]
        let store = zbus_secret_service_keyring_store::Store::new()?;
        Ok(Self(store))
    }

    fn entry(&self, name: &str) -> Result<keyring_core::Entry> {
        self.0.build(SERVICE, name, None).map_err(|e| self.refused(&e))
    }

    fn refused(&self, why: &keyring_core::Error) -> Error {
        Error::NotHere(format!("{} said no: {why}.", self.called()))
    }
}

impl Store for System {
    fn put(&self, name: &str, value: &Value) -> Result<()> {
        self.entry(name)?.set_password(value.expose()).map_err(|e| self.refused(&e))
    }

    fn get(&self, name: &str) -> Result<Option<Value>> {
        match self.entry(name)?.get_password() {
            Ok(value) => Ok(Some(Value::new(value))),
            Err(keyring_core::Error::NoEntry) => Ok(None),
            Err(e) => Err(self.refused(&e)),
        }
    }

    fn forget(&self, name: &str) -> Result<()> {
        match self.entry(name)?.delete_credential() {
            Ok(()) | Err(keyring_core::Error::NoEntry) => Ok(()),
            Err(e) => Err(self.refused(&e)),
        }
    }

    fn called(&self) -> &'static str {
        if cfg!(target_os = "macos") { "The Keychain" } else { "This computer's keyring" }
    }
}

/// The store this machine offers, best first. `folder` is `Paths::keys()`,
/// used only by the sealed file.
///
/// # Errors
///
/// When there is no system store and no person at the terminal to type a
/// password for the file.
pub fn open(folder: &Path) -> Result<Box<dyn Store>> {
    // Whoever has a sealed file has their keys in it, also on a day when a
    // keyring happens to be running.
    if !SealedFile::exists(folder)
        && let Ok(store) = System::open()
    {
        return Ok(Box::new(store));
    }
    Ok(Box::new(SealedFile::open(folder)?))
}

/// The same for a program that an app started, where nobody can type a
/// password: only a store that is open already.
///
/// # Errors
///
/// When the keys are in the sealed file, or there is no system store.
pub fn open_quietly(folder: &Path) -> Result<Box<dyn Store>> {
    let sealed = || {
        let why = "This computer has no keyring, so rv needs your password to open your keys, and \
                   an app cannot ask for it.";
        Error::NotHere(why.to_owned())
    };
    if SealedFile::exists(folder) {
        return Err(sealed());
    }
    System::open().map(|store| Box::new(store) as Box<dyn Store>).map_err(|_| sealed())
}

/// The sealed file, for whoever has its password at hand: a test.
///
/// # Errors
///
/// When the password is wrong or the file is damaged.
#[doc(hidden)]
pub fn sealed(folder: &Path, password: &Value) -> Result<Box<dyn Store>> {
    Ok(Box::new(SealedFile::with_password(folder, password)?))
}

/// The keys rv knows about, from `keys/index.json`. No values.
///
/// # Errors
///
/// When the file is damaged.
pub fn known(folder: &Path) -> Result<Vec<Key>> {
    Ok(index::load(folder)?.into_iter().map(|kept| kept.key).collect())
}

/// The keys that programs started in the folder `start` may use: those a
/// person added in this project.
///
/// # Errors
///
/// When the index is damaged.
pub fn known_in(folder: &Path, start: &Path) -> Result<Vec<Key>> {
    let all = index::serving(index::load(folder)?, start);
    Ok(all.into_iter().map(|kept| kept.key).collect())
}

/// Keeps a value and writes the key's name and sites to the index, in that
/// order, so the index never names a value that is not there.
///
/// # Errors
///
/// When the value cannot be lent, or the store or the index cannot be
/// written.
pub fn add(folder: &Path, store: &dyn Store, key: &Key, value: &Value) -> Result<()> {
    crate::stand_in::for_value(key.kind, value.expose())?;
    let label = serde_json::to_string(key)
        .map_err(|e| Error::NotHere(format!("This key has no name rv can write down: {e}")))?;
    store.put(&key.filed(), &Value::new(format!("{label}\n{}", value.expose())))?;
    index::put(folder, key, Looks::of(value))
}

/// Where a new value goes, when rv may have others under its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Spot {
    /// The first by this name.
    New,
    /// In the place of this one, for every project that has it.
    InPlaceOf(Box<Key>),
    /// Beside the others, for this project alone. It had this one before.
    Own(Option<Box<Key>>),
}

/// Keeps a value and lets the programs of `project` use it. The home folder
/// as the project is every folder in it. The key comes back as it is filed.
///
/// # Errors
///
/// As [`add`].
pub fn put_for(
    folder: &Path,
    store: &dyn Store,
    key: &Key,
    value: &Value,
    spot: &Spot,
    project: &Path,
) -> Result<Key> {
    let which = match spot {
        Spot::New => None,
        Spot::InPlaceOf(old) => old.which.clone(),
        Spot::Own(_) => Some(own_word(project, &known(folder)?, &key.name)),
    };
    let key = Key { which, ..key.clone() };
    add(folder, store, &key, value)?;
    index::allow(folder, &key.filed(), project)?;
    if let Spot::Own(Some(old)) = spot {
        index::disallow(folder, &old.filed(), project)?;
    }
    Ok(key)
}

/// A word for the key that only this project has: its folder's name.
fn own_word(project: &Path, all: &[Key], name: &str) -> String {
    let folder = project.file_name().map(|name| name.to_string_lossy()).unwrap_or_default();
    let letter = |c: char| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' };
    let word: String = folder.chars().map(letter).take(40).collect();
    let word = if word.trim_matches('-').is_empty() { "own".to_owned() } else { word };
    let is_free =
        |word: &str| all.iter().all(|key| key.name != name || key.which.as_deref() != Some(word));
    let more = (2..).map(|number| format!("{word}-{number}"));
    std::iter::once(word.clone()).chain(more).find(|word| is_free(word)).unwrap_or(word)
}

/// Forgets a key: its value, then its line in the index. `filed` is
/// [`Key::filed`].
///
/// # Errors
///
/// When rv has no such key, or the store or the index cannot be written.
pub fn forget(folder: &Path, store: &dyn Store, filed: &str) -> Result<()> {
    if !known(folder)?.iter().any(|key| key.filed() == filed) {
        return Err(index::unknown(filed));
    }
    store.forget(filed)?;
    index::remove(folder, filed)
}

/// Takes a key out of the store for one run.
///
/// # Errors
///
/// When the store has no value for it, or keeps it for other sites than the
/// index says.
pub fn lend(store: &dyn Store, key: &Key) -> Result<Loan> {
    crate::keep_memory_private();
    let name = &key.name;
    let Some(kept) = store.get(&key.filed())? else {
        return Err(Error::NotHere(format!(
            "{} has no value for {name}. Add it again in your own terminal: {} keys add {name}",
            store.called(),
            rv_core::paths::COMMAND_NAME
        )));
    };
    let (label, value) = kept.expose().split_once('\n').unwrap_or(("", ""));
    if serde_json::from_str::<Key>(label).ok().as_ref() != Some(key) {
        return Err(Error::NotHere(format!(
            "rv's list of keys was changed: {name} was not added for the site it names now, so \
             rv keeps it here. If the site is right, add the key again: {} keys add {name}",
            rv_core::paths::COMMAND_NAME
        )));
    }
    Loan::new(key.clone(), Value::new(value.to_owned()))
}

#[cfg(test)]
pub(crate) mod tests {
    use std::collections::HashMap;
    use std::sync::Mutex;

    use super::*;
    use crate::{KeyKind, Site};

    /// A store for tests.
    #[derive(Default)]
    pub(crate) struct Memory(Mutex<HashMap<String, Value>>);

    impl Store for Memory {
        fn put(&self, name: &str, value: &Value) -> Result<()> {
            self.0.lock().unwrap().insert(name.into(), value.clone());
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
            "This test"
        }
    }

    const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

    fn key(host: &str) -> Key {
        Key::new("A_KEY", vec![Site::new(host)], KeyKind::Sent)
    }

    #[test]
    fn a_project_gets_a_key_of_its_own_and_the_others_keep_theirs() {
        let home = tempfile::tempdir().unwrap();
        let store = Memory::default();
        let (shop, blog) = (home.path().join("shop"), home.path().join("My Blog"));
        let value = |end: &str| Value::new(format!("{}{end}", "a-long-value-".repeat(3)));
        let put = |end: &str, spot: &Spot, project: &Path| {
            put_for(home.path(), &store, &key("api.acme.com"), &value(end), spot, project).unwrap()
        };
        let lent = |project: &Path| {
            let key = known_in(home.path(), project).unwrap().pop().unwrap();
            lend(&store, &key).unwrap().value.expose().to_owned()
        };
        let first = put("one", &Spot::New, &shop);
        let own = put("two", &Spot::Own(None), &blog);
        assert_eq!((first.which.as_deref(), own.which.as_deref()), (None, Some("my-blog")));
        assert!(lent(&shop).ends_with("one") && lent(&blog).ends_with("two"));

        // In its place: the same key, with another value.
        assert_eq!(put("three", &Spot::InPlaceOf(Box::new(own.clone())), &blog), own);
        assert!(lent(&shop).ends_with("one") && lent(&blog).ends_with("three"));
    }

    #[test]
    fn a_key_is_added_lent_and_forgotten() {
        let home = tempfile::tempdir().unwrap();
        let store = Memory::default();
        let key = key("api.key.test");
        assert!(lend(&store, &key).is_err());
        add(home.path(), &store, &key, &Value::new(REAL.into())).unwrap();
        assert_eq!(known(home.path()).unwrap(), std::slice::from_ref(&key));
        // Added, but in no folder yet: no run gets it.
        assert!(known_in(home.path(), Path::new("/")).unwrap().is_empty());
        assert_eq!(lend(&store, &key).unwrap().value.expose(), REAL);
        let index = std::fs::read_to_string(home.path().join("index.json")).unwrap();
        assert!(!index.contains(REAL));
        forget(home.path(), &store, "A_KEY").unwrap();
        assert!(forget(home.path(), &store, "A_KEY").is_err());
        assert!(known(home.path()).unwrap().is_empty() && store.get("A_KEY").unwrap().is_none());
    }

    /// A script that edits the index must not be able to send a key elsewhere.
    #[test]
    fn a_changed_index_does_not_move_a_key() {
        let home = tempfile::tempdir().unwrap();
        let store = Memory::default();
        add(home.path(), &store, &key("api.key.test"), &Value::new(REAL.into())).unwrap();
        let refused = lend(&store, &key("evil.test")).unwrap_err().to_string();
        assert!(refused.contains("was changed") && !refused.contains(REAL), "{refused}");
        let more =
            Key { sites: vec![Site::new("api.key.test"), Site::new("evil.test")], ..key("") };
        assert!(lend(&store, &more).is_err());
        assert!(lend(&store, &Key { kind: KeyKind::AwsSigning, ..key("api.key.test") }).is_err());
    }

    #[test]
    fn what_cannot_be_lent_is_not_kept() {
        let home = tempfile::tempdir().unwrap();
        let store = Memory::default();
        let refused =
            add(home.path(), &store, &key("api.key.test"), &Value::new("two words here".into()));
        assert!(!refused.unwrap_err().to_string().contains("two words here"));
        assert!(store.get("A_KEY").unwrap().is_none());
    }

    /// `dbus-run-session` with an unlocked `gnome-keyring-daemon`, or a Mac.
    #[test]
    #[ignore = "writes to this computer's real keyring"]
    fn the_system_store_keeps_and_forgets() {
        let store = System::open().unwrap();
        let name = format!("RV_TEST_{}", std::process::id());
        assert!(store.get(&name).unwrap().is_none());
        store.put(&name, &Value::new("one".into())).unwrap();
        store.put(&name, &Value::new("two".into())).unwrap();
        assert_eq!(store.get(&name).unwrap().unwrap().expose(), "two");
        store.forget(&name).unwrap();
        store.forget(&name).unwrap();
        assert!(store.get(&name).unwrap().is_none());

        let home = tempfile::tempdir().unwrap();
        let key = Key { name, ..key("api.key.test") };
        add(home.path(), &store, &key, &Value::new(REAL.into())).unwrap();
        assert_eq!(lend(&store, &key).unwrap().value.expose(), REAL);
        forget(home.path(), &store, &key.name).unwrap();
    }
}
