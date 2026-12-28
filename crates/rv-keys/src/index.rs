//! `keys/index.json`: which keys rv keeps, where each may go, and in which
//! folders programs may use it. Never a value.
//!
//! A key works in the project it was added in, and nowhere else until a person
//! adds it there too. That is the whole rule for which keys a run gets. Two
//! projects can have different keys under one name.

use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Error, Result};
use serde::{Deserialize, Serialize};

use crate::{Key, Value};

/// A key rv keeps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Kept {
    /// Its name and sites.
    #[serde(flatten)]
    pub key: Key,
    /// Programs started in one of these folders, or below one, may use it.
    #[serde(default)]
    pub folders: Vec<PathBuf>,
    /// Since when rv has this value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub since: Option<Timestamp>,
    /// What tells it from the person's other keys.
    #[serde(flatten)]
    pub looks: Looks,
}

/// What a person sees of a key, as the pages of most services show it too.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Looks {
    /// Its last four letters. None when the key is so short that they say
    /// much about it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ending: Option<String>,
    /// It only moves play money: `sk_test_`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_test: bool,
}

impl Looks {
    /// How a value looks.
    #[must_use]
    pub fn of(value: &Value) -> Self {
        const SHOWN: usize = 4;
        let letters: Vec<char> = value.expose().chars().collect();
        let end = letters.len().checked_sub(SHOWN).filter(|hidden| *hidden >= 3 * SHOWN);
        let ending = end.and_then(|at| letters.get(at..)).map(|end| end.iter().collect());
        let is_test =
            ["sk_test_", "rk_test_"].iter().any(|start| value.expose().starts_with(start));
        Self { ending, is_test }
    }
}

impl Kept {
    /// Whether programs in the folder `start` may use the key.
    #[must_use]
    pub fn works_in(&self, start: &Path) -> bool {
        self.nearest(start, &project(start)).is_some()
    }

    /// How deep the folder is that gives it to the folder `start`.
    fn nearest(&self, start: &Path, project: &Path) -> Option<usize> {
        // A second worktree of a repository is the same project elsewhere.
        let folders = self.folders.iter();
        let holds = |folder: &&PathBuf| start.starts_with(folder) || project.starts_with(folder);
        folders.filter(holds).map(|folder| folder.components().count()).max()
    }
}

/// The keys that programs in the folder `start` may use: one for each name.
/// When a project has a key of its own, that one, and not the one for every
/// folder.
#[must_use]
pub fn serving(all: Vec<Kept>, start: &Path) -> Vec<Kept> {
    let project = project(start);
    let mut found: Vec<(usize, Kept)> = Vec::new();
    for kept in all {
        let Some(near) = kept.nearest(start, &project) else { continue };
        match found.iter_mut().find(|(_, other)| other.key.name == kept.key.name) {
            Some(other) if other.0 < near => *other = (near, kept),
            Some(_) => {}
            None => found.push((near, kept)),
        }
    }
    found.into_iter().map(|(_, kept)| kept).collect()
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
    kept.sort_by(|a, b| (&a.key.name, &a.key.which).cmp(&(&b.key.name, &b.key.which)));
    Ok(kept)
}

/// Lets programs in one more project use a key. `filed` is [`Key::filed`].
///
/// # Errors
///
/// When rv has no such key, or the index cannot be written.
pub fn allow(folder: &Path, filed: &str, project: &Path) -> Result<()> {
    let mut all = load(folder)?;
    let Some(kept) = all.iter_mut().find(|kept| kept.key.filed() == filed) else {
        return Err(unknown(filed));
    };
    if !kept.folders.iter().any(|known| known == project) {
        kept.folders.push(project.to_path_buf());
        kept.folders.sort();
    }
    save(folder, &all)
}

/// Takes a key away from one project. It stays for the others.
///
/// # Errors
///
/// When rv has no such key, or the index cannot be written.
pub fn disallow(folder: &Path, filed: &str, project: &Path) -> Result<()> {
    let mut all = load(folder)?;
    let Some(kept) = all.iter_mut().find(|kept| kept.key.filed() == filed) else {
        return Err(unknown(filed));
    };
    kept.folders.retain(|known| known != project);
    save(folder, &all)
}

/// There is no key by that name.
pub(crate) fn unknown(filed: &str) -> Error {
    let name = filed.split('@').next().unwrap_or(filed);
    Error::NotFound { what: format!("rv keeps no key called {name}."), try_this: Some("rv keys") }
}

/// Writes the key's name and sites, and that it has a new value, keeping the
/// folders it already had.
pub(crate) fn put(folder: &Path, key: &Key, looks: Looks) -> Result<()> {
    let mut all = load(folder)?;
    let at = all.iter().position(|kept| kept.key.filed() == key.filed());
    let folders = at.map(|at| all.swap_remove(at).folders).unwrap_or_default();
    all.push(Kept { key: key.clone(), folders, since: Some(Timestamp::now()), looks });
    save(folder, &all)
}

pub(crate) fn remove(folder: &Path, filed: &str) -> Result<()> {
    let mut all = load(folder)?;
    all.retain(|kept| kept.key.filed() != filed);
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
        Key::new(name, vec![Site::new("api.key.test")], KeyKind::Sent)
    }

    fn put(folder: &Path, key: &Key) -> Result<()> {
        super::put(folder, key, Looks::default())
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
        disallow(&keys, "A_KEY", Path::new("/work/shop")).unwrap();
        assert!(load(&keys).unwrap()[0].folders.is_empty());
        remove(&keys, "A_KEY").unwrap();
        assert!(load(&keys).unwrap().is_empty());
    }

    #[test]
    fn a_project_can_have_a_key_of_its_own() {
        let home = tempfile::tempdir().unwrap();
        let keys = home.path().join("keys");
        let own = Key { which: Some("blog".to_owned()), ..key("A_KEY") };
        put(&keys, &key("A_KEY")).unwrap();
        put(&keys, &own).unwrap();
        // The first is for every folder below /work.
        allow(&keys, "A_KEY", Path::new("/work")).unwrap();
        allow(&keys, "A_KEY@blog", Path::new("/work/blog")).unwrap();
        let which = |start: &str| {
            let all = serving(load(&keys).unwrap(), Path::new(start));
            all.into_iter().map(|kept| kept.key.which).collect::<Vec<_>>()
        };
        assert_eq!(which("/work/shop"), [None]);
        assert_eq!(which("/work/blog/api"), [Some("blog".to_owned())]);
        assert!(which("/").is_empty());
        remove(&keys, "A_KEY@blog").unwrap();
        assert_eq!(which("/work/blog"), [None]);
    }

    #[test]
    fn a_key_is_told_by_its_end() {
        let looks = |value: &str| Looks::of(&Value::new(value.to_owned()));
        let shown = looks(concat!("sk_test_", "51H8abcdefGHmnop"));
        assert_eq!((shown.ending.as_deref(), shown.is_test), (Some("mnop"), true));
        assert_eq!(looks("short-key-1234"), Looks::default());
        // A list from before had none of this.
        let old = r#"{"name":"A","sites":[],"folders":["/work"]}"#;
        let old: Kept = serde_json::from_str(old).unwrap();
        assert_eq!((old.since, old.looks, old.key.which), (None, Looks::default(), None));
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
        let kept =
            Kept { key: key("A_KEY"), folders: vec![shop], since: None, looks: Looks::default() };
        assert!(kept.works_in(&tree.join("src")) && !kept.works_in(&loose));
    }
}
