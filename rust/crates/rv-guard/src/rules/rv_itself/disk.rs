//! What the disk says about a name.
//!
//! A script names the same few folders on every line, so each answer is kept.
//! Every judgement runs in a thread of its own (`watch`), and the answers go
//! with it: none is older than the question.

use std::cell::RefCell;
use std::collections::HashMap;
use std::fs::Metadata;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use crate::places;

/// Which file it is, by whatever name, and whether it is a folder.
pub(super) type Id = (u64, u64, bool);

/// A name split at `/`, as typed, and once more with links followed when that
/// is another one.
pub(super) type Names = Rc<[Vec<String>]>;

#[derive(Default)]
struct Known {
    folders: HashMap<PathBuf, Names>,
    files: HashMap<PathBuf, (Names, Option<Id>)>,
    ids: HashMap<PathBuf, Option<Id>>,
}

thread_local!(static KNOWN: RefCell<Known> = RefCell::default());

/// The names of a folder.
pub(super) fn folder(place: &Path) -> Names {
    if let Some(names) = KNOWN.with_borrow(|known| known.folders.get(place).cloned()) {
        return names;
    }
    let names = distinct(split(place), split(&places::real(place)));
    KNOWN.with_borrow_mut(|known| known.folders.insert(place.to_owned(), Rc::clone(&names)));
    names
}

/// The names of a file, and which one it is when it is there.
pub(super) fn file(place: &Path) -> (Names, Option<Id>) {
    if let Some(known) = KNOWN.with_borrow(|known| known.files.get(place).cloned()) {
        return known;
    }
    let file = look_up(place);
    KNOWN.with_borrow_mut(|known| known.files.insert(place.to_owned(), file.clone()));
    file
}

/// The same for a file that goes. When it is a link, only the link goes, and
/// what it leads to stays.
pub(super) fn itself(place: &Path) -> (Names, Option<Id>) {
    let is_link = std::fs::symlink_metadata(place).is_ok_and(|there| there.is_symlink());
    if is_link { (in_its_folder(place), None) } else { file(place) }
}

fn look_up(place: &Path) -> (Names, Option<Id>) {
    let there = std::fs::symlink_metadata(place);
    if there.as_ref().is_ok_and(Metadata::is_symlink) {
        let names = distinct(split(place), split(&places::real(place)));
        return (names, std::fs::metadata(place).ok().map(|there| id_of(&there)));
    }
    (in_its_folder(place), there.ok().map(|there| id_of(&there)))
}

fn in_its_folder(place: &Path) -> Names {
    match (place.parent(), split(place).last()) {
        (Some(parent), Some(name)) => {
            let inside = |folder: &Vec<String>| {
                let mut parts = folder.clone();
                parts.push(name.clone());
                parts
            };
            folder(parent).iter().map(inside).collect()
        }
        _ => folder(place),
    }
}

/// Which file a place is.
pub(super) fn id(place: PathBuf) -> Option<Id> {
    if let Some(id) = KNOWN.with_borrow(|known| known.ids.get(&place).copied()) {
        return id;
    }
    let id = std::fs::metadata(&place).ok().map(|there| id_of(&there));
    KNOWN.with_borrow_mut(|known| known.ids.insert(place, id));
    id
}

fn id_of(there: &Metadata) -> Id {
    (there.dev(), there.ino(), there.is_dir())
}

fn distinct(typed: Vec<String>, real: Vec<String>) -> Names {
    if typed == real { [typed].into() } else { [typed, real].into() }
}

/// The parts of a path, in lower case, because a Mac's disk does not tell
/// them apart.
pub(super) fn split(path: &Path) -> Vec<String> {
    path.components()
        .filter_map(|part| match part {
            std::path::Component::Normal(name) => Some(name.to_string_lossy().to_lowercase()),
            _ => None,
        })
        .collect()
}
