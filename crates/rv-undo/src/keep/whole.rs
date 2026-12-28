//! Folders that are copied in one go, with all they hold. Each file is then
//! looked up in there, and copied by itself when it is not the same.

use std::collections::HashMap;
use std::ffi::OsString;
use std::fs::{DirEntry, Metadata};
use std::os::fd::AsFd as _;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::Instant;

use rv_core::Result;

use super::Keeping;
use crate::{files, find};

/// Fewer files than this are quicker by themselves.
const LEAST: usize = if cfg!(test) { 1 } else { 32 };
/// How many files a very busy Mac copies in a millisecond. Copying a folder
/// can't be stopped, so rv does not begin when there is not enough time.
const IN_A_MILLISECOND: u128 = 10;
/// After so many folders that could not be copied rv stops trying.
const MOST_FAILURES: u8 = 8;

/// How much is in each folder of which everything may be copied.
pub(super) type Plain = HashMap<PathBuf, usize>;

struct Place {
    path: PathBuf,
    above: Option<usize>,
    holds: usize,
    is_plain: bool,
}

impl Keeping {
    /// Looks at the names in a folder and all below it. A folder is not plain
    /// when something in it stays out of the copy or waits.
    pub(super) fn plain_folders(&self, top: &Path, meta: &Metadata) -> Plain {
        let is_here = self.own.first().is_some_and(|(disk, _)| *disk == meta.dev());
        let can = self.clones.get(&meta.dev()).is_none_or(|(works, failed)| *works || *failed < 2);
        if !files::WHOLE || !is_here || !can || self.not_whole >= MOST_FAILURES {
            return Plain::new();
        }
        let is_rebuilt = find::is_rebuilt(top);
        let mut all = vec![Place { path: top.to_owned(), above: None, holds: 0, is_plain: true }];
        let (mut at, mut names) = (0, 0);
        while let Some(place) = all.get(at) {
            if names > self.limits.names || Instant::now() > self.limits.deadline {
                break;
            }
            let entries = place.path.read_dir();
            let (mut holds, mut is_plain) = (0, entries.is_ok());
            for entry in entries.into_iter().flatten().flatten() {
                holds += 1;
                if self.stays_out(&entry, meta.dev(), is_rebuilt) {
                    is_plain = false;
                } else if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                    let path = entry.path();
                    all.push(Place { path, above: Some(at), holds: 0, is_plain: true });
                }
            }
            if let Some(place) = all.get_mut(at) {
                (place.holds, place.is_plain) = (holds, is_plain);
            }
            names += holds;
            at += 1;
        }
        // Those nobody has looked into.
        all.iter_mut().skip(at).for_each(|place| place.is_plain = false);
        // What is in a folder comes after it.
        for at in (1..all.len()).rev() {
            let below = all.get(at).map(|place| (place.above, place.holds, place.is_plain));
            if let Some((Some(above), holds, is_plain)) = below
                && let Some(above) = all.get_mut(above)
            {
                above.holds += holds;
                above.is_plain &= is_plain;
            }
        }
        all.into_iter().filter(|place| place.is_plain).map(|p| (p.path, p.holds)).collect()
    }

    /// Whether something must not be copied with the folder it is in, or could
    /// make that take long.
    fn stays_out(&self, entry: &DirEntry, disk: u64, in_rebuilt: bool) -> bool {
        if (self.in_case || self.skips_projects) && entry.file_name() == ".git" {
            return true;
        }
        if !entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            return false;
        }
        let path = entry.path();
        (!in_rebuilt && find::is_rebuilt(&path))
            || self.stays.contains(&path)
            || self.first.contains(&path)
            || (self.in_case && self.is_kept(&path))
            || entry
                .metadata()
                .map_or(true, |m| m.dev() != disk || self.own.contains(&(m.dev(), m.ino())))
    }

    /// Copies a folder with all it holds, when that is worth it and there is
    /// time. Gives its name in `files/`.
    pub(super) fn whole(
        &mut self,
        path: &Path,
        meta: &Metadata,
        plain: &Plain,
    ) -> Result<Option<PathBuf>> {
        let Some(holds) = plain.get(path).filter(|holds| **holds >= LEAST) else { return Ok(None) };
        let left = self.limits.deadline.saturating_duration_since(Instant::now());
        let fits = u128::try_from(*holds).is_ok_and(|n| n <= left.as_millis() * IN_A_MILLISECOND);
        if !fits || self.not_whole >= MOST_FAILURES {
            return Ok(None);
        }
        self.open_folder()?;
        let name = format!("w{}", self.whole_folders + 1);
        let start = Instant::now();
        let is_it = |there: &Metadata| there.is_dir() && there.ino() == meta.ino();
        let from = files::open(path).ok().filter(|from| from.metadata().is_ok_and(|m| is_it(&m)));
        let made = from.zip(self.open.as_ref()).is_some_and(|(from, (_, folder))| {
            files::clone_whole(&from, folder.as_fd(), &OsString::from(&name)).is_ok()
        });
        if !made {
            self.not_whole += 1;
            return Ok(None);
        }
        self.whole_folders += 1;
        self.clones.insert(meta.dev(), (true, 0));
        // All of it is there, and only has to be written down.
        self.limits.deadline = self.limits.deadline.max(Instant::now() + start.elapsed());
        Ok(Some(PathBuf::from(name)))
    }
}
