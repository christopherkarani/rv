//! Folders that were copied in one go come back in one go, when nothing stands
//! in their place. Each file is looked at then, and made by itself when it is
//! not as the list says.

use std::ffi::OsStr;
use std::fs::Permissions;
use std::io;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use rustix::fs::AtFlags;

use super::{NEW, Putter, Step};
use crate::contents::{Is, Kept};
use crate::files;

/// What its owner needs to work in a folder.
const OPEN: u32 = 0o700;

impl Putter<'_> {
    /// Puts a folder back with all it holds. `false` when it has to be made
    /// step by step.
    pub(super) fn lay(&mut self, step: &Step) -> bool {
        let Is::Folder { whole: Some(whole), .. } = &step.is else { return false };
        let from = self.kept(whole);
        let is_back = self.tidy(&from, &step.path).and_then(|()| self.bring(&from, &step.path));
        if is_back.is_ok() {
            self.laid.insert(step.path.clone());
        }
        is_back.is_ok()
    }

    /// Takes out of a kept folder what the plan does not name, and opens the
    /// folders in it. They get their own modes when everything is back.
    fn tidy(&self, kept: &Path, was_at: &Path) -> io::Result<()> {
        let mut waiting = vec![(kept.to_owned(), was_at.to_owned())];
        while let Some((folder, was_at)) = waiting.pop() {
            open_up(&folder)?;
            for entry in folder.read_dir()? {
                let entry = entry?;
                let was_at = was_at.join(entry.file_name());
                let is_folder = entry.file_type()?.is_dir();
                if self.planned.get(&was_at).is_none_or(Option::is_none) {
                    if is_folder {
                        discard(&entry.path())?;
                    } else {
                        std::fs::remove_file(entry.path())?;
                    }
                } else if is_folder {
                    waiting.push((entry.path(), was_at));
                }
            }
        }
        Ok(())
    }

    fn bring(&mut self, from: &Path, to: &Path) -> io::Result<()> {
        let from = files::open(from)?;
        // What one that was killed left behind.
        let half = to.with_file_name(NEW);
        if half.symlink_metadata().is_ok_and(|there| there.is_dir()) {
            discard(&half)?;
        }
        let (folder, name) = self.place(to)?;
        files::clone_whole(&from, folder, OsStr::new(NEW))?;
        rustix::fs::renameat(folder, NEW, folder, name).map_err(|e| {
            let _ = discard(&half);
            e.into()
        })
    }

    /// Whether something is back already, with its folder. What is not as it
    /// should be is taken away.
    pub(super) fn is_laid(&mut self, step: &Step) -> bool {
        let is_in = |folder: &Path| self.laid.contains(folder);
        if self.laid.is_empty() || !step.path.ancestors().skip(1).any(is_in) {
            return false;
        }
        let Ok(there) = step.path.symlink_metadata() else { return false };
        let is_right = match &step.is {
            Is::Folder { .. } => there.is_dir(),
            Is::Link { to } => step.path.read_link().is_ok_and(|now| now == *to),
            Is::File { looks, kept, inode: None } => {
                let size = match kept {
                    None => Some(0),
                    Some(Kept::Number(_)) => None,
                    Some(kept) => self.kept(kept).symlink_metadata().ok().map(|m| m.len()),
                };
                there.is_file()
                    && size == Some(there.len())
                    && looks.mode == there.mode() & 0o7777
                    && looks.time == (there.mtime(), there.mtime_nsec())
            }
            _ => false,
        };
        if !is_right && let Ok((folder, name)) = self.place(&step.path) {
            let _ = rustix::fs::unlinkat(folder, name, AtFlags::empty());
        }
        is_right
    }
}

/// Lets its owner into a folder that was closed to them.
fn open_up(folder: &Path) -> io::Result<()> {
    let mode = folder.symlink_metadata()?.mode();
    if mode & OPEN == OPEN {
        return Ok(());
    }
    std::fs::set_permissions(folder, Permissions::from_mode(mode & 0o7777 | OPEN))
}

/// Removes a folder with all it holds, also one that nobody may write into.
pub(crate) fn discard(folder: &Path) -> io::Result<()> {
    if std::fs::remove_dir_all(folder).is_ok() {
        return Ok(());
    }
    let mut waiting: Vec<PathBuf> = vec![folder.to_owned()];
    while let Some(folder) = waiting.pop() {
        open_up(&folder)?;
        for entry in folder.read_dir()?.flatten() {
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                waiting.push(entry.path());
            }
        }
    }
    std::fs::remove_dir_all(folder)
}
