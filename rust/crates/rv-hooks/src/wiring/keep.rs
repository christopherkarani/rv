//! Reads and writes files that are not rv's.
//!
//! `wired.json` in rv's folder holds, for every file `rv setup` changed, what
//! was in it before and what rv made of it. While a file is as rv left it,
//! taking rv out puts the old bytes back. When somebody has changed it since,
//! only rv's own piece is cut out.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{ErrorKind, Write as _};
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use rv_core::{Error, Paths, Result};
use serde::{Deserialize, Serialize};

/// What `rv setup` changed.
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub(super) struct Kept {
    files: BTreeMap<PathBuf, Change>,
    /// Folders rv made on the way to a file.
    folders: BTreeSet<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Change {
    /// `None` when there was no file.
    before: Option<String>,
    after: String,
}

impl Kept {
    fn at(paths: &Paths) -> PathBuf {
        paths.root().join("wired.json")
    }

    /// A lost or damaged record is an empty one: taking rv out then goes by
    /// what is in the files.
    pub(super) fn load(paths: &Paths) -> Self {
        let bytes = fs::read(Self::at(paths)).unwrap_or_default();
        serde_json::from_slice(&bytes).unwrap_or_default()
    }

    pub(super) fn save(&self, paths: &Paths) -> Result<()> {
        let at = Self::at(paths);
        let damaged =
            |e: serde_json::Error| Error::Damaged { path: at.clone(), why: e.to_string() };
        let text = serde_json::to_string_pretty(self).map_err(damaged)?;
        make_folder(paths.root())?;
        put(&at, &text, 0o600)
    }

    /// What was in a file before rv, if rv ever changed it.
    pub(super) fn before(&self, file: &Path) -> Option<Option<&str>> {
        self.files.get(file).map(|change| change.before.as_deref())
    }

    /// What was in a file before rv, while the file is as rv left it.
    pub(super) fn untouched(&self, file: &Path, now: &str) -> Option<Option<&str>> {
        let change = self.files.get(file).filter(|change| change.after == now)?;
        Some(change.before.as_deref())
    }

    /// Writes a file for `rv setup`, and remembers what is in it without rv.
    pub(super) fn write(
        &mut self,
        file: &Path,
        now: Option<&str>,
        without: Option<&str>,
        after: &str,
    ) -> Result<()> {
        if let Some(folder) = file.parent() {
            self.folders.extend(make_folder(folder)?);
        }
        is_still(file, now)?;
        let change = Change { before: without.map(str::to_owned), after: after.to_owned() };
        self.files.insert(file.to_owned(), change);
        put(file, after, 0o644)
    }

    /// Writes a file for `rv uninstall`, or takes it away.
    pub(super) fn put_back(&mut self, file: &Path, text: Option<&str>) -> Result<()> {
        match text {
            Some(text) => put(file, text, 0o644)?,
            None => match fs::remove_file(file) {
                Err(e) if e.kind() != ErrorKind::NotFound => {
                    return Err(Error::file("Deleting", file)(e));
                }
                _ => {}
            },
        }
        self.files.remove(file);
        // A folder that holds something else stays.
        for folder in file.ancestors().skip(1) {
            if !self.folders.contains(folder) {
                break;
            }
            if fs::remove_dir(folder).is_ok() {
                self.folders.remove(folder);
            }
        }
        Ok(())
    }
}

/// The text of a file, or `None` when there is none.
pub(super) fn read(file: &Path) -> Result<Option<String>> {
    match fs::read(file) {
        Ok(bytes) => String::from_utf8(bytes).map(Some).map_err(|_| Error::Damaged {
            path: file.to_owned(),
            why: "it is not text".to_owned(),
        }),
        // A link to nowhere is not the same as no file.
        Err(e) if e.kind() == ErrorKind::NotFound && fs::symlink_metadata(file).is_err() => {
            Ok(None)
        }
        Err(e) => Err(Error::file("Reading", file)(e)),
    }
}

/// Writes a file that `rv uninstall` need not put back: one inside a box.
pub(super) fn write(file: &Path, text: &str) -> Result<()> {
    if let Some(folder) = file.parent() {
        make_folder(folder)?;
    }
    put(file, text, 0o600)
}

/// Writes a file in which rv takes back only its own piece, or takes the file
/// away.
pub(super) fn change(file: &Path, now: Option<&str>, text: Option<&str>) -> Result<()> {
    is_still(file, now)?;
    match (text, file.parent()) {
        (Some(text), folder) => {
            folder.map(make_folder).transpose()?;
            put(file, text, 0o600)
        }
        (None, _) => match fs::remove_file(file) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(Error::file("Deleting", file)(e)),
            _ => Ok(()),
        },
    }
}

/// The app may have written a file since rv read it.
fn is_still(file: &Path, now: Option<&str>) -> Result<()> {
    if read(file)?.as_deref() == now {
        return Ok(());
    }
    let file = file.display();
    Err(Error::NotHere(format!("{file} changed while rv was at work. Run it again.")))
}

/// Makes a folder and says which ones were missing.
fn make_folder(folder: &Path) -> Result<Vec<PathBuf>> {
    let missing: Vec<PathBuf> =
        folder.ancestors().take_while(|at| !at.exists()).map(Path::to_owned).collect();
    fs::create_dir_all(folder).map_err(Error::file("Making", folder))?;
    Ok(missing)
}

/// Writes next to the file and renames, so that a reader sees the old text or
/// the new one. A link stays a link, and the file keeps its mode.
fn put(file: &Path, text: &str, mode: u32) -> Result<()> {
    let real = match fs::canonicalize(file) {
        Ok(real) => real,
        Err(e) if e.kind() == ErrorKind::NotFound => file.to_owned(),
        Err(e) => return Err(Error::file("Writing", file)(e)),
    };
    let failed = |doing| Error::file(doing, file);
    let mode = match fs::metadata(&real) {
        Ok(there) => there.permissions().mode() & 0o7777,
        Err(_) => mode,
    };
    if mode & 0o200 == 0 {
        // Renaming would get around it, and somebody made it read-only.
        return Err(Error::NotHere(format!("{} is read-only.", file.display())));
    }
    let name = real.file_name().unwrap_or_default().to_string_lossy();
    let beside = real.with_file_name(format!(".{name}.rv-{}", std::process::id()));
    let _ = fs::remove_file(&beside);
    let written = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(&beside)
        .and_then(|mut new| {
            new.write_all(text.as_bytes())?;
            new.set_permissions(fs::Permissions::from_mode(mode))?;
            new.sync_all()
        })
        .and_then(|()| fs::rename(&beside, &real));
    written.map_err(|e| {
        let _ = fs::remove_file(&beside);
        failed("Writing")(e)
    })
}
