//! What on the disk is newer than a command, and would go with its undo.

use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};

use jiff::{SignedDuration, Timestamp};

use crate::contents::{FILES, Is, Kept};
use crate::{Copy, Keeper, contents, files};

/// How long a command has to do its work after its copy was made.
const TAKES: SignedDuration = SignedDuration::from_secs(5);
/// How far the clock of the disk may be behind. Linux gives files the time of
/// its last tick, so one that was changed right after a copy can look older.
const BEHIND: SignedDuration = SignedDuration::from_millis(20);
/// So many files take a second more, such as those of a box that come home.
const FILES_IN_A_SECOND: usize = 200;

/// A file that putting a copy back replaces or removes, and that somebody
/// changed after the command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Changed {
    /// Its full path.
    pub path: PathBuf,
    /// When it was changed last.
    pub at: Timestamp,
}

/// The files that putting a copy back replaces or removes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Since {
    /// Somebody changed these after the command.
    pub later: Vec<Changed>,
    /// These changed so soon after its start that it can have been the command
    /// or somebody else.
    pub in_doubt: Vec<Changed>,
}

impl Keeper {
    /// The files that putting this copy back takes away although they are
    /// newer than the copy. [`Self::put_back`] keeps them first.
    ///
    /// What was kept in case is left out: undo never replaces a file there.
    #[must_use]
    pub fn changed_since(&self, copy: &Copy) -> Since {
        let folder = self.folder().join(&copy.id);
        let Ok(items) = contents::read(&folder) else { return Since::default() };
        // An undo that is undone ended when its files were back.
        let undone = copy.undoes.as_deref().and_then(|id| self.find(id).ok());
        let began = undone.and_then(|undone| undone.put_back).unwrap_or(copy.at).max(copy.at);
        let more = i64::try_from(items.len() / FILES_IN_A_SECOND).unwrap_or(i64::MAX);
        let ended = began
            .checked_add(TAKES)
            .and_then(|at| at.checked_add(SignedDuration::from_secs(more)))
            .unwrap_or(began);
        // A file from just before the copy is in it as it is now, so it is no news.
        let from = copy.at.checked_sub(BEHIND).unwrap_or(copy.at);
        let mut all: Vec<Changed> = Vec::new();
        for item in items {
            let Some(file) = copy.files.get(item.of) else { continue };
            if file.only.is_some() || file.of_git.is_some() {
                continue;
            }
            let path = if item.at.as_os_str().is_empty() {
                file.was_at.clone()
            } else {
                file.was_at.join(&item.at)
            };
            // The cheap questions come first: a copy can hold thousands.
            let Some(at) = touched(&path, from).filter(|at| *at > from) else { continue };
            if goes(&path, &item.is, &folder.join(FILES)) {
                all.push(Changed { path, at });
            }
        }
        all.sort_by(|a, b| a.path.cmp(&b.path));
        all.dedup_by(|a, b| a.path == b.path);
        let (later, in_doubt) = all.into_iter().partition(|one| one.at > ended);
        Since { later, in_doubt }
    }
}

/// When a file or link got what it holds. One that is older than the command
/// was put there with its time, and then its other clock tells.
fn touched(path: &Path, command: Timestamp) -> Option<Timestamp> {
    let meta = path.symlink_metadata().ok().filter(|meta| !meta.is_dir())?;
    let time = |seconds, nanoseconds| {
        Timestamp::new(seconds, i32::try_from(nanoseconds).unwrap_or(0)).ok()
    };
    let written = time(meta.mtime(), meta.mtime_nsec())?;
    if written < command { time(meta.ctime(), meta.ctime_nsec()) } else { Some(written) }
}

/// Whether undo puts something else in the place of what stands there, or
/// nothing.
fn goes(path: &Path, is: &Is, blobs: &Path) -> bool {
    match is {
        Is::NoFile => true,
        Is::Folder { .. } | Is::NoFolder => false,
        Is::Link { to } => std::fs::read_link(path).map_or(true, |now| now != *to),
        Is::File { kept, .. } => !is_same(path, kept.as_ref(), blobs),
    }
}

fn is_same(path: &Path, kept: Option<&Kept>, blobs: &Path) -> bool {
    let Ok(now) = files::open(path) else { return false };
    match kept {
        None => now.metadata().is_ok_and(|meta| meta.len() == 0),
        Some(kept) => {
            files::open(&kept.below(blobs)).and_then(|old| files::same(&now, &old)).unwrap_or(false)
        }
    }
}
