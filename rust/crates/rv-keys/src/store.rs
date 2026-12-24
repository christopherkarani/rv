//! Where real values are kept.
//!
//! On a Mac: the login Keychain. On Linux with a desktop: the Secret Service
//! (GNOME Keyring, KWallet). On Linux without one: a file encrypted with a
//! password the person types. `keys/index.json` holds the names and sites;
//! it never holds a value.

use std::path::Path;
use std::sync::Arc;

use keyring_core::CredentialStore;
use rv_core::{Error, Result};

use crate::{Key, Value};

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
        Error::NotHere(format!("{} refused: {why}", self.called()))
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
    match System::open() {
        Ok(store) => Ok(Box::new(store)),
        Err(_) => sealed_file(folder),
    }
}

/// `values.age`: every value in one file, sealed with a password the person
/// types once per `rv run`. Opening it takes about a second on purpose.
fn sealed_file(_folder: &Path) -> Result<Box<dyn Store>> {
    todo!("lane C: age::Encryptor::with_user_passphrase over a JSON map")
}

/// The keys rv knows about, from `keys/index.json`. No values.
///
/// # Errors
///
/// When the file is damaged.
pub fn known(_folder: &Path) -> Result<Vec<Key>> {
    todo!("lane C")
}

/// Keeps a value and writes the key's name and sites to the index, in that
/// order, so the index never names a value that is not there.
///
/// # Errors
///
/// When the store or the index cannot be written.
pub fn add(_folder: &Path, _store: &dyn Store, _key: &Key, _value: &Value) -> Result<()> {
    todo!("lane C")
}

#[cfg(test)]
mod tests {
    use super::*;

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
    }
}
