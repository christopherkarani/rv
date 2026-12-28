//! What a copy begins with when a command takes away more than fits in it: what
//! nobody has another copy of.

use std::fs::Metadata;
use std::path::{Path, PathBuf};

use rv_core::Result;

use super::{Fate, Keeping};
use crate::git::{self, Git};
use crate::{KeptFile, Kind, Loss, find};

/// What Git writes down about one file, at the least.
const ENTRY: u64 = 70;
/// A project counts as large from half of this on: on a busy disk that many
/// files may take longer than rv has.
const LARGE: usize = 50_000;

/// Whether there are more than `most` things in these folders.
fn holds_more(folders: &[&PathBuf], most: usize) -> bool {
    let mut waiting: Vec<PathBuf> = folders.iter().map(|folder| (*folder).clone()).collect();
    let mut found = 0;
    while let Some(folder) = waiting.pop() {
        for entry in folder.read_dir().into_iter().flatten().flatten() {
            found += 1;
            if found > most {
                return true;
            }
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                waiting.push(entry.path());
            }
        }
    }
    false
}

impl Keeping {
    /// Single files come before folders, and of folders in a large project first
    /// the files that Git has not got.
    pub(crate) fn before_all(&mut self, named: &[Loss]) -> Result<()> {
        let paths = named.iter().flat_map(|loss| match loss {
            Loss::Paths(paths) => paths.as_slice(),
            _ => &[],
        });
        let mut folders = Vec::new();
        for path in paths {
            match path.symlink_metadata() {
                Ok(there) if there.is_dir() => folders.push(path),
                Ok(_) => self.take(path, Fate::Deleted, None)?,
                // Not there, or a pattern.
                Err(_) => {}
            }
        }
        let most = self.budget.entries.min(LARGE) / 2;
        if folders.iter().any(|folder| self.is_in_a_large_project(folder))
            && holds_more(&folders, most)
        {
            folders.iter().try_for_each(|folder| self.begin(folder))?;
        }
        Ok(())
    }

    /// Whether the project around a folder has so many files that they may not
    /// all fit.
    fn is_in_a_large_project(&self, folder: &Path) -> bool {
        let list = git::find(folder).and_then(|place| place.dir.join("index").metadata().ok());
        let most = u64::try_from(self.budget.entries.min(LARGE) / 2).unwrap_or(u64::MAX);
        list.is_some_and(|list| list.len() / ENTRY > most)
    }

    /// Keeps what Git lacks of a folder. The rest of it comes later.
    fn begin(&mut self, folder: &Path) -> Result<()> {
        let Some(path) = self.place(folder) else { return Ok(()) };
        let is_begun = self.is_kept(&path) || self.begun.contains_key(&path);
        if is_begun || self.is_temporary(&path) || find::is_rebuilt(&path) {
            return Ok(());
        }
        let Some(top) = git::find(&path).and_then(|place| place.top) else { return Ok(()) };
        let lacking = self.lacking(&top, &path);
        if lacking.is_empty() {
            return Ok(());
        }
        let of = self.files.len();
        self.files.push(KeptFile {
            was_at: path.clone(),
            kind: Kind::Folder,
            entries: 0,
            folders: 0,
            new: 0,
            of_git: None,
            only: None,
        });
        self.begun.insert(path.clone(), of);
        for (at, one, there) in lacking {
            let waits = there.is_dir() && find::is_rebuilt(&one);
            if self.over.is_some() || waits || self.is_kept(&one) || self.stays.contains(&one) {
                continue;
            }
            if there.is_dir() {
                self.folder(of, at, one.clone(), there)?;
            } else {
                self.one(of, at, &one, &there)?;
            }
            self.first.insert(one);
        }
        Ok(())
    }

    /// The files and folders below `within` that Git has not got as they are,
    /// with their names in it.
    pub(super) fn lacking(
        &mut self,
        top: &Path,
        within: &Path,
    ) -> Vec<(PathBuf, PathBuf, Metadata)> {
        let deadline = self.limits.deadline;
        let git = Git::open(top, self.home.as_deref(), deadline).ok().flatten();
        let words = ["ls-files", "-z", "--others", "--modified", "--directory"];
        let below = within.strip_prefix(top).ok().and_then(Path::to_str).unwrap_or("");
        let only: Vec<String> =
            Some(below).filter(|below| !below.is_empty()).map(str::to_owned).into_iter().collect();
        let names = git.and_then(|git| git.ask_about(&words, &only, deadline).ok());
        let names = names.unwrap_or_default();
        let names = names.split(|byte| *byte == 0).filter(|name| !name.is_empty());
        let found = names.filter_map(|name| {
            let path: PathBuf = top.join(git::path(name)).components().collect();
            let at = path.strip_prefix(within).ok()?.to_owned();
            let there = path.symlink_metadata().ok()?;
            Some((at, path, there))
        });
        found.collect()
    }
}
