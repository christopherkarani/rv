//! One file or folder at a time, never through a link.

use std::ffi::OsStr;
use std::fs::{File, Metadata, OpenOptions};
use std::io::{self, Read as _, Seek as _, SeekFrom, Write as _};
use std::os::fd::{AsFd as _, BorrowedFd, OwnedFd};
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Component, Path, PathBuf};
use std::time::Instant;

use rustix::fs::{AtFlags, Mode, OFlags, XattrFlags};

/// A name and value a file carries besides its contents.
pub(crate) type Extra = (Vec<u8>, Vec<u8>);

/// Largest value of one [`Extra`] that is kept.
const MOST_EXTRA: usize = 64 * 1024;

/// Opens a file to read it. Not a link, and a pipe does not make rv wait.
pub(crate) fn open(path: &Path) -> io::Result<File> {
    let flags = (OFlags::NOFOLLOW | OFlags::NONBLOCK).bits();
    OpenOptions::new().read(true).custom_flags(i32::try_from(flags).unwrap_or(0)).open(path)
}

/// How much of a file takes room on the disk. A file with holes takes less
/// than its length says.
pub(crate) fn taken(meta: &Metadata) -> u64 {
    meta.len().min(meta.blocks().saturating_mul(512))
}

/// Copies `from`, `size` bytes long, into the empty file `to`. Holes stay
/// holes. Ends with `TimedOut` after `deadline`.
pub(crate) fn copy(from: &File, meta: &Metadata, to: &File, deadline: Instant) -> io::Result<()> {
    let size = meta.len();
    if size <= SMALL {
        let mut buffer = Vec::with_capacity(usize::try_from(size).unwrap_or(0));
        from.take(size).read_to_end(&mut buffer)?;
        let mut to = to;
        return to.write_all(&buffer);
    }
    if taken(meta) >= size {
        return copy_range(from, to, size, deadline);
    }
    let mut at = 0;
    while at < size {
        let start = match rustix::fs::seek(from, rustix::fs::SeekFrom::Data(at)) {
            Ok(start) => start,
            Err(rustix::io::Errno::NXIO) => break,
            Err(e) => return Err(e.into()),
        };
        let end = rustix::fs::seek(from, rustix::fs::SeekFrom::Hole(start))?.min(size);
        (&*from).seek(SeekFrom::Start(start))?;
        (&*to).seek(SeekFrom::Start(start))?;
        copy_range(from, to, end.saturating_sub(start), deadline)?;
        at = end.max(start + 1);
    }
    to.set_len(size)
}

/// Makes the new file `to` with the contents and permissions of `from`: a
/// clone where the disk can make one, and otherwise a copy whose holes stay
/// holes.
///
/// # Errors
///
/// When `from` is no file, `to` is there already, or the disk is full.
pub fn copy_file(from: &Path, to: &Path) -> io::Result<()> {
    let from = open(from)?;
    let meta = from.metadata()?;
    let (Some(folder), Some(name)) = (to.parent(), to.file_name()) else {
        return Err(io::ErrorKind::InvalidInput.into());
    };
    let folder = File::open(folder)?;
    if clone(&from, folder.as_fd(), name).is_err() {
        let far = Instant::now() + crate::Budget::unlimited().time;
        copy(&from, &meta, &create(folder.as_fd(), name)?, far)?;
    }
    std::fs::set_permissions(to, meta.permissions())
}

/// Files up to this size are read whole.
pub(crate) const SMALL: u64 = 64 * 1024;
/// How much is copied between two looks at the clock.
const STEP: u64 = 8 * 1024 * 1024;

fn copy_range(from: &File, to: &File, length: u64, deadline: Instant) -> io::Result<()> {
    let mut left = length;
    while left > 0 {
        if Instant::now() > deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let copied = io::copy(&mut from.take(left.min(STEP)), &mut &*to)?;
        if copied == 0 {
            // It became shorter in the meantime; the caller notices.
            return Ok(());
        }
        left -= copied;
    }
    Ok(())
}

/// Makes the file `name` in `folder` share the disk space of `from`, which
/// takes no time. Only its owner can read it. An error means that this disk
/// cannot, and that no file was made.
pub(crate) fn clone(from: &File, folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    share(from, folder, name)?;
    make_private(folder, name)
}

#[cfg(target_vendor = "apple")]
fn share(from: &File, folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    use rustix::fs::{CloneFlags, fclonefileat};
    Ok(fclonefileat(from, folder, name, CloneFlags::NOFOLLOW | CloneFlags::NOOWNERCOPY)?)
}

/// A clone on a Mac has the permissions of the first file.
#[cfg(target_vendor = "apple")]
fn make_private(folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    rustix::fs::chmodat(folder, name, PRIVATE, AtFlags::SYMLINK_NOFOLLOW).map_err(|e| {
        let _ = rustix::fs::unlinkat(folder, name, AtFlags::empty());
        e.into()
    })
}

#[cfg(not(target_vendor = "apple"))]
fn share(from: &File, folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    let made = create(folder, name)?;
    rustix::fs::ioctl_ficlone(&made, from).map_err(|e| {
        let _ = rustix::fs::unlinkat(folder, name, AtFlags::empty());
        e.into()
    })
}

/// [`create`] made it private.
#[cfg(not(target_vendor = "apple"))]
#[allow(clippy::unnecessary_wraps, reason = "it can fail on a Mac")]
const fn make_private(_folder: BorrowedFd<'_>, _name: &OsStr) -> io::Result<()> {
    Ok(())
}

/// Whether this system clones a folder with all it holds in one go.
pub(crate) const WHOLE: bool = cfg!(any(target_vendor = "apple", test));

/// Makes the new folder `name` in `folder` with everything that the folder
/// `from` holds. On a Mac that takes a tenth of the time of its files one by
/// one. Modes, times and labels of files come along, the times of folders do
/// not, and names of one file become files of their own. An error means that
/// nothing was made; one file that rv may not read is enough for that.
#[cfg(target_vendor = "apple")]
pub(crate) fn clone_whole(from: &File, folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    share(from, folder, name)
}

/// Linux has nothing like it. The tests act as if.
#[cfg(not(target_vendor = "apple"))]
pub(crate) fn clone_whole(from: &File, folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<()> {
    #[cfg(test)]
    return crate::whole_tests::pretend(from, folder, name);
    #[cfg(not(test))]
    {
        let _ = (from, folder, name);
        Err(io::ErrorKind::Unsupported.into())
    }
}

const PRIVATE: Mode = Mode::RUSR.union(Mode::WUSR);

/// A new file that only its owner can read.
pub(crate) fn create(folder: BorrowedFd<'_>, name: &OsStr) -> io::Result<File> {
    let flags = OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    Ok(rustix::fs::openat(folder, name, flags, PRIVATE)?.into())
}

/// Whether two files hold the same bytes.
pub(crate) fn same(a: &File, b: &File) -> io::Result<bool> {
    if a.metadata()?.len() != b.metadata()?.len() {
        return Ok(false);
    }
    let (mut a, mut b) =
        (io::BufReader::with_capacity(1 << 16, a), io::BufReader::with_capacity(1 << 16, b));
    loop {
        use std::io::BufRead as _;
        let (left, right) = (a.fill_buf()?, b.fill_buf()?);
        let length = left.len().min(right.len());
        if left.get(..length) != right.get(..length) {
            return Ok(false);
        }
        if length == 0 {
            return Ok(left.len() == right.len());
        }
        a.consume(length);
        b.consume(length);
    }
}

/// The extended attributes a person can set: labels, access lists.
/// What cannot be read is left out.
pub(crate) fn extras(path: &Path) -> Vec<Extra> {
    let mut names = vec![0_u8; 1024];
    let length = match rustix::fs::llistxattr(path, &mut names[..]) {
        Ok(0) => return Vec::new(),
        Ok(length) => length,
        Err(rustix::io::Errno::RANGE) => {
            let Ok(length) = rustix::fs::llistxattr_query(path) else { return Vec::new() };
            names.resize(length, 0);
            rustix::fs::llistxattr(path, &mut names[..]).unwrap_or(0)
        }
        Err(_) => return Vec::new(),
    };
    names.truncate(length);
    names
        .split(|b| *b == 0)
        .filter(|name| !name.is_empty() && is_ours_to_set(name))
        .filter_map(|name| {
            let length =
                rustix::fs::lgetxattr_query(path, name).ok().filter(|l| *l <= MOST_EXTRA)?;
            let mut value = vec![0_u8; length];
            let length = rustix::fs::lgetxattr(path, name, &mut value[..]).ok()?;
            value.truncate(length);
            Some((name.to_owned(), value))
        })
        .collect()
}

fn is_ours_to_set(name: &[u8]) -> bool {
    if cfg!(target_os = "linux") {
        name.starts_with(b"user.") || name.starts_with(b"system.posix_acl_")
    } else {
        name != b"com.apple.provenance"
    }
}

/// Sets extended attributes; the names of those that could not be set.
pub(crate) fn set_extras(on: BorrowedFd<'_>, extras: &[Extra]) -> Vec<String> {
    let failed = extras.iter().filter(|(name, value)| {
        rustix::fs::fsetxattr(on, name.as_slice(), value, XattrFlags::empty()).is_err()
    });
    failed.map(|(name, _)| String::from_utf8_lossy(name).into_owned()).collect()
}

/// What stands in the way on the path to a folder.
#[derive(Debug)]
pub(crate) enum Way {
    /// This folder is not there.
    Missing(PathBuf),
    /// This is a link now.
    Link(PathBuf),
    /// This is a file now.
    File(PathBuf),
    /// The system says no.
    Shut(PathBuf),
}

/// Opens folders name by name from `/`, so that a link anywhere on the way is
/// seen and never followed.
#[derive(Default)]
pub(crate) struct Folders {
    last: Option<(PathBuf, OwnedFd)>,
}

impl Folders {
    /// The folder at a full path.
    pub(crate) fn open(&mut self, path: &Path) -> Result<BorrowedFd<'_>, Way> {
        if self.last.as_ref().is_none_or(|(last, _)| last != path) {
            self.last = Some((path.to_owned(), walk(path)?));
        }
        match &self.last {
            Some((_, folder)) => Ok(folder.as_fd()),
            None => Err(Way::Missing(path.to_owned())),
        }
    }

    /// Forgets the folder it holds, after something on its path changed.
    pub(crate) fn forget(&mut self) {
        self.last = None;
    }
}

fn walk(path: &Path) -> Result<OwnedFd, Way> {
    let mut flags = OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    // A folder may let a person through without letting them list it.
    #[cfg(target_os = "linux")]
    flags.insert(OFlags::PATH);
    #[cfg(not(target_os = "linux"))]
    flags.insert(OFlags::RDONLY);
    let shut = |at: &Path| Way::Shut(at.to_owned());
    let mut folder = rustix::fs::open("/", flags, Mode::empty()).map_err(|_| shut(path))?;
    let mut at = PathBuf::from("/");
    for part in path.components() {
        let Component::Normal(name) = part else { continue };
        at.push(name);
        folder = rustix::fs::openat(&folder, name, flags, Mode::empty()).map_err(|_| {
            let there = rustix::fs::statat(&folder, name, AtFlags::SYMLINK_NOFOLLOW);
            match there.map(|s| rustix::fs::FileType::from_raw_mode(s.st_mode)) {
                Err(rustix::io::Errno::NOENT) => Way::Missing(at.clone()),
                Ok(rustix::fs::FileType::Symlink) => Way::Link(at.clone()),
                Ok(rustix::fs::FileType::Directory) | Err(_) => shut(&at),
                Ok(_) => Way::File(at.clone()),
            }
        })?;
    }
    Ok(folder)
}
