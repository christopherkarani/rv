//! Files that several rv processes read while one writes.

use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rustix::fs::{FlockOperation, flock};
use rv_core::{Error, Result};
use serde::Serialize;
use serde::de::DeserializeOwned;

/// What is in a file, or `None` when there is no such file.
pub(crate) fn read<T: DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(Error::file("Reading", path)(e)),
    };
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|e| Error::Damaged { path: path.to_owned(), why: e.to_string() })
}

/// Writes a file only its owner can read, next to itself first, so that a
/// reader sees the old one or the new one.
pub(crate) fn write<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let folder = path.parent().unwrap_or(Path::new("."));
    make(folder)?;
    let mut text = serde_json::to_vec_pretty(value)
        .map_err(|e| Error::Damaged { path: path.to_owned(), why: e.to_string() })?;
    text.push(b'\n');
    let new = path.with_extension(format!("{}.new", rv_core::new_id(jiff::Timestamp::now())));
    let write = || {
        let mut options = std::fs::OpenOptions::new();
        let mut file = options.write(true).create_new(true).mode(0o600).open(&new)?;
        file.write_all(&text)?;
        std::fs::rename(&new, path)
    };
    write().map_err(|e| {
        let _ = std::fs::remove_file(&new);
        Error::file("Writing", path)(e)
    })
}

/// Deletes a file. One that is not there is fine.
pub(crate) fn delete(path: &Path) -> Result<()> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(Error::file("Deleting", path)(e)),
        _ => Ok(()),
    }
}

/// A new file's place in a folder. One process can want several in the same
/// moment, and an id holds only the moment and the process.
pub(crate) fn fresh(folder: &Path) -> PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let id = rv_core::new_id(jiff::Timestamp::now());
    folder.join(format!("{id}-{}.json", NEXT.fetch_add(1, Ordering::Relaxed)))
}

pub(crate) fn make(folder: &Path) -> Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true).mode(0o700).create(folder).map_err(Error::file("Making", folder))
}

/// Waits until no other rv holds this lock, and holds it until dropped.
pub(crate) fn lock(path: &Path) -> Result<std::fs::File> {
    make(path.parent().unwrap_or(Path::new(".")))?;
    let open = || {
        let mut options = std::fs::OpenOptions::new();
        let file = options.write(true).create(true).truncate(false).mode(0o600).open(path)?;
        flock(&file, FlockOperation::LockExclusive)?;
        Ok(file)
    };
    open().map_err(Error::file("Locking", path))
}
