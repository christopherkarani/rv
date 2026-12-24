//! The project as the box gets it.

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs::{File, FileTimes, Permissions};
use std::io;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use rv_core::{Error, Result};
use rv_keys::Loan;
use serde::{Deserialize, Serialize};

use crate::hide::{Hidden, Hiding};
use crate::mask;
use crate::tree::{self, Seen, Take, Time, Tree, What};

/// Two copies of a project.
///
/// The box changes `work`, and nobody changes `before`. Comparing the two
/// later shows what the box did, and comparing `before` with the project shows
/// what the person did meanwhile. On APFS, Btrfs and XFS both are free.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectCopy {
    /// The real project, by its own path.
    pub project: PathBuf,
    /// As it was when the box started, without its keys.
    pub before: PathBuf,
    /// The box's own, mounted at `/work`.
    pub work: PathBuf,
    /// Files rv could not read, or that hold keys rv cannot take out. The box
    /// does not have them.
    pub left_out: Vec<PathBuf>,
    /// How many files the box got, without Git's own.
    pub files: usize,
    pub(crate) hidden: Vec<Hidden>,
    /// When the project was read. What it was touched at later, the person
    /// may have changed.
    pub(crate) read_at: Time,
    /// When the copy was whole. What was touched later, the box may have
    /// changed.
    pub(crate) made_at: Time,
    /// Which folder `work` is.
    pub(crate) work_is: (u64, u64),
}

/// Files that are nothing but a key.
const PRIVATE_KEYS: [&str; 6] =
    ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "id_ed25519_sk", "id_ecdsa_sk"];

/// One file on its way into the copy.
struct Coming {
    from: PathBuf,
    seen: Seen,
    /// What to write in its place, for a file that holds keys.
    text: Option<String>,
}

impl ProjectCopy {
    /// Copies a project into `folder`, without its keys: values in `.env`
    /// files and their like become stand-ins, so no real key enters the box
    /// in a file. The keys whose service rv knows come back as loans; the
    /// others work nowhere in the box.
    ///
    /// Left out are folders that a build fills again, other checkouts of the
    /// repository inside it, sockets and devices. Links are copied as links
    /// and never followed.
    ///
    /// # Errors
    ///
    /// When the project cannot be read, a key cannot be taken out, or the
    /// disk is full. What was copied so far stays in `folder`.
    pub fn make(project: &Path, folder: &Path) -> Result<(Self, Vec<Loan>)> {
        let project = project.canonicalize().map_err(Error::file("Reading", project))?;
        let (before, work) = (folder.join("before"), folder.join("work"));
        for made in [&before, &work] {
            private_folder(made).map_err(Error::file("Making", made))?;
        }
        let read_at = clock(folder)?;
        let mut left_out = Vec::new();
        let mut trees = vec![(PathBuf::new(), project.clone(), read(&project)?)];
        trees.extend(git_elsewhere(&project)?);

        let mut hiding = Hiding::default();
        let mut folders = Vec::new();
        let mut files = BTreeMap::new();
        for (into, from, tree) in trees {
            for (name, seen) in tree {
                let (from, to) = (from.join(&name), into.join(&name));
                match &seen.what {
                    What::Folder => folders.push((to, seen.mode)),
                    What::Link(target) => {
                        for side in [&before, &work] {
                            let place = side.join(&to);
                            make_parent(&place)
                                .and_then(|()| symlink(target, &place))
                                .map_err(Error::file("Copying", &from))?;
                        }
                    }
                    What::File if is_private_key(&to) => left_out.push(to),
                    What::File => {
                        let text = match mask::kind(&to) {
                            Some(kind) => match hiding.hide(&from, &to, kind) {
                                None => {
                                    left_out.push(to);
                                    continue;
                                }
                                text => text,
                            },
                            None => None,
                        };
                        files.insert(to, Coming { from, seen, text });
                    }
                    What::Other => {}
                }
            }
        }
        // Folders first, and open to rv until everything is in them.
        for (name, _) in &folders {
            for side in [&before, &work] {
                let place = side.join(name);
                private_folder(&place).map_err(Error::file("Making", &place))?;
            }
        }
        let files: Vec<_> = files.into_iter().collect();
        let unread = all(&files, &hiding, &before, &work)?;
        let is_there = |to: &PathBuf| !to.starts_with(".git") && !unread.contains(to);
        let files = files.iter().filter(|(to, _)| is_there(to)).count();
        left_out.extend(unread);
        for (name, mode) in folders.iter().rev() {
            for side in [&before, &work] {
                let place = side.join(name);
                let mode = Permissions::from_mode(mode | 0o700);
                std::fs::set_permissions(&place, mode).map_err(Error::file("Making", &place))?;
            }
        }
        if git_is_elsewhere(&project) {
            // Where the outer project has this one.
            for side in [&before, &work] {
                let mut git = Command::new("git");
                git.args(["config", "--file"]).arg(side.join(".git/config"));
                // It fails when there is none, as in a second checkout.
                let _ = git.args(["--unset", "core.worktree"]).current_dir("/").output();
            }
        }
        left_out.sort();
        let work_is = tree::look(&work)
            .map_err(Error::file("Reading", &work))?
            .map(|seen| seen.inode)
            .unwrap_or_default();
        let copy = Self {
            files,
            project,
            before,
            work,
            left_out,
            hidden: hiding.hidden,
            read_at,
            made_at: clock(folder)?,
            work_is,
        };
        Ok((copy, hiding.loans))
    }
}

/// The names of a project that go into its copy.
fn read(project: &Path) -> Result<Tree> {
    let is_elsewhere = git_is_elsewhere(project);
    tree::read(project, |path, seen, beside| {
        if path == Path::new(".git") && is_elsewhere {
            Take::Nothing
        } else if path.starts_with(".git") {
            in_git(path)
        } else {
            taken(project, path, seen, |name| beside.contains(OsStr::new(name)))
        }
    })
}

/// Whether the project's `.git` is a file that names a folder elsewhere.
fn git_is_elsewhere(project: &Path) -> bool {
    let git = tree::look(&project.join(".git")).ok().flatten();
    git.is_some_and(|git| git.what == What::File)
}

/// What a walk of the project, or of a copy of it, takes. The same on both
/// ends of a box, so that nothing left out reads as deleted.
pub(crate) fn taken(
    root: &Path,
    path: &Path,
    seen: &Seen,
    is_beside: impl Fn(&str) -> bool,
) -> Take {
    if is_the_disks(path) || tree::is_made_again(path, seen, is_beside) {
        Take::Nothing
    } else if seen.what == What::Folder && tree::is_other_checkout(&root.join(path)) {
        Take::Alone
    } else {
        Take::All
    }
}

/// How the folder begins in which rv gets a landing ready. One that is there
/// was left behind.
pub(crate) const LANDING: &str = ".rv-landing-";

/// What a Mac keeps at the top of a disk, and what rv does.
fn is_the_disks(path: &Path) -> bool {
    let theirs = [".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems"];
    let Some(name) = path.to_str() else { return false };
    theirs.contains(&name) || (name.starts_with(LANDING) && !name.contains('/'))
}

/// Git's notes about other checkouts, and what a running Git leaves about.
fn in_git(path: &Path) -> Take {
    let is_lock = path.extension() == Some(OsStr::new("lock"));
    let is_elsewhere =
        path == Path::new(".git/worktrees") || path.ends_with("objects/info/alternates");
    if is_elsewhere || is_lock { Take::Nothing } else { Take::All }
}

type Source = (PathBuf, PathBuf, Tree);

/// Where the Git data of a project is when it is not in its own `.git`
/// folder: the project is itself a second checkout, or a submodule. And
/// objects that its repository borrows from another one. The copy gets a
/// `.git` folder of its own with all of it.
fn git_elsewhere(project: &Path) -> Result<Vec<Source>> {
    let git = project.join(".git");
    let mut sources = Vec::new();
    let mut objects = git.join("objects");
    if git_is_elsewhere(project) {
        let Some((own, common)) = git_folders(project) else { return Ok(sources) };
        objects = common.join("objects");
        let shared = tree::read(&common, |path, seen, _| {
            // What a checkout has of its own.
            let own_names = ["HEAD", "index", "ORIG_HEAD", "FETCH_HEAD", "worktrees", "logs/HEAD"];
            let is_own = own != common && own_names.iter().any(|name| path == Path::new(name));
            if is_own || seen.what == What::Other { Take::Nothing } else { in_git(path) }
        })?;
        sources.push((PathBuf::from(".git"), common.clone(), shared));
        if own != common {
            let mine = tree::read(&own, |path, _, _| {
                let is_link =
                    ["commondir", "gitdir", "locked"].iter().any(|n| path == Path::new(n));
                if is_link { Take::Nothing } else { in_git(path) }
            })?;
            sources.push((PathBuf::from(".git"), own, mine));
        }
    }
    let borrowed = std::fs::read_to_string(objects.join("info/alternates")).unwrap_or_default();
    for from in borrowed.lines().map(|line| objects.join(line)).filter(|from| from.is_dir()) {
        let tree =
            tree::read(
                &from,
                |path, _, _| {
                    if path == Path::new("info") { Take::Nothing } else { Take::All }
                },
            )?;
        sources.push((PathBuf::from(".git/objects"), from, tree));
    }
    Ok(sources)
}

/// A checkout's own Git folder, and the one it shares with others.
pub(crate) fn git_folders(project: &Path) -> Option<(PathBuf, PathBuf)> {
    let output = Command::new("git")
        .arg("-C")
        .arg(project)
        .args(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"])
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    let text = String::from_utf8(output.stdout).ok()?;
    let (own, common) = text.trim_end().split_once('\n')?;
    Some((own.into(), common.into()))
}

fn is_private_key(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| PRIVATE_KEYS.iter().any(|key| name.eq_ignore_ascii_case(key)))
}

/// Copies files side by side, as many at once as the computer has
/// processors. Gives those that could not be read.
fn all(
    files: &[(PathBuf, Coming)],
    hiding: &Hiding,
    before: &Path,
    work: &Path,
) -> Result<Vec<PathBuf>> {
    let clones = AtomicBool::new(true);
    let next = AtomicUsize::new(0);
    let some = || {
        let mut unread = Vec::new();
        while let Some((to, file)) = files.get(next.fetch_add(1, Ordering::Relaxed)) {
            let is_packed = to.starts_with(".git/objects");
            let hiding = (!is_packed).then_some(hiding);
            let copied = one(file, hiding, &before.join(to), &work.join(to), &clones);
            match copied {
                Ok(()) => {}
                Err(why) if is_unreadable(&why) && !is_readable(&file.from) => {
                    unread.push(to.clone());
                }
                Err(why) => {
                    next.store(files.len(), Ordering::Relaxed);
                    return Err(Error::file("Copying", &file.from)(why));
                }
            }
        }
        Ok(unread)
    };
    let threads = std::thread::available_parallelism().map_or(2, |n| n.get().min(8));
    let done: Vec<Result<Vec<PathBuf>>> = std::thread::scope(|scope| {
        let threads: Vec<_> = (0..threads).map(|_| scope.spawn(some)).collect();
        let failed = |_| Err(Error::NotHere("rv broke while it copied the project.".to_owned()));
        threads.into_iter().map(|thread| thread.join().unwrap_or_else(failed)).collect()
    });
    let mut unread = Vec::new();
    for part in done {
        unread.extend(part?);
    }
    Ok(unread)
}

fn is_unreadable(why: &io::Error) -> bool {
    matches!(why.kind(), io::ErrorKind::PermissionDenied | io::ErrorKind::NotFound)
}

fn is_readable(path: &Path) -> bool {
    File::open(path).is_ok()
}

fn one(
    file: &Coming,
    hiding: Option<&Hiding>,
    before: &Path,
    work: &Path,
    clones: &AtomicBool,
) -> io::Result<()> {
    make_parent(before)?;
    make_parent(work)?;
    if let Some(text) = &file.text {
        std::fs::write(before, text)?;
        std::fs::set_permissions(before, Permissions::from_mode(file.seen.mode | 0o600))?;
    } else {
        copy(&file.from, before, clones)?;
        // Git's objects are packed, so no value can be read in them as it is.
        if let Some(hiding) = hiding {
            hiding.sweep(before)?;
        }
    }
    let (seconds, nanos) = file.seen.written;
    let written = std::time::Duration::new(
        u64::try_from(seconds).unwrap_or(0),
        u32::try_from(nanos).unwrap_or(0),
    );
    let times = FileTimes::new().set_modified(std::time::UNIX_EPOCH + written);
    copy(before, work, clones)?;
    for side in [before, work] {
        File::open(side)?.set_times(times)?;
    }
    Ok(())
}

/// A clone where the disk can make one, which takes no room. Otherwise a
/// copy.
fn copy(from: &Path, to: &Path, clones: &AtomicBool) -> io::Result<()> {
    if clones.load(Ordering::Relaxed) {
        match reflink_copy::reflink(from, to) {
            Ok(()) => return plain_mode(to),
            Err(why) if is_unreadable(&why) => return Err(why),
            Err(_) => clones.store(false, Ordering::Relaxed),
        }
    }
    match std::fs::remove_file(to) {
        Err(why) if !tree::is_absent(&why) => return Err(why),
        _ => {}
    }
    rv_undo::copy_file(from, to)?;
    plain_mode(to)
}

/// Open to its owner, and without the bits that lend somebody's rights.
fn plain_mode(path: &Path) -> io::Result<()> {
    let mode = path.metadata()?.permissions().mode();
    let plain = mode & 0o777 | 0o600;
    if mode & 0o7777 == plain {
        return Ok(());
    }
    std::fs::set_permissions(path, Permissions::from_mode(plain))
}

fn make_parent(path: &Path) -> io::Result<()> {
    path.parent().map_or(Ok(()), private_folder)
}

pub(crate) fn private_folder(path: &Path) -> io::Result<()> {
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}

/// The disk's own time, which is what it writes on files.
fn clock(folder: &Path) -> Result<Time> {
    let path = folder.join("clock");
    let read = || {
        std::fs::write(&path, "")?;
        let seen = tree::look(&path)?.ok_or(io::ErrorKind::NotFound)?;
        std::fs::remove_file(&path)?;
        Ok(seen.touched)
    };
    read().map_err(Error::file("Writing", &path))
}
