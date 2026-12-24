//! Changes to the project itself, one name at a time, never through a link.
//!
//! Everything new is first written into a folder of its own in the project,
//! where a full disk shows before anything has changed. From there each file
//! takes its place in one step.

use std::ffi::{OsStr, OsString};
use std::fs::Permissions;
use std::io;
use std::os::fd::{AsFd as _, OwnedFd};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use rustix::fs::{AtFlags, Mode, OFlags, RenameFlags, openat, statat, unlinkat};
use rustix::io::Errno;

use crate::copy::LANDING;
use crate::tree::Seen;

/// The project, open, and the folder with what is on its way.
#[derive(Debug)]
pub(super) struct Place {
    project: PathBuf,
    root: OwnedFd,
    stage: PathBuf,
    ready: OwnedFd,
    count: usize,
}

/// A file or a link that is ready to take its place.
#[derive(Debug, Clone)]
pub(super) struct Ready(OsString);

const FOLDER: OFlags =
    OFlags::RDONLY.union(OFlags::DIRECTORY).union(OFlags::NOFOLLOW).union(OFlags::CLOEXEC);

impl Place {
    pub(super) fn open(project: &Path, id: &str) -> io::Result<Self> {
        let stage = project.join(format!("{LANDING}{id}"));
        let root = rustix::fs::open(project, FOLDER, Mode::empty())?;
        let name = stage.file_name().unwrap_or_default();
        rustix::fs::mkdirat(&root, name, Mode::RWXU)?;
        let ready = openat(&root, name, FOLDER, Mode::empty())?;
        Ok(Self { project: project.to_owned(), root, stage, ready, count: 0 })
    }

    /// Removes what landings left behind that were cut off. One landing runs
    /// at a time.
    pub(super) fn clear(project: &Path) {
        for entry in project.read_dir().into_iter().flatten().flatten() {
            if entry.file_name().to_string_lossy().starts_with(LANDING) {
                let _ = std::fs::remove_dir_all(entry.path());
            }
        }
    }

    /// Where something can be made by another hand, to be [`Self::made`] ready.
    pub(super) fn stage(&self) -> &Path {
        &self.stage
    }

    /// What was made at `path` in the stage.
    pub(super) fn made(path: &str) -> Ready {
        Ready(path.into())
    }

    fn next(&mut self) -> OsString {
        self.count += 1;
        self.count.to_string().into()
    }

    /// Gets a file ready: a copy of `from`, or `text` when there is one.
    pub(super) fn file(
        &mut self,
        from: &Path,
        text: Option<&[u8]>,
        mode: u32,
    ) -> io::Result<Ready> {
        let name = self.next();
        let path = self.stage.join(&name);
        match text {
            Some(text) => std::fs::write(&path, text)?,
            None => drop(reflink_copy::reflink_or_copy(from, &path)?),
        }
        let file = std::fs::File::open(&path)?;
        // What the box's file system notes on its files means nothing here.
        let mut names = vec![0_u8; 4096];
        let length = rustix::fs::flistxattr(&file, &mut names[..]).unwrap_or(0);
        let names = names.get(..length).unwrap_or(&[]).split(|b| *b == 0);
        for name in names.filter(|name| name.starts_with(b"user.msb.")) {
            rustix::fs::fremovexattr(&file, name)?;
        }
        file.set_modified(SystemTime::now())?;
        file.set_permissions(Permissions::from_mode(mode))?;
        Ok(Ready(name))
    }

    pub(super) fn link(&mut self, target: &Path) -> io::Result<Ready> {
        let name = self.next();
        rustix::fs::symlinkat(target, &self.ready, &name)?;
        Ok(Ready(name))
    }

    /// Opens a folder of the project, name by name. Makes what is missing.
    fn folder(&self, path: &Path, make: bool) -> io::Result<OwnedFd> {
        let mut folder = self.root.try_clone()?;
        for name in path {
            let next = match openat(&folder, name, FOLDER, Mode::empty()) {
                Err(Errno::NOENT) if make => {
                    rustix::fs::mkdirat(&folder, name, Mode::from_raw_mode(0o755))?;
                    openat(&folder, name, FOLDER, Mode::empty())
                }
                other => other,
            };
            folder = next?;
        }
        Ok(folder)
    }

    /// Puts a file or a link in its place, where `was` stands now. `false`
    /// when something else does.
    pub(super) fn put(&self, ready: &Ready, to: &Path, was: Option<&Seen>) -> io::Result<bool> {
        let folder = match self.folder(to.parent().unwrap_or(Path::new("")), true) {
            Err(why) if is_no_folder(&why) => return Ok(false),
            folder => folder?,
        };
        let name = to.file_name().unwrap_or_default();
        if let Some(was) = was {
            if !is_still(&folder, name, was)? {
                return Ok(false);
            }
            return self.rename(ready, &folder, name).map(|()| true);
        }
        let flags = RenameFlags::NOREPLACE;
        match rustix::fs::renameat_with(&self.ready, &ready.0, &folder, name, flags) {
            Ok(()) => Ok(true),
            Err(Errno::EXIST) => Ok(false),
            // A disk that cannot do it in one step.
            Err(Errno::INVAL | Errno::NOTSUP | Errno::NOSYS | Errno::XDEV) => {
                match statat(&folder, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Err(Errno::NOENT) => self.rename(ready, &folder, name).map(|()| true),
                    found => found.map(|_| false).map_err(Into::into),
                }
            }
            Err(why) => Err(why.into()),
        }
    }

    fn rename(&self, ready: &Ready, folder: &OwnedFd, name: &OsStr) -> io::Result<()> {
        match rustix::fs::renameat(&self.ready, &ready.0, folder, name) {
            // Another disk begins inside the project.
            Err(Errno::XDEV) => {
                let near = OsString::from(format!("{LANDING}{}", ready.0.display()));
                let from = std::fs::File::open(self.stage.join(&ready.0))?;
                let flags = OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC;
                let mode = Mode::from_raw_mode(from.metadata()?.permissions().mode() as _);
                let mut to = std::fs::File::from(openat(folder, &near, flags, Mode::RWXU)?);
                let copied = io::copy(&mut &from, &mut to)
                    .and_then(|_| Ok(rustix::fs::fchmod(&to, mode)?))
                    .and_then(|()| Ok(rustix::fs::renameat(folder, &near, folder, name)?));
                copied.inspect_err(|_| {
                    let _ = unlinkat(folder, &near, AtFlags::empty());
                })
            }
            other => Ok(other?),
        }
    }

    /// Removes a file or a link. `false` when something else stands there.
    pub(super) fn remove(&self, path: &Path, was: &Seen) -> io::Result<bool> {
        let folder = match self.folder(path.parent().unwrap_or(Path::new("")), false) {
            Err(why) if is_no_folder(&why) => return Ok(false),
            folder => folder?,
        };
        let name = path.file_name().unwrap_or_default();
        if !is_still(&folder, name, was)? {
            return Ok(false);
        }
        unlinkat(&folder, name, AtFlags::empty())?;
        Ok(true)
    }

    /// Removes a folder when nothing is left in it.
    pub(super) fn remove_folder(&self, path: &Path) -> io::Result<()> {
        let folder = match self.folder(path.parent().unwrap_or(Path::new("")), false) {
            Err(why) if is_no_folder(&why) => return Ok(()),
            folder => folder?,
        };
        match unlinkat(&folder, path.file_name().unwrap_or_default(), AtFlags::REMOVEDIR) {
            Err(Errno::NOTEMPTY | Errno::EXIST | Errno::NOENT | Errno::NOTDIR) | Ok(()) => Ok(()),
            Err(why) => Err(why.into()),
        }
    }

    pub(super) fn make_folder(&self, path: &Path) -> io::Result<()> {
        match self.folder(path, true) {
            Err(why) if is_no_folder(&why) => Ok(()),
            made => made.map(drop),
        }
    }

    /// The folder's own permissions, for one that rv made.
    pub(super) fn set_mode(&self, path: &Path, mode: u32) -> io::Result<()> {
        let folder = self.folder(path, false)?;
        Ok(rustix::fs::fchmod(folder.as_fd(), Mode::from_raw_mode(mode as _))?)
    }

    pub(super) fn is_folder(&self, path: &Path) -> bool {
        self.project.join(path).symlink_metadata().is_ok_and(|meta| meta.is_dir())
    }

    pub(super) fn has(&self, path: &Path) -> bool {
        self.project.join(path).symlink_metadata().is_ok()
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.stage);
    }
}

/// A link or a file stands where a folder should.
fn is_no_folder(why: &io::Error) -> bool {
    matches!(
        Errno::from_io_error(why),
        Some(Errno::NOTDIR | Errno::LOOP | Errno::NOENT | Errno::MLINK)
    )
}

/// Whether a name is what it was when rv looked.
fn is_still(folder: &OwnedFd, name: &OsStr, was: &Seen) -> io::Result<bool> {
    let stat = match statat(folder, name, AtFlags::SYMLINK_NOFOLLOW) {
        Err(Errno::NOENT) => return Ok(false),
        stat => stat?,
    };
    #[allow(clippy::useless_conversion, reason = "the types differ between systems")]
    let is = (stat.st_ino.into(), i64::from(stat.st_ctime), stat.st_ctime_nsec as i64);
    Ok(is == (was.inode.1, was.touched.0, was.touched.1))
}
