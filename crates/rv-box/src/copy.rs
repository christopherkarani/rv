//! The project as the box gets it.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::{OsStr, OsString};
use std::fs::{File, FileTimes, Permissions};
use std::io::{self, Read as _, Write as _};
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use rv_core::{Error, Result};
use rv_keys::Loan;
use serde::{Deserialize, Serialize};

use crate::hide::{self, Hidden, Hiding};
use crate::private_key;
use crate::tree::{self, Seen, Take, Time, Tree, What};
use crate::{closed, mask};

mod history;

use history::History;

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
    /// Files that hold keys rv cannot take out. The box does not have them.
    pub left_out: Vec<PathBuf>,
    /// Files and folders rv could not read. The box does not have them.
    #[serde(default)]
    pub unread: Vec<PathBuf>,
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

/// How far a copy is, for somebody who waits for it.
#[derive(Debug, Default)]
pub struct Progress {
    found: AtomicUsize,
    /// 0 until all files are found.
    all: AtomicUsize,
    copied: AtomicUsize,
}

/// What [`Progress`] says at one moment, in files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Far {
    /// So many so far, and nobody knows how many there are.
    Found(usize),
    /// So many of so many.
    Copied(usize, usize),
}

impl Progress {
    /// How far it is at this moment.
    #[must_use]
    pub fn now(&self) -> Far {
        match self.all.load(Ordering::Relaxed) {
            0 => Far::Found(self.found.load(Ordering::Relaxed)),
            all => Far::Copied(self.copied.load(Ordering::Relaxed).min(all), all),
        }
    }
}

/// One file on its way into the copy.
struct Coming {
    from: PathBuf,
    seen: Seen,
    /// What to write in its place, for a file that holds keys.
    text: Option<Vec<u8>>,
}

impl ProjectCopy {
    /// Copies a project into `folder`, without its keys: values in `.env`
    /// files and their like become stand-ins. The keys whose service rv knows
    /// come back as loans; the others work nowhere in the box.
    ///
    /// The history is copied whole, with every key that somebody committed. So
    /// a private key that Git tracks, as the tests of many projects use, is
    /// copied too: without it, a box could only commit that it was deleted.
    ///
    /// Left out are folders that a build fills again, other checkouts of the
    /// repository inside it, sockets and devices, and what rv may not read.
    /// Links are copied as links and never followed.
    ///
    /// # Errors
    ///
    /// When the project itself or its repository cannot be read, a key cannot
    /// be taken out, or the disk is full. What was copied so far stays in `folder`.
    pub fn make(project: &Path, folder: &Path) -> Result<(Self, Vec<Loan>)> {
        Self::make_watched(project, folder, &Progress::default())
    }

    /// The same, and `progress` tells how far it is.
    ///
    /// # Errors
    ///
    /// As [`Self::make`].
    pub fn make_watched(
        project: &Path,
        folder: &Path,
        progress: &Progress,
    ) -> Result<(Self, Vec<Loan>)> {
        let project = project.canonicalize().map_err(Error::file("Reading", project))?;
        let (before, work) = (folder.join("before"), folder.join("work"));
        for made in [&before, &work] {
            private_folder(made).map_err(Error::file("Making", made))?;
        }
        let read_at = clock(folder)?;
        let mut left_out = Vec::new();
        let (tree, mut unread) = read(&project, progress)?;
        let mut trees = vec![(PathBuf::new(), project.clone(), tree)];
        trees.extend(git_elsewhere(&project)?);

        let mut hiding = Hiding::default();
        let mut folders = Vec::new();
        let mut files = BTreeMap::new();
        let mut alone = Vec::new();
        let mut plain = Vec::new();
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
                    What::File if !to.starts_with(".git") && private_key::is_one(&to, &from) => {
                        alone.push((to, Coming { from, seen, text: None }));
                    }
                    What::File => {
                        let Some(kind) = mask::kind(&to) else {
                            if !to.starts_with(".git") {
                                plain.push((from.clone(), to.clone()));
                            }
                            files.insert(to, Coming { from, seen, text: None });
                            continue;
                        };
                        match hiding.hide(&from, &to, kind) {
                            None => left_out.push(to),
                            text => _ = files.insert(to, Coming { from, seen, text }),
                        }
                    }
                    What::Other => {}
                }
            }
        }
        let tracked = tracked(&project);
        for (to, file) in alone {
            if tracked.contains(&to) {
                files.insert(to, file);
            } else {
                left_out.push(to);
            }
        }
        plain.retain(|(_, to)| !tracked.contains(to));
        for (from, to) in with_keys(&plain) {
            let kind = mask::untracked(to);
            let text = hiding.hide(from, to, kind);
            // Without a text it has a key that rv cannot take out.
            if text.is_none() {
                files.remove(to);
                left_out.push(to.clone());
            } else if let Some(file) = files.get_mut(to) {
                file.text = text;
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
        progress.all.store(files.len(), Ordering::Relaxed);
        let done = all(&files, &hiding, &tracked, [&before, &work], progress)?;
        let Done { unread: no_files, gone, swept } = done;
        if let Some(history) = history(&project) {
            history.complete(&gone, [&before, &work])?;
        }
        let is_there =
            |to: &PathBuf| !to.starts_with(".git") && !no_files.contains(to) && !gone.contains(to);
        let files = files.iter().filter(|(to, _)| is_there(to)).count();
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
        let in_shut =
            tracked.iter().filter(|name| unread.iter().any(|shut| name.starts_with(shut)));
        let is_ours = hiding.files().chain(&left_out).chain(&no_files).chain(&swept);
        let is_ours = is_ours.filter(|name| tracked.contains(*name)).chain(in_shut);
        let is_ours: BTreeSet<&PathBuf> = is_ours.collect();
        for side in [&before, &work] {
            keep_out_of_commits(side, &is_ours);
        }
        left_out.sort();
        unread.extend(no_files);
        unread.sort();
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
            unread,
            hidden: hiding.hidden,
            read_at,
            made_at: clock(folder)?,
            work_is,
        };
        Ok((copy, hiding.loans))
    }
}

/// The names of a project that go into its copy, and the folders that stay
/// out because rv may not read them. A box that found one empty would take it
/// for empty, so it does not see it. A repository without a part of it is
/// broken: that is an error.
fn read(project: &Path, progress: &Progress) -> Result<(Tree, Vec<PathBuf>)> {
    let is_elsewhere = git_is_elsewhere(project);
    let take = |path: &Path, seen: &Seen, beside: &HashSet<OsString>| {
        let take = if path == Path::new(".git") && is_elsewhere {
            Take::Nothing
        } else if path.starts_with(".git") {
            in_git(path)
        } else {
            taken(project, path, seen, |name| beside.contains(OsStr::new(name)))
        };
        if take != Take::Nothing && seen.what == What::File {
            progress.found.fetch_add(1, Ordering::Relaxed);
        }
        take
    };
    let (mut tree, shut) = tree::read_open(project, take, |path| !path.starts_with(".git"))?;
    for folder in &shut {
        tree.remove(folder);
    }
    Ok((tree, shut))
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
    let mut sources = Vec::new();
    if git_is_elsewhere(project) {
        let Some((own, common)) = git_folders(project) else { return Ok(sources) };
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
    let borrowed = history(project).map(|history| history.objects).unwrap_or_default();
    for from in borrowed.into_iter().skip(1) {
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

/// Where the objects of a project's repository are, if it has one.
fn history(project: &Path) -> Option<History> {
    let common = if git_is_elsewhere(project) {
        git_folders(project)?.1
    } else {
        Some(project.join(".git")).filter(|git| git.is_dir())?
    };
    Some(History::of(common))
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

/// What Git tracks in a project.
fn tracked(project: &Path) -> HashSet<PathBuf> {
    let output = git_in(project).args(["ls-files", "-z"]).output();
    let names = output.map(|output| output.stdout).unwrap_or_default();
    let names = names.split(|b| *b == 0).filter(|name| !name.is_empty());
    names.map(|name| PathBuf::from(OsStr::from_bytes(name))).collect()
}

/// Tells the copy's Git not to look at files that rv changed or left out. A
/// box that commits everything would otherwise commit the stand-ins, or that a
/// file is gone.
fn keep_out_of_commits(copy: &Path, files: &BTreeSet<&PathBuf>) {
    if files.is_empty() {
        return;
    }
    let mut git = git_in(copy);
    git.args(["update-index", "--skip-worktree", "-z", "--stdin"]).stdin(Stdio::piped());
    // When it fails, the commits hold stand-ins, and no key.
    let Ok(mut git) = git.stdout(Stdio::null()).stderr(Stdio::null()).spawn() else { return };
    if let Some(mut input) = git.stdin.take() {
        for file in files {
            let _ = input.write_all(&[file.as_os_str().as_bytes(), &[0]].concat());
        }
    }
    let _ = git.wait();
}

fn git_in(folder: &Path) -> Command {
    let mut git = Command::new("git");
    git.arg("-C").arg(folder).args(["-c", "core.fsmonitor=false"]).env_remove("GIT_DIR");
    git
}

/// Those of the files that have a key in them. What is no text, or too large
/// for one, has none.
fn with_keys(files: &[(PathBuf, PathBuf)]) -> Vec<&(PathBuf, PathBuf)> {
    let next = AtomicUsize::new(0);
    let some = || {
        let mut found = Vec::new();
        while let Some(file) = files.get(next.fetch_add(1, Ordering::Relaxed)) {
            let (from, to) = file;
            let has_keys = match hide::text(from) {
                Some(text) => mask::has_keys(&text, mask::untracked(to)),
                None => closed::has_keys(from),
            };
            if has_keys {
                found.push(file);
            }
        }
        found
    };
    let mut found: Vec<_> = std::thread::scope(|scope| {
        let threads: Vec<_> = (0..threads()).map(|_| scope.spawn(some)).collect();
        // A thread that broke says nothing about its files: all are read again.
        let all: Option<Vec<_>> = threads.into_iter().map(|thread| thread.join().ok()).collect();
        all.map_or_else(|| files.iter().collect(), |found| found.into_iter().flatten().collect())
    });
    // One value has one stand-in, named after the first file it is in.
    found.sort();
    found
}

fn threads() -> usize {
    std::thread::available_parallelism().map_or(2, |n| n.get().min(8))
}

/// What became of the files that were copied.
#[derive(Debug, Default)]
struct Done {
    /// They could not be read.
    unread: Vec<PathBuf>,
    /// They were deleted between the reading and the copying.
    gone: Vec<PathBuf>,
    /// A value of a key file was in them.
    swept: Vec<PathBuf>,
}

/// Copies files side by side, as many at once as the computer has
/// processors.
fn all(
    files: &[(PathBuf, Coming)],
    hiding: &Hiding,
    tracked: &HashSet<PathBuf>,
    [before, work]: [&Path; 2],
    progress: &Progress,
) -> Result<Done> {
    let clones = AtomicBool::new(true);
    let next = AtomicUsize::new(0);
    let some = || {
        let mut done = Done::default();
        while let Some((to, file)) = files.get(next.fetch_add(1, Ordering::Relaxed)) {
            let is_packed = to.starts_with(".git/objects");
            let hiding = (!is_packed).then(|| (hiding, tracked.contains(to)));
            let sides = [before.join(to), work.join(to)];
            let mut copied = one(file, hiding, &sides[0], &sides[1], &clones);
            for _ in 0..3 {
                if !copied.as_ref().is_err_and(tree::is_absent) {
                    break;
                }
                for side in &sides {
                    history::remove(side).map_err(Error::file("Copying", side))?;
                }
                if history::is_gone(&file.from) {
                    break;
                }
                // Gone, and there again: a program wrote it anew.
                copied = one(file, hiding, &sides[0], &sides[1], &clones);
            }
            progress.copied.fetch_add(1, Ordering::Relaxed);
            match copied {
                Ok(false) => {}
                Ok(true) => done.swept.push(to.clone()),
                Err(why) if tree::is_absent(&why) => done.gone.push(to.clone()),
                Err(why) if is_unreadable(&why) && !is_readable(&file.from) => {
                    done.unread.push(to.clone());
                }
                Err(why) => {
                    next.store(files.len(), Ordering::Relaxed);
                    return Err(Error::file("Copying", &file.from)(why));
                }
            }
        }
        Ok(done)
    };
    let parts: Vec<Result<Done>> = std::thread::scope(|scope| {
        let threads: Vec<_> = (0..threads()).map(|_| scope.spawn(some)).collect();
        let failed = |_| Err(Error::NotHere("rv broke while it copied the project.".to_owned()));
        threads.into_iter().map(|thread| thread.join().unwrap_or_else(failed)).collect()
    });
    let mut done = Done::default();
    for part in parts {
        let part = part?;
        done.unread.extend(part.unread);
        done.gone.extend(part.gone);
        done.swept.extend(part.swept);
    }
    Ok(done)
}

fn is_unreadable(why: &io::Error) -> bool {
    tree::is_shut(why) || why.kind() == io::ErrorKind::NotFound
}

/// A file that waits in somebody's cloud opens, and then has nothing to read.
fn is_readable(path: &Path) -> bool {
    File::open(path).and_then(|mut file| file.read(&mut [0])).is_ok()
}

/// Copies one file twice. `true` when rv took a key's value out of it. `hiding`
/// is with whether Git tracks the file.
fn one(
    file: &Coming,
    hiding: Option<(&Hiding, bool)>,
    before: &Path,
    work: &Path,
    clones: &AtomicBool,
) -> io::Result<bool> {
    let mut is_swept = false;
    make_parent(before)?;
    make_parent(work)?;
    if let Some(text) = &file.text {
        std::fs::write(before, text)?;
        std::fs::set_permissions(before, Permissions::from_mode(file.seen.mode | 0o600))?;
    } else {
        copy(&file.from, before, clones)?;
    }
    // Git's objects are packed, so no value can be read in them as it is.
    if let Some((hiding, is_tracked)) = hiding {
        is_swept = hiding.sweep(before, is_tracked)?;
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
    Ok(is_swept)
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
