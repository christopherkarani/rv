//! `browser/<project>/<site>.age`: what one website keeps in the browser of
//! one project's boxes, so that it stays signed in.
//!
//! Each file is sealed with one key, which is where rv's other keys are: in
//! the Keychain or the keyring. The names of the files say which sites there
//! are, so that nobody has to open the Keychain to see that.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use age::pq::Identity;
use age::secrecy::ExposeSecret as _;
use rv_core::{Error, Paths, Result};
use rv_keys::store::{self, Store};
use rv_keys::{Value, index};
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use crate::Site;

/// What the key is called in the store.
const KEY: &str = "browser-sign-ins";

type Opens = Arc<dyn Fn() -> Result<Box<dyn Store>> + Send + Sync>;

/// The website sign-ins of one project.
#[derive(Clone)]
pub struct Logins {
    folder: PathBuf,
    opens: Opens,
    /// Asked for once: a Mac may show a window for it.
    key: Arc<Mutex<Option<Identity>>>,
}

/// What is sealed. The site is in it too, so that a file under another
/// site's name is nothing.
#[derive(Serialize, Deserialize)]
struct Sealed {
    site: String,
    login: serde_json::Value,
}

impl Logins {
    /// Those of a project, by its folder.
    #[must_use]
    pub fn of(project: &Path, paths: &Paths) -> Self {
        let keys = paths.keys();
        Self::with_store(project, paths, Arc::new(move || store::open_quietly(&keys)))
    }

    fn with_store(project: &Path, paths: &Paths, opens: Opens) -> Self {
        let hash = Sha256::digest(project.as_os_str().as_encoded_bytes());
        let id: String = hash.iter().take(16).map(|byte| format!("{byte:02x}")).collect();
        Self { folder: paths.browser().join(id), opens, key: Arc::default() }
    }

    /// The websites that are signed in, by name.
    #[must_use]
    pub fn sites(&self) -> Vec<Site> {
        let entries = std::fs::read_dir(&self.folder).into_iter().flatten().flatten();
        let names = entries.filter_map(|entry| entry.file_name().into_string().ok());
        let mut sites: Vec<Site> = names
            .filter_map(|name| {
                let name = name.strip_suffix(".age")?;
                Site::parse(name).filter(|site| site.name() == name)
            })
            .collect();
        sites.sort();
        sites
    }

    /// Every sign-in, by site. One that cannot be read signs nobody in.
    ///
    /// # Errors
    ///
    /// When there are some and their key is not to be had.
    pub(crate) fn all(&self) -> Result<serde_json::Map<String, serde_json::Value>> {
        let sites = self.sites();
        if sites.is_empty() {
            return Ok(serde_json::Map::new());
        }
        let key = self.key(false)?;
        let logins = sites.into_iter().filter_map(|site| {
            let sealed = std::fs::read(self.file(&site)).ok()?;
            let open = age::decrypt(&key, &sealed).ok()?;
            let Sealed { site: name, login } = serde_json::from_slice(&open).ok()?;
            (name == site.name()).then_some((name, login))
        });
        Ok(logins.collect())
    }

    /// Keeps a sign-in. When it is not new, only over the one that is there:
    /// the person may have forgotten the site in another box meanwhile.
    ///
    /// # Errors
    ///
    /// When there is no place for its key, or it cannot be written.
    pub(crate) fn keep(&self, site: &Site, login: serde_json::Value, is_new: bool) -> Result<()> {
        let file = self.file(site);
        if !is_new && !file.exists() {
            return Ok(());
        }
        let key = self.key(is_new)?;
        let failed = |why: String| Error::NotHere(format!("rv could not seal the sign-in: {why}."));
        let sealed = Sealed { site: site.name().to_owned(), login };
        let open = serde_json::to_vec(&sealed).map_err(|why| failed(why.to_string()))?;
        let sealed =
            age::encrypt(&key.to_public(), &open).map_err(|why| failed(why.to_string()))?;
        index::replace(&file, &sealed)
    }

    /// Deletes a sign-in. One that is not there is fine.
    ///
    /// # Errors
    ///
    /// When its file cannot be deleted.
    pub fn forget(&self, site: &Site) -> Result<()> {
        gone(std::fs::remove_file(self.file(site)), &self.file(site))
    }

    /// How many sign-ins there are, of all projects.
    #[must_use]
    pub fn count(paths: &Paths) -> usize {
        let within = |folder: &Path| std::fs::read_dir(folder).into_iter().flatten().flatten();
        let projects = within(&paths.browser());
        let files = projects.flat_map(|project| within(&project.path()));
        files.filter(|file| file.path().extension().is_some_and(|kind| kind == "age")).count()
    }

    /// Deletes all sign-ins of all projects, and their key.
    ///
    /// # Errors
    ///
    /// When they cannot be deleted.
    pub fn forget_all(paths: &Paths) -> Result<()> {
        let folder = paths.browser();
        if !folder.exists() {
            return Ok(());
        }
        gone(std::fs::remove_dir_all(&folder), &folder)?;
        // Without the files it opens nothing.
        let _ = store::open_quietly(&paths.keys()).and_then(|store| store.forget(KEY));
        Ok(())
    }

    fn file(&self, site: &Site) -> PathBuf {
        self.folder.join(format!("{site}.age"))
    }

    /// The key, from the store. The first sign-in of all makes it.
    fn key(&self, may_make: bool) -> Result<Identity> {
        let mut held = self.key.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(key) = &*held {
            return Ok(key.clone());
        }
        let store = (self.opens)()?;
        let key = match store.get(KEY)? {
            Some(kept) => kept.expose().parse().map_err(|_| {
                Error::NotHere(format!("{} holds something else than rv's key.", store.called()))
            })?,
            None if may_make => {
                let key = Identity::generate();
                store.put(KEY, &Value::new(key.to_string().expose_secret().to_owned()))?;
                key
            }
            None => {
                return Err(Error::NotHere(format!(
                    "{} has lost the key to your website sign-ins.",
                    store.called()
                )));
            }
        };
        *held = Some(key.clone());
        Ok(key)
    }
}

impl std::fmt::Debug for Logins {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Logins").field("folder", &self.folder).finish_non_exhaustive()
    }
}

fn gone(done: std::io::Result<()>, what: &Path) -> Result<()> {
    match done {
        Err(why) if why.kind() != ErrorKind::NotFound => Err(Error::file("Deleting", what)(why)),
        _ => Ok(()),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::collections::HashMap;
    use std::os::unix::fs::PermissionsExt as _;

    use serde_json::json;

    use super::*;

    #[derive(Clone, Default)]
    struct Memory(Arc<Mutex<HashMap<String, Value>>>);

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

    /// Two boxes of one project: each has its own [`Logins`].
    pub(crate) fn two(home: &Path) -> [Logins; 2] {
        let (paths, store) = (Paths::at(home.join(".rv2"), home), Memory::default());
        let one = || {
            let store = store.clone();
            let opens: Opens = Arc::new(move || Ok(Box::new(store.clone())));
            Logins::with_store(Path::new("/work/shop"), &paths, opens)
        };
        [one(), one()]
    }

    /// A computer without a keyring.
    pub(crate) fn nowhere(home: &Path) -> Logins {
        let opens: Opens = Arc::new(|| Err(Error::NotHere("This computer has no keyring.".into())));
        Logins::with_store(Path::new("/work/shop"), &Paths::at(home.join(".rv2"), home), opens)
    }

    #[test]
    fn a_sign_in_is_sealed_and_comes_back() {
        let home = tempfile::tempdir().unwrap();
        let [one, two] = two(home.path());
        let site = Site::parse("staging.shop.com").unwrap();
        assert!(one.all().unwrap().is_empty());
        one.keep(&site, json!({"cookies": ["SECRET"]}), true).unwrap();
        assert_eq!(two.sites(), std::slice::from_ref(&site));
        assert_eq!(two.all().unwrap()["staging.shop.com"]["cookies"][0], "SECRET");
        let file = one.file(&site);
        assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(!String::from_utf8_lossy(&std::fs::read(&file).unwrap()).contains("SECRET"));

        // Under another site's name it is nothing.
        std::fs::copy(&file, one.folder.join("evil.example.age")).unwrap();
        assert_eq!(two.all().unwrap().len(), 1);

        let paths = Paths::at(home.path().join(".rv2"), home.path());
        assert_eq!(Logins::count(&paths), 2);
        std::fs::remove_dir_all(paths.browser()).unwrap();
        assert_eq!(Logins::count(&paths), 0);
        Logins::forget_all(&paths).unwrap();
    }

    /// Two boxes of one project run. In one, the person signs out of a site.
    #[test]
    fn a_renewed_sign_in_does_not_bring_a_forgotten_one_back() {
        let home = tempfile::tempdir().unwrap();
        let [one, two] = two(home.path());
        let site = Site::parse("shop.com").unwrap();
        one.keep(&site, json!(1), true).unwrap();
        two.keep(&site, json!(2), false).unwrap();
        assert_eq!(one.all().unwrap()["shop.com"], 2);
        one.forget(&site).unwrap();
        one.forget(&site).unwrap();
        two.keep(&site, json!(3), false).unwrap();
        assert!(one.sites().is_empty());
    }

    #[test]
    fn without_a_keyring_nothing_is_kept() {
        let home = tempfile::tempdir().unwrap();
        let logins = nowhere(home.path());
        let site = Site::parse("shop.com").unwrap();
        assert!(logins.keep(&site, json!(1), true).is_err());
        assert!(logins.sites().is_empty() && logins.all().unwrap().is_empty());
    }

    #[test]
    fn projects_do_not_share() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        let of = |project: &str| Logins::of(Path::new(project), &paths).folder;
        assert_ne!(of("/work/shop"), of("/work/shop2"));
        assert_eq!(of("/work/shop"), of("/work/shop"));
    }
}
