//! A folder and everything in it, read without following a link.

use std::collections::{BTreeMap, HashSet};
use std::ffi::OsString;
use std::fs::{File, Metadata, Permissions};
use std::io::{self, Read as _};
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use rustix::fs::{Mode, OFlags};
use rv_core::{Error, Result};

/// What stands at a name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum What {
    File,
    /// A link, and where it says it leads.
    Link(PathBuf),
    Folder,
    /// A socket, a pipe or a device.
    Other,
}

/// A name as it was looked at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Seen {
    pub(crate) what: What,
    /// The permission bits, without the ones that lend somebody's rights.
    pub(crate) mode: u32,
    pub(crate) size: u64,
    /// When its contents changed last, which a program can set.
    pub(crate) written: Time,
    /// When anything about it changed last, which only the system sets.
    pub(crate) touched: Time,
    /// Which file it is, whatever its name.
    pub(crate) inode: (u64, u64),
}

/// Seconds and nanoseconds, as the disk has them.
pub(crate) type Time = (i64, i64);

impl Seen {
    fn new(path: &Path, meta: &Metadata) -> io::Result<Self> {
        let kind = meta.file_type();
        let what = if kind.is_symlink() {
            What::Link(std::fs::read_link(path)?)
        } else if kind.is_dir() {
            What::Folder
        } else if kind.is_file() {
            What::File
        } else {
            What::Other
        };
        Ok(Self {
            what,
            mode: meta.mode() & 0o777,
            size: meta.size(),
            written: (meta.mtime(), meta.mtime_nsec()),
            touched: (meta.ctime(), meta.ctime_nsec()),
            inode: (meta.dev(), meta.ino()),
        })
    }

    pub(crate) const fn runs(&self) -> bool {
        matches!(self.what, What::File) && self.mode & 0o100 != 0
    }
}

/// What stands at a path. `None` when nothing does.
pub(crate) fn look(path: &Path) -> io::Result<Option<Seen>> {
    match path.symlink_metadata() {
        Ok(meta) => Seen::new(path, &meta).map(Some),
        Err(e) if is_absent(&e) => Ok(None),
        Err(e) => Err(e),
    }
}

/// Opens a file from a box. A link in its place is an error, and a pipe does
/// not wait for its other end.
pub(crate) fn open(path: &Path) -> io::Result<File> {
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    Ok(File::from(rustix::fs::open(path, flags, Mode::empty())?))
}

/// Opens a plain file that a box may write at this moment. A link or a pipe that
/// took its place is an error, so that nothing waits and nothing is read from
/// outside the box.
pub(crate) fn open_file(path: &Path) -> io::Result<File> {
    only_a_file(open(path)?)
}

/// The same for a name that may be a link, which is followed.
pub(crate) fn open_linked(path: &Path) -> io::Result<File> {
    let flags = OFlags::RDONLY | OFlags::NONBLOCK | OFlags::CLOEXEC;
    only_a_file(File::from(rustix::fs::open(path, flags, Mode::empty())?))
}

fn only_a_file(file: File) -> io::Result<File> {
    if file.metadata()?.is_file() {
        return Ok(file);
    }
    Err(io::Error::new(io::ErrorKind::InvalidData, "it is no plain file any more"))
}

pub(crate) fn is_absent(why: &io::Error) -> bool {
    matches!(why.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory)
}

/// Everything below a folder, by its path from there.
pub(crate) type Tree = BTreeMap<PathBuf, Seen>;

/// What to do with a name on the way.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Take {
    /// It, and what is in it.
    All,
    /// The folder, and nothing in it.
    Alone,
    Nothing,
}

/// More names than any project has. A loop, or a home folder.
const MOST: usize = 1_000_000;

/// Reads a tree. `take` is asked about every name, with the names beside it.
///
/// # Errors
///
/// When any folder in it cannot be read: a folder that looks empty because
/// it is shut would read as one whose files are gone.
pub(crate) fn read(
    root: &Path,
    take: impl FnMut(&Path, &Seen, &HashSet<OsString>) -> Take,
) -> Result<Tree> {
    read_open(root, take, |_| false).map(|(tree, _)| tree)
}

/// The same for a tree in which somebody else shut a folder, as a database in
/// a container does with its data. The folders that `may_be_shut` lets pass
/// come back beside the tree, which has their names and nothing in them.
///
/// # Errors
///
/// When any other folder in it cannot be read.
pub(crate) fn read_open(
    root: &Path,
    mut take: impl FnMut(&Path, &Seen, &HashSet<OsString>) -> Take,
    may_be_shut: impl Fn(&Path) -> bool,
) -> Result<(Tree, Vec<PathBuf>)> {
    let mut tree = Tree::new();
    let mut shut = Vec::new();
    let mut folders = vec![PathBuf::new()];
    while let Some(folder) = folders.pop() {
        let place = root.join(&folder);
        let is_root = folder.as_os_str().is_empty();
        let inside = names(&place)
            .map_err(|why| (place.clone(), why))
            .and_then(|names| Ok((looks(&place, &names)?, names)));
        let (seen, names) = match inside {
            Ok(inside) => inside,
            // Deleted since its name was read, as Git does with `objects/22`.
            Err((_, why)) if is_absent(&why) && !is_root => {
                tree.remove(&folder);
                continue;
            }
            Err((_, why)) if is_shut(&why) && !is_root && may_be_shut(&folder) => {
                shut.push(folder);
                continue;
            }
            Err((path, why)) => return Err(Error::file("Reading", &path)(why)),
        };
        // A set that nobody changes keeps its order.
        for (name, seen) in names.iter().zip(seen) {
            let Some(seen) = seen else { continue };
            let inside = folder.join(name);
            let taken = take(&inside, &seen, &names);
            if taken == Take::Nothing {
                continue;
            }
            if taken == Take::All && seen.what == What::Folder {
                folders.push(inside.clone());
            }
            tree.insert(inside, seen);
        }
        if tree.len() > MOST {
            return Err(Error::NotHere(format!(
                "{} holds more than a million files. Start in a smaller folder.",
                root.display()
            )));
        }
    }
    Ok((tree, shut))
}

/// What the names in a folder are, one after another. The path that failed
/// comes with the error: a folder can tell its names and still not let
/// anybody in.
fn looks(
    folder: &Path,
    names: &HashSet<OsString>,
) -> std::result::Result<Vec<Option<Seen>>, (PathBuf, io::Error)> {
    let look_at = |name| {
        let path = folder.join(name);
        look(&path).map_err(|why| (path, why))
    };
    names.iter().map(look_at).collect()
}

/// Whether somebody may not read it, or its disk does not answer for it. Too
/// many open files say nothing about the one that is asked for.
pub(crate) fn is_shut(why: &io::Error) -> bool {
    use rustix::io::Errno;
    let no_answer = [Errno::IO, Errno::STALE, Errno::TIMEDOUT, Errno::DEADLK];
    why.kind() == io::ErrorKind::PermissionDenied
        || no_answer.iter().any(|one| why.raw_os_error() == Some(one.raw_os_error()))
}

/// Lets rv read all of a folder of its own in which a box shut something:
/// `chmod 000`. What cannot be opened stays shut, and stops who reads it.
pub(crate) fn open_up(root: &Path) {
    let mut folders = vec![root.to_owned()];
    while let Some(folder) = folders.pop() {
        for name in names(&folder).unwrap_or_default() {
            let path = folder.join(name);
            let Ok(Some(seen)) = look(&path) else { continue };
            let needed = match seen.what {
                What::Folder => 0o700,
                What::File => 0o400,
                What::Link(_) | What::Other => continue,
            };
            if seen.mode & needed != needed {
                let _ = std::fs::set_permissions(&path, Permissions::from_mode(seen.mode | needed));
            }
            if seen.what == What::Folder {
                folders.push(path);
            }
        }
    }
}

fn names(folder: &Path) -> io::Result<HashSet<OsString>> {
    std::fs::read_dir(folder)?.map(|entry| entry.map(|entry| entry.file_name())).collect()
}

/// Folders that tools fill again by themselves. What is in them was made for
/// this computer's system and would not run in the box, and the box's own
/// would not run here.
const MADE_AGAIN: [&str; 16] = [
    "node_modules",
    ".venv",
    "target",
    ".build",
    ".next",
    ".nuxt",
    ".svelte-kit",
    ".turbo",
    ".parcel-cache",
    ".gradle",
    ".tox",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    "DerivedData",
];

/// Whether a name is a folder that a build fills. `target` is one only beside
/// what builds into it; elsewhere it may be source.
pub(crate) fn is_made_again(path: &Path, seen: &Seen, is_beside: impl Fn(&str) -> bool) -> bool {
    let Some(name) = path.file_name() else { return false };
    let builds = || ["Cargo.toml", "pom.xml", "build.sbt"].into_iter().any(&is_beside);
    seen.what == What::Folder
        && MADE_AGAIN.iter().any(|made| name == *made)
        && (name != "target" || builds())
}

/// Whether a folder is another checkout of a repository, made by
/// `git worktree add`: its `.git` is a file that says
/// `gitdir: <repository>/worktrees/<name>`.
pub(crate) fn is_other_checkout(folder: &Path) -> bool {
    const LONGEST: u64 = 4096;
    let marker = folder.join(".git");
    let is_small_file = look(&marker)
        .is_ok_and(|seen| seen.is_some_and(|s| s.what == What::File && s.size <= LONGEST));
    if !is_small_file {
        return false;
    }
    let mut text = String::new();
    let read = open_file(&marker).and_then(|file| file.take(LONGEST).read_to_string(&mut text));
    let Some(place) = text.strip_prefix("gitdir:").filter(|_| read.is_ok()) else { return false };
    let mut parts = place.trim().trim_end_matches('/').rsplit('/');
    let named = parts.next().is_some_and(|name| !["", ".", ".."].contains(&name));
    named && !place.trim().contains(['\n', '\r']) && parts.next() == Some("worktrees")
}

/// A path as a Mac's disk compares names: without case, and without the
/// letters that nobody sees and HFS+ skips.
pub(crate) fn folded(path: &Path) -> String {
    let text = path.to_string_lossy();
    let hidden = ['\u{200c}'..='\u{200f}', '\u{202a}'..='\u{202e}', '\u{206a}'..='\u{206f}'];
    let seen = text.chars().filter(|c| *c != '\u{feff}' && !hidden.iter().any(|h| h.contains(c)));
    // Up, then down: a long s and a Kelvin sign become s and k.
    seen.collect::<String>().to_uppercase().to_lowercase()
}

#[cfg(test)]
mod tests {
    use std::ffi::OsStr;

    use super::*;

    impl Seen {
        pub(crate) fn link(target: &str) -> Self {
            let what = What::Link(target.into());
            Self { what, mode: 0o777, size: 0, written: (0, 0), touched: (0, 0), inode: (0, 0) }
        }
    }

    #[test]
    fn names_that_a_mac_takes_for_one_are_one() {
        for name in [".Git/Hooks", ".git/HOOKS", ".g\u{200c}it/hooks", ".git/hoo\u{212a}s"] {
            assert_eq!(folded(Path::new(name)), ".git/hooks", "{name}");
        }
        assert_eq!(folded(Path::new(".hu\u{17f}ky")), ".husky");
        assert_ne!(folded(Path::new("git/hooks")), ".git/hooks");
    }

    #[test]
    fn a_linked_worktree_is_another_checkout() {
        let folder = tempfile::tempdir().unwrap();
        let is = |text: &str| {
            std::fs::write(folder.path().join(".git"), text).unwrap();
            is_other_checkout(folder.path())
        };
        assert!(is("gitdir: /h/ann/rv/.git/worktrees/feature-x\n"));
        assert!(is("gitdir: ../../.git/worktrees/pr779\r\n"));
        assert!(is("gitdir:/repo/.git/worktrees/a/"));
        for other in [
            "gitdir: ../.git/modules/lib\n",
            "gitdir: /repo/worktrees\n",
            "gitdir: /repo/.git/worktrees/..\n",
            "gitdir: \n",
            "ref: refs/heads/main\n",
            "gitdir: /repo/.git/worktrees/a\nmore\n",
            "",
        ] {
            assert!(!is(other), "{other:?}");
        }
        assert!(!is(&format!("gitdir: /{}/worktrees/x", "a".repeat(5000))));
        std::fs::remove_file(folder.path().join(".git")).unwrap();
        std::os::unix::fs::symlink("elsewhere", folder.path().join(".git")).unwrap();
        assert!(!is_other_checkout(folder.path()));
    }

    #[test]
    fn target_is_source_unless_something_builds_into_it() {
        let folder = tempfile::tempdir().unwrap();
        let root = folder.path();
        for made in ["a/target/x", "b/target/x", "c/node_modules/x", "d/__pycache__/x"] {
            std::fs::create_dir_all(root.join(made)).unwrap();
        }
        std::fs::write(root.join("a/Cargo.toml"), "").unwrap();
        std::fs::write(root.join("a/node_modules"), "a file by that name").unwrap();
        let tree = read(root, |path, seen, beside| {
            let is_beside = |name: &str| beside.contains(OsStr::new(name));
            if is_made_again(path, seen, is_beside) { Take::Nothing } else { Take::All }
        })
        .unwrap();
        let names: Vec<String> = tree.keys().map(|path| path.display().to_string()).collect();
        assert_eq!(
            names,
            ["a", "a/Cargo.toml", "a/node_modules", "b", "b/target", "b/target/x", "c", "d"]
        );
    }
}
