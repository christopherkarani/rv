//! `keys/values.age`: every value in one file, sealed with a password, for a
//! Linux without a keyring. The format is age's, so its own tool opens it too.
//!
//! Opening it takes about a second on purpose: that is what makes guessing
//! the password slow.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use age::secrecy::SecretString;
use rv_core::{Error, Result};
use zeroize::Zeroizing;

use crate::store::Store;
use crate::{Value, ask, index};

/// How much work a guess takes: 2 to this power, age's own choice.
const WORK: u8 = 18;

/// The least a password may be.
const SHORTEST_PASSWORD: usize = 8;

type Values = BTreeMap<String, Zeroizing<String>>;

pub(crate) struct SealedFile {
    path: PathBuf,
    password: SecretString,
    work: u8,
    values: Mutex<Values>,
}

impl SealedFile {
    pub(crate) fn exists(folder: &Path) -> bool {
        Self::path(folder).exists()
    }

    fn path(folder: &Path) -> PathBuf {
        folder.join("values.age")
    }

    /// Asks the person for the password, once. The first time it is a new
    /// one, typed twice.
    pub(crate) fn open(folder: &Path) -> Result<Self> {
        if Self::exists(folder) {
            let password = ask::hidden("The password for your rv keys")?;
            return Self::with_password(folder, &password);
        }
        let first =
            ask::hidden("This computer has no keyring.\nChoose a password for your rv keys")?;
        if first.expose().chars().count() < SHORTEST_PASSWORD {
            return Err(Error::NotHere(format!(
                "That password is too short. Use {SHORTEST_PASSWORD} characters or more."
            )));
        }
        if first.expose() != ask::hidden("The same password again")?.expose() {
            return Err(Error::NotHere("Those two passwords differ. Nothing was kept.".into()));
        }
        Self::with_password(folder, &first)
    }

    pub(crate) fn with_password(folder: &Path, password: &Value) -> Result<Self> {
        Self::with(folder, password, WORK)
    }

    fn with(folder: &Path, password: &Value, work: u8) -> Result<Self> {
        let path = Self::path(folder);
        let password = SecretString::from(password.expose().to_owned());
        let values = match std::fs::read(&path) {
            Ok(sealed) => unseal(&path, &sealed, &password)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Values::new(),
            Err(e) => return Err(Error::file("Reading", &path)(e)),
        };
        Ok(Self { path, password, work, values: Mutex::new(values) })
    }

    fn change(&self, change: impl FnOnce(&mut Values)) -> Result<()> {
        let mut values = self.values.lock().unwrap_or_else(PoisonError::into_inner);
        let mut changed = values.clone();
        change(&mut changed);
        let plain: BTreeMap<&str, &str> =
            changed.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect();
        let failed =
            |why: String| Error::NotHere(format!("rv could not seal its key file: {why}."));
        let plain = Zeroizing::new(serde_json::to_vec(&plain).map_err(|e| failed(e.to_string()))?);
        let mut lock = age::scrypt::Recipient::new(self.password.clone());
        lock.set_work_factor(self.work);
        let sealed = age::encrypt(&lock, &plain).map_err(|e| failed(e.to_string()))?;
        index::replace(&self.path, &sealed)?;
        *values = changed;
        Ok(())
    }
}

fn unseal(path: &Path, sealed: &[u8], password: &SecretString) -> Result<Values> {
    let mut key = age::scrypt::Identity::new(password.clone());
    // A file made by somebody else must not keep rv busy for hours.
    key.set_max_work_factor(WORK + 2);
    let damaged = |why: String| Error::Damaged { path: path.to_path_buf(), why };
    let plain = match age::decrypt(&key, sealed) {
        Ok(plain) => Zeroizing::new(plain),
        Err(age::DecryptError::DecryptionFailed | age::DecryptError::NoMatchingKeys) => {
            return Err(Error::NotHere(
                "That is not the password. Your keys are untouched.".into(),
            ));
        }
        Err(why) => return Err(damaged(why.to_string())),
    };
    // The parser's own message would quote what it could not read.
    let values: BTreeMap<String, String> =
        serde_json::from_slice(&plain).map_err(|_| damaged("it does not hold rv's keys".into()))?;
    Ok(values.into_iter().map(|(name, value)| (name, Zeroizing::new(value))).collect())
}

impl Store for SealedFile {
    fn put(&self, name: &str, value: &Value) -> Result<()> {
        self.change(|all| {
            all.insert(name.to_owned(), Zeroizing::new(value.expose().to_owned()));
        })
    }

    fn get(&self, name: &str) -> Result<Option<Value>> {
        let values = self.values.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(values.get(name).map(|value| Value::new(value.to_string())))
    }

    fn forget(&self, name: &str) -> Result<()> {
        self.change(|all| {
            all.remove(name);
        })
    }

    fn called(&self) -> &'static str {
        "rv's sealed key file"
    }

    fn again(&self) -> Result<()> {
        let sealed = std::fs::read(&self.path).map_err(Error::file("Reading", &self.path))?;
        let values = unseal(&self.path, &sealed, &self.password)?;
        *self.values.lock().unwrap_or_else(PoisonError::into_inner) = values;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;

    /// Quick to open, for tests only.
    const LITTLE_WORK: u8 = 4;

    #[test]
    fn values_come_back_with_the_right_password_only() {
        let home = tempfile::tempdir().unwrap();
        let folder = home.path().join("keys");
        let password = Value::new("correct horse".into());
        let file = SealedFile::with(&folder, &password, LITTLE_WORK).unwrap();
        file.put("A_KEY", &Value::new("the real value".into())).unwrap();
        file.put("B_KEY", &Value::new("another".into())).unwrap();
        file.forget("B_KEY").unwrap();
        file.forget("never there").unwrap();

        let path = SealedFile::path(&folder);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        let sealed = std::fs::read(&path).unwrap();
        assert!(!String::from_utf8_lossy(&sealed).contains("real value"));

        let again = SealedFile::with(&folder, &password, LITTLE_WORK).unwrap();
        assert_eq!(again.get("A_KEY").unwrap().unwrap().expose(), "the real value");
        assert!(again.get("B_KEY").unwrap().is_none());

        // Another rv changes it meanwhile.
        file.put("A_KEY", &Value::new("the next value".into())).unwrap();
        assert_eq!(again.get("A_KEY").unwrap().unwrap().expose(), "the real value");
        again.again().unwrap();
        assert_eq!(again.get("A_KEY").unwrap().unwrap().expose(), "the next value");

        let wrong = SealedFile::with(&folder, &Value::new("wrong horse".into()), LITTLE_WORK);
        assert!(wrong.err().unwrap().to_string().contains("not the password"));
        std::fs::write(&path, b"age-encryption.org/v1 nonsense").unwrap();
        assert!(SealedFile::with(&folder, &password, LITTLE_WORK).is_err());
    }

    /// Slow on purpose. `cargo test --release -- --ignored --nocapture`.
    #[test]
    #[ignore = "measures how long opening takes"]
    fn opening_takes_about_a_second() {
        let home = tempfile::tempdir().unwrap();
        let password = Value::new("correct horse".into());
        let file = SealedFile::with(home.path(), &password, WORK).unwrap();
        file.put("A_KEY", &Value::new("the real value".into())).unwrap();
        let start = std::time::Instant::now();
        SealedFile::with(home.path(), &password, WORK).unwrap();
        println!("opened in {:?}", start.elapsed());
    }
}
