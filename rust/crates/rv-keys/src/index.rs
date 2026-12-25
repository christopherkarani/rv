//! `keys/index.json`: which keys rv keeps, where each may go, and in which
//! folders programs may use it. Never a value.
//!
//! A key works in the project it was added in, and nowhere else until a person
//! adds it there too. That is the whole rule for which keys a run gets.

use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use rv_core::{Error, Result};
use serde::{Deserialize, Serialize};

use crate::Key;

/// A key rv keeps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Kept {
    /// Its name and sites.
    #[serde(flatten)]
    pub key: Key,
    /// Programs started in one of these folders, or below one, may use it.
    #[serde(default)]
    pub folders: Vec<PathBuf>,
}

impl Kept {
    /// Whether programs in the folder `start` may use the key.
    #[must_use]
    pub fn works_in(&self, start: &Path) -> bool {
        // A second worktree of a repository is the same project elsewhere.
        let project = project(start);
        self.folders.iter().any(|folder| start.starts_with(folder) || project.starts_with(folder))
    }
}

/// Every key rv keeps, by name.
///
/// # Errors
///
/// When the file is damaged or cannot be read. No file is no keys.
pub fn load(folder: &Path) -> Result<Vec<Kept>> {
    let path = folder.join("index.json");
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(Error::file("Reading", &path)(e)),
    };
    let mut kept: Vec<Kept> = serde_json::from_slice(&bytes)
        .map_err(|e| Error::Damaged { path: path.clone(), why: e.to_string() })?;
    kept.sort_by(|a, b| a.key.name.cmp(&b.key.name));
    Ok(kept)
}

/// Lets programs in one more project use a key.
///
/// # Errors
///
/// When rv has no such key, or the index cannot be written.
pub fn allow(folder: &Path, name: &str, project: &Path) -> Result<()> {
    let mut all = load(folder)?;
    let Some(kept) = all.iter_mut().find(|kept| kept.key.name == name) else {
        return Err(unknown(name));
    };
    if !kept.folders.iter().any(|known| known == project) {
        kept.folders.push(project.to_path_buf());
        kept.folders.sort();
    }
    save(folder, &all)
}

/// There is no key by that name.
pub(crate) fn unknown(name: &str) -> Error {
    Error::NotFound { what: format!("rv keeps no key called {name}."), try_this: Some("rv keys") }
}

/// Writes the key's name and sites, keeping the folders it already had.
pub(crate) fn put(folder: &Path, key: &Key) -> Result<()> {
    let mut all = load(folder)?;
    match all.iter_mut().find(|kept| kept.key.name == key.name) {
        Some(kept) => kept.key = key.clone(),
        None => all.push(Kept { key: key.clone(), folders: Vec::new() }),
    }
    save(folder, &all)
}

pub(crate) fn remove(folder: &Path, name: &str) -> Result<()> {
    let mut all = load(folder)?;
    all.retain(|kept| kept.key.name != name);
    save(folder, &all)
}

fn save(folder: &Path, all: &[Kept]) -> Result<()> {
    let path = folder.join("index.json");
    let mut text = serde_json::to_vec_pretty(all)
        .map_err(|e| Error::Damaged { path: path.clone(), why: e.to_string() })?;
    text.push(b'\n');
    replace(&path, &text)
}

/// Writes a file only its owner can read, next to itself first, so that a
/// reader sees the old one or the new one.
///
/// # Errors
///
/// When it cannot be written.
pub fn replace(path: &Path, bytes: &[u8]) -> Result<()> {
    let folder = path.parent().unwrap_or(Path::new("."));
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(folder)
        .map_err(Error::file("Making", folder))?;
    let new = path.with_extension(format!("{}.new", std::process::id()));
    let write = || {
        let mut options = std::fs::OpenOptions::new();
        let mut file = options.write(true).create(true).truncate(true).mode(0o600).open(&new)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&new, path)
    };
    write().map_err(|e| {
        let _ = std::fs::remove_file(&new);
        Error::file("Writing", path)(e)
    })
}

/// The project a folder belongs to: the Git repository around it, also when
/// this is one of its other worktrees. Without Git, the folder itself.
#[must_use]
pub fn project(start: &Path) -> PathBuf {
    for folder in start.ancestors() {
        let git = folder.join(".git");
        if git.is_dir() {
            return folder.to_path_buf();
        }
        let Ok(text) = std::fs::read_to_string(&git) else { continue };
        let target = text.trim().strip_prefix("gitdir:").map(|t| folder.join(t.trim()));
        let repository = target.and_then(|target| repository_of(&target, &git));
        return repository.unwrap_or_else(|| folder.to_path_buf());
    }
    start.to_path_buf()
}

/// The repository of `<repository>/.git/worktrees/<name>`, if it knows this
/// worktree as well. Anybody can write a file that claims to belong to it.
fn repository_of(worktree: &Path, claims: &Path) -> Option<PathBuf> {
    let known = std::fs::read_to_string(worktree.join("gitdir")).ok()?;
    let known = worktree.join(known.trim()).canonicalize().ok()?;
    if known != claims.canonicalize().ok()? {
        return None;
    }
    let worktrees =
        worktree.parent().filter(|p| p.file_name().is_some_and(|n| n == "worktrees"))?;
    let git = worktrees.parent()?.canonicalize().ok()?;
    if git.file_name()? == ".git" { git.parent().map(Path::to_path_buf) } else { Some(git) }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;
    use crate::{KeyKind, Site};

    fn key(name: &str) -> Key {
        Key { name: name.into(), sites: vec![Site::new("api.key.test")], kind: KeyKind::Sent }
    }

    #[test]
    fn a_key_works_where_it_was_added() {
        let home = tempfile::tempdir().unwrap();
        let keys = home.path().join("keys");
        put(&keys, &key("A_KEY")).unwrap();
        allow(&keys, "A_KEY", Path::new("/work/shop")).unwrap();
        allow(&keys, "A_KEY", Path::new("/work/shop")).unwrap();
        // Replacing the value keeps the folders.
        put(&keys, &key("A_KEY")).unwrap();
        let kept = load(&keys).unwrap();
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].folders, [Path::new("/work/shop")]);
        assert!(kept[0].works_in(Path::new("/work/shop")));
        assert!(kept[0].works_in(Path::new("/work/shop/api")));
        assert!(!kept[0].works_in(Path::new("/work/shopping")));
        assert!(!kept[0].works_in(Path::new("/work")));
        assert!(allow(&keys, "ANOTHER", Path::new("/work")).is_err());
        remove(&keys, "A_KEY").unwrap();
        assert!(load(&keys).unwrap().is_empty());
    }

    #[test]
    fn the_index_is_private_and_damage_is_reported() {
        let home = tempfile::tempdir().unwrap();
        let keys = home.path().join("keys");
        assert!(load(&keys).unwrap().is_empty());
        put(&keys, &key("A_KEY")).unwrap();
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!((mode(&keys), mode(&keys.join("index.json"))), (0o700, 0o600));
        assert_eq!(std::fs::read_dir(&keys).unwrap().count(), 1);
        std::fs::write(keys.join("index.json"), b"{ not json").unwrap();
        assert!(load(&keys).is_err());
        assert!(put(&keys, &key("A_KEY")).is_err(), "a damaged index is not written over");
    }

    #[test]
    fn a_worktree_belongs_to_its_repository() {
        let home = tempfile::tempdir().unwrap();
        let home = home.path().canonicalize().unwrap();
        let (shop, tree) = (home.join("shop"), home.join("trees/fix"));
        std::fs::create_dir_all(shop.join(".git/worktrees/fix")).unwrap();
        std::fs::create_dir_all(shop.join("api")).unwrap();
        std::fs::create_dir_all(tree.join("src")).unwrap();
        let git = format!("gitdir: {}\n", shop.join(".git/worktrees/fix").display());
        std::fs::write(tree.join(".git"), &git).unwrap();
        // Nothing yet in the repository about it: a stranger's folder.
        assert_eq!(project(&tree.join("src")), tree);
        let back = format!("{}\n", tree.join(".git").display());
        std::fs::write(shop.join(".git/worktrees/fix/gitdir"), back).unwrap();
        assert_eq!(project(&shop.join("api")), shop);
        assert_eq!(project(&tree.join("src")), shop);
        let copy = home.join("copy");
        std::fs::create_dir(&copy).unwrap();
        std::fs::write(copy.join(".git"), &git).unwrap();
        assert_eq!(project(&copy), copy);
        let loose = home.join("loose");
        assert_eq!(project(&loose), loose);
        let kept = Kept { key: key("A_KEY"), folders: vec![shop] };
        assert!(kept.works_in(&tree.join("src")) && !kept.works_in(&loose));
    }
}
