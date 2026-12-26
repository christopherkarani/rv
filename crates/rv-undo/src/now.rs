//! What of a copy that was made in case is gone by now.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::OsString;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use crate::contents::{Is, Item};
use crate::{KeptFile, Kind, Only};

/// Looks at each folder once. A project has many files in few folders.
#[derive(Debug, Default)]
pub(crate) struct Now {
    /// The names in a folder, and `None` for one that is gone.
    folders: HashMap<PathBuf, Option<HashSet<OsString>>>,
}

/// What is gone of a folder, by the outermost thing that is.
struct Gone {
    kind: Kind,
    entries: u64,
    folders: u64,
    only: Option<Only>,
}

impl Now {
    /// The entries of a copy, with what is gone now in place of what was kept
    /// in case.
    pub(crate) fn files(mut self, kept: &[KeptFile], items: &[Item]) -> Vec<KeptFile> {
        let mut gone: BTreeMap<PathBuf, Gone> = BTreeMap::new();
        for item in items {
            let Some(file) = kept.get(item.of) else { continue };
            // A folder that is there and that nobody could open counts as full.
            if file.only.is_none() || file.entries == 0 {
                continue;
            }
            if file.only == Some(Only::Whole) && !self.is_gone(&file.was_at) {
                continue;
            }
            let path = below(&file.was_at, &item.at);
            let holds_something = matches!(item.is, Is::File { kept: Some(_), .. });
            if !self.is_gone(&path) && !(holds_something && is_empty(&path)) {
                continue;
            }
            let top = path
                .ancestors()
                .take_while(|folder| folder.starts_with(&file.was_at) && self.is_gone(folder))
                .last()
                .unwrap_or(&path)
                .to_owned();
            let is_top = top == path;
            let is_folder = matches!(item.is, Is::Folder { .. });
            let one = gone.entry(top).or_insert(Gone {
                kind: Kind::Folder,
                entries: 0,
                folders: 0,
                only: file.only,
            });
            one.entries += 1;
            one.folders += u64::from(is_folder);
            if is_top && !is_folder {
                one.kind = if matches!(item.is, Is::Link { .. }) { Kind::Link } else { Kind::File };
            }
        }
        let own = kept.iter().filter(|file| file.only.is_none()).cloned();
        let gone = gone.into_iter().map(|(was_at, gone)| KeptFile {
            was_at,
            kind: gone.kind,
            entries: gone.entries,
            folders: gone.folders,
            new: 0,
            of_git: None,
            only: gone.only,
        });
        own.chain(gone).collect()
    }

    /// Whether nothing stands at a path. A folder that rv may not read counts
    /// as holding everything.
    pub(crate) fn is_gone(&mut self, path: &Path) -> bool {
        let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else { return false };
        if !self.folders.contains_key(folder) {
            let names = match folder.read_dir() {
                Ok(entries) => Some(entries.flatten().map(|entry| entry.file_name()).collect()),
                Err(e) if e.kind() == ErrorKind::NotFound => None,
                Err(_) => return false,
            };
            self.folders.insert(folder.to_owned(), names);
        }
        match self.folders.get(folder) {
            Some(Some(names)) => {
                // `README.md` and `readme.md` are one file on most Macs.
                !names.contains(name) && path.symlink_metadata().is_err()
            }
            Some(None) => true,
            None => false,
        }
    }
}

/// Whether a file is still there and nothing is in it any more.
pub(crate) fn is_empty(path: &Path) -> bool {
    path.symlink_metadata().is_ok_and(|meta| meta.is_file() && meta.len() == 0)
}

fn below(top: &Path, at: &Path) -> PathBuf {
    if at.as_os_str().is_empty() { top.to_owned() } else { top.join(at) }
}
