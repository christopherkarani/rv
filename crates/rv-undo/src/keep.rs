//! Copies what a command would take away into the copy's folder.

mod first;
mod in_case;
mod whole;

use std::collections::{HashMap, HashSet};
use std::ffi::{OsStr, OsString};
use std::fs::{DirBuilder, File, Metadata};
use std::io::{self, BufWriter, Write as _};
use std::os::fd::{AsFd as _, BorrowedFd, OwnedFd};
use std::os::unix::fs::{DirBuilderExt as _, FileTypeExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use rustix::fs::AtFlags;
use rv_core::{Error, Result};

use crate::contents::{FILE, FILES, Is, Item, Kept, Looks};
use crate::find::{self, Limits};
use crate::key_files::is_key_file;
use crate::missing::{Missing, Why};
use crate::{Budget, KeptFile, KeptGit, KeptReference, Kind, List, Loss, files, losses};

/// Free space that rv leaves on a disk: this much, or a twentieth of a small
/// one.
const LEAVE_FREE: u64 = 1024 * 1024 * 1024;
/// A folder that a tool fills again by itself is kept only up to this size, so
/// that `rm -rf node_modules` stays quick.
const REBUILT_ENTRIES: usize = 12_500;
const REBUILT_BYTES: u64 = 128 * 1024 * 1024;
/// How many files may be looked at for a copy in case.
const IN_CASE_ENTRIES: usize = 50_000;

/// How many files are copied at once. More gain nothing on a Mac.
const AT_ONCE: usize = 4;
/// How many files wait until they are copied at once, and how many are not
/// worth it.
const BATCH: usize = 1024;
const FEW: usize = 32;

/// What the command does to a path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fate {
    Deleted,
    Changed,
}

/// A folder whose copying waits until everything else is kept.
struct Later {
    of: usize,
    at: PathBuf,
    path: PathBuf,
    meta: Metadata,
}

/// A file whose copying waits for others like it.
struct Waiting {
    of: usize,
    at: PathBuf,
    path: PathBuf,
    meta: Metadata,
    /// Whether its disk makes clones.
    clones: bool,
    /// Where it is in `files/` when its folder was copied in one go.
    within: Option<PathBuf>,
}

/// What became of a [`Waiting`] file.
enum Copied {
    Yes {
        kept: Kept,
        looks: Looks,
        /// Its size on the disk.
        taken: u64,
        /// It was written to meanwhile.
        changed: bool,
    },
    /// Nothing was made. Copying it by itself will say why.
    No,
    /// There was no time left.
    Late,
}

/// One copy while it is made.
pub(crate) struct Keeping {
    /// `undo/<id>`, made when the first thing is kept.
    folder: PathBuf,
    /// The list of what is in it, and its folder `files/`.
    open: Option<(BufWriter<File>, OwnedFd)>,
    pub(crate) budget: Budget,
    pub(crate) limits: Limits,
    bytes_left: u64,
    /// The disk has less room than rv may use.
    is_disk_short: bool,
    pub(crate) home: Option<PathBuf>,
    /// Where the command runs. Files in the system's temporary folders are
    /// kept only when they are in here.
    pub(crate) project: Option<PathBuf>,
    pub(crate) files: Vec<KeptFile>,
    pub(crate) references: Vec<KeptReference>,
    pub(crate) git: Vec<KeptGit>,
    pub(crate) missing: Missing,
    /// The size of all files in the copy.
    pub(crate) bytes: u64,
    numbered: u32,
    /// How many folders were copied in one go, and how often that failed.
    whole_folders: u32,
    not_whole: u8,
    /// What is in the copy: single paths, and folders with all they hold.
    seen: HashSet<PathBuf>,
    whole: HashSet<PathBuf>,
    /// Folders of which only a part is in it yet, with their place in `files`,
    /// and that part.
    begun: HashMap<PathBuf, usize>,
    first: HashSet<PathBuf>,
    /// Files with more than one name, by their number on the disk.
    several_names: HashMap<(u64, u64), Option<u32>>,
    folders: HashMap<PathBuf, Option<PathBuf>>,
    /// Whether files of a disk can be cloned, and how often it failed.
    clones: HashMap<u64, (bool, u8)>,
    /// rv's own folders, which are never copied.
    own: Vec<(u64, u64)>,
    later: Vec<Later>,
    /// Plain files of a folder, on their way to be copied several at once.
    batch: Vec<Waiting>,
    /// What the command gives another name, and whether that took the place of
    /// anything.
    moved: Vec<PathBuf>,
    moved_onto: bool,
    /// What the command leaves alone in the folders it deletes from.
    pub(crate) stays: HashSet<PathBuf>,
    /// Whether it leaves other Git projects in them alone.
    pub(crate) skips_projects: bool,
    /// Whether Git throws away what is copied now. Then it was somebody's work,
    /// in a temporary folder too.
    is_by_git: bool,
    /// Whether what is copied now is only kept in case.
    in_case: bool,
    /// The `.git` folders in there.
    gits: Vec<PathBuf>,
    /// Set when the disk is full, or time or room ran out for good.
    over: Option<Why>,
}

impl Keeping {
    pub(crate) fn new(store: &Path, id: &str, budget: Budget) -> Self {
        let mut own: Vec<&Path> = vec![store];
        own.extend(
            store
                .parent()
                .filter(|p| p.file_name().is_some_and(|n| n == rv_core::paths::ROOT_NAME)),
        );
        let number = |p: &Path| p.metadata().ok().map(|m| (m.dev(), m.ino()));
        Self {
            folder: store.join(id),
            open: None,
            budget,
            limits: Limits { deadline: Instant::now() + budget.time, names: budget.entries },
            bytes_left: budget.bytes,
            is_disk_short: false,
            home: None,
            project: None,
            files: Vec::new(),
            references: Vec::new(),
            git: Vec::new(),
            missing: Missing::default(),
            bytes: 0,
            numbered: 0,
            whole_folders: 0,
            not_whole: 0,
            seen: HashSet::new(),
            whole: HashSet::new(),
            begun: HashMap::new(),
            first: HashSet::new(),
            several_names: HashMap::new(),
            folders: HashMap::new(),
            clones: HashMap::new(),
            own: own.into_iter().filter_map(number).collect(),
            later: Vec::new(),
            batch: Vec::new(),
            moved: Vec::new(),
            moved_onto: false,
            stays: HashSet::new(),
            skips_projects: false,
            is_by_git: false,
            in_case: false,
            gits: Vec::new(),
            over: None,
        }
    }

    /// Whether there is anything a person could put back.
    pub(crate) fn is_empty(&self) -> bool {
        self.files.is_empty() && self.references.is_empty() && self.git.is_empty()
    }

    /// Keeps one loss.
    pub(crate) fn loss(&mut self, loss: &Loss) -> Result<()> {
        match loss {
            Loss::Paths(paths) => self.deleted(paths),
            Loss::Exactly(paths) => {
                paths.iter().try_for_each(|path| self.take(path, Fate::Deleted, None))
            }
            Loss::Onto { at, from, moves } => {
                for at in find::matches(at, &mut self.limits) {
                    self.onto(&at, from, *moves)?;
                }
                Ok(())
            }
            Loss::Listed { list, kind, into } => {
                for path in self.listed(list, *kind, into) {
                    self.write_over(&path)?;
                }
                Ok(())
            }
            Loss::New(paths) => paths.iter().try_for_each(|path| self.new_file(path)),
            Loss::Uncommitted { within, only, to } => {
                self.is_by_git = true;
                let done = self.uncommitted(within, only.as_deref(), to);
                self.is_by_git = false;
                done
            }
            Loss::Unknown { within, only, which, folders, projects } => {
                self.is_by_git = true;
                let done = self.unknown(within, only, *which, *folders, *projects);
                self.is_by_git = false;
                done
            }
            Loss::References { within, names } => {
                self.names_lost(within, names);
                Ok(())
            }
            Loss::Worktree(path) => self.worktree(path),
        }
    }

    pub(crate) fn deleted(&mut self, patterns: &[PathBuf]) -> Result<()> {
        for pattern in patterns {
            for path in find::matches(pattern, &mut self.limits) {
                self.take(&path, Fate::Deleted, None)?;
            }
        }
        Ok(())
    }

    // What a write lands on.

    fn onto(&mut self, at: &Path, from: &[PathBuf], moves: bool) -> Result<()> {
        let Ok(there) = at.symlink_metadata() else { return Ok(()) };
        let before = self.files.len();
        if !at.is_dir() {
            self.write_over(at)?;
        } else if from.is_empty() {
            self.take(&at.canonicalize().unwrap_or_else(|_| at.to_owned()), Fate::Changed, None)?;
        } else {
            // `ln -sfn` and `mv` replace the link itself.
            if there.is_symlink() {
                self.take(at, Fate::Changed, None)?;
            }
            for source in
                from.iter().flat_map(|s| find::matches(s, &mut self.limits)).collect::<Vec<_>>()
            {
                self.lay(&source, at)?;
            }
        }
        if moves {
            self.moved.extend_from_slice(from);
            self.moved_onto |= self.files.len() > before;
        }
        Ok(())
    }

    /// Something is written over a file: the file, and the link when it is
    /// reached through one.
    fn write_over(&mut self, path: &Path) -> Result<()> {
        let Ok(there) = path.symlink_metadata() else { return Ok(()) };
        if there.is_symlink() {
            self.take(path, Fate::Changed, None)?;
            let Ok(real) = path.canonicalize() else { return Ok(()) };
            if real.is_file() {
                self.take(&real, Fate::Changed, None)?;
            }
        } else if there.is_file() && there.len() > 0 {
            self.take(path, Fate::Changed, None)?;
        }
        Ok(())
    }

    /// `source` lands in `folder` under its own name; its contents may land
    /// there too when it is written with a `/` at its end.
    fn lay(&mut self, source: &Path, folder: &Path) -> Result<()> {
        use std::os::unix::ffi::OsStrExt as _;
        let contents = source.as_os_str().as_bytes().ends_with(b"/");
        let real = source.canonicalize().unwrap_or_else(|_| source.to_owned());
        if let Some(name) = source.file_name().or_else(|| real.file_name()) {
            let own = folder.join(name);
            if !own.is_dir() {
                self.write_over(&own)?;
            } else if real.is_dir() {
                self.overlay(&real, &own)?;
            } else if !source.exists() {
                // From another computer: rv cannot tell what is in it.
                self.take(&own, Fate::Changed, None)?;
            }
        }
        if contents && real.is_dir() { self.overlay(&real, folder) } else { Ok(()) }
    }

    /// Every file in `folder` that `source` has another version of.
    fn overlay(&mut self, source: &Path, folder: &Path) -> Result<()> {
        let mut waiting = vec![(source.to_owned(), folder.to_owned())];
        while let Some((source, folder)) = waiting.pop() {
            let Ok(entries) = source.read_dir() else { continue };
            for entry in entries.flatten() {
                if !self.limits.one_more() {
                    self.missing.add(&folder, Why::TooMany, 0);
                    return Ok(());
                }
                let (new, old) = (entry.path(), folder.join(entry.file_name()));
                let Ok(there) = old.symlink_metadata() else { continue };
                if there.is_dir() {
                    if entry.file_type().is_ok_and(|t| t.is_dir()) && !find::is_rebuilt(&old) {
                        waiting.push((new, old));
                    }
                } else if !entry.metadata().is_ok_and(|m| is_unchanged(&m, &there)) {
                    self.write_over(&old)?;
                }
            }
        }
        Ok(())
    }

    /// The files an archive or a patch names, below `into`.
    fn listed(&mut self, list: &Path, kind: List, into: &Path) -> Vec<PathBuf> {
        if !list.is_file() || !into.is_dir() {
            return Vec::new();
        }
        if kind == List::Patch {
            const MOST: u64 = 32 * 1024 * 1024;
            let text = list
                .metadata()
                .ok()
                .filter(|m| m.len() < MOST)
                .and_then(|_| std::fs::read(list).ok());
            return losses::find_in_patch(&text.unwrap_or_default(), into);
        }
        let mut command = match kind {
            List::Zip => Command::new("unzip"),
            _ => Command::new("tar"),
        };
        command.arg(if kind == List::Zip { "-Z1" } else { "-tf" }).arg(list);
        command.env_clear().env("PATH", "/usr/bin:/bin").env("LC_ALL", "C");
        let Some(names) = crate::git::ask(&mut command, None, self.limits.deadline).ok() else {
            self.missing.say(format!("rv could not read what is in {}.", list.display()));
            return Vec::new();
        };
        let mut found = Vec::new();
        for name in names.split(|b| *b == b'\n').filter(|n| !n.is_empty() && !n.ends_with(b"/")) {
            use std::os::unix::ffi::OsStrExt as _;
            let mut rest = Path::new(std::ffi::OsStr::from_bytes(name)).components();
            // How many folders the command takes off is not looked at; every
            // way to read the name is tried.
            for _ in 0..3 {
                let path = into.join(rest.as_path());
                if path.symlink_metadata().is_ok_and(|m| !m.is_dir()) {
                    found.push(path);
                }
                rest.next();
            }
        }
        found
    }

    // Taking one path into the copy.

    /// Keeps what is at a path: a file, a link, or a folder with all it holds.
    pub(crate) fn take(&mut self, path: &Path, fate: Fate, of_git: Option<usize>) -> Result<()> {
        let Some(path) = self.place(path) else { return Ok(()) };
        let Ok(meta) = path.symlink_metadata() else { return Ok(()) };
        if self.is_kept(&path) || self.is_temporary(&path) {
            return Ok(());
        }
        if fate == Fate::Changed && !meta.is_dir() && is_key_file(&path) {
            self.missing.add(&path, Why::HoldsKeys, 0);
            return Ok(());
        }
        let kind = if meta.is_dir() {
            Kind::Folder
        } else if meta.is_symlink() {
            Kind::Link
        } else {
            Kind::File
        };
        let begun = self.begun.remove(&path);
        let of = begun.unwrap_or(self.files.len());
        if begun.is_none() {
            self.files.push(KeptFile {
                was_at: path.clone(),
                kind,
                entries: 0,
                folders: 0,
                new: 0,
                of_git,
                only: None,
            });
        }
        self.seen.insert(path.clone());
        if kind == Kind::Folder {
            self.whole.insert(path.clone());
            if self.first.contains(&path) {
                return Ok(());
            }
            if find::is_rebuilt(&path) {
                self.later.push(Later { of, at: PathBuf::new(), path, meta });
            } else {
                self.folder(of, PathBuf::new(), path, meta)?;
            }
        } else {
            self.one(of, PathBuf::new(), &path, &meta)?;
        }
        // Nothing of it could be kept, which `missing` says.
        let waits = self.later.iter().any(|later| later.of == of);
        let is_empty = self.files.get(of).is_some_and(|file| file.entries == 0);
        // Folders that were begun may stand behind it.
        if is_empty && !waits && of + 1 == self.files.len() {
            self.files.pop();
        }
        Ok(())
    }

    /// Notes a file that is not there yet, and the folders on its way that
    /// are not. One that is there is kept.
    pub(crate) fn new_file(&mut self, path: &Path) -> Result<()> {
        if path.symlink_metadata().is_ok() {
            return self.take(path, Fate::Changed, None);
        }
        let mut missing = vec![(path.to_owned(), Is::NoFile)];
        while let Some(above) = missing.last().and_then(|(p, _)| p.parent())
            && above.symlink_metadata().is_err()
        {
            missing.push((above.to_owned(), Is::NoFolder));
        }
        // The outermost folder that is there tells where all of them are.
        let Some((outer, _)) = missing.last().cloned() else { return Ok(()) };
        let Some(above) = outer.parent() else { return Ok(()) };
        if !above.is_dir() {
            // A file is in the way of the folder that is to come.
            self.take(above, Fate::Deleted, None)?;
        }
        let there = above.canonicalize();
        let Ok(there) = there else { return Ok(()) };
        let Some(base) = outer.parent().map(Path::to_owned) else { return Ok(()) };
        for (path, is) in missing.into_iter().rev() {
            let Ok(below) = path.strip_prefix(&base) else { continue };
            self.nothing(there.join(below), is)?;
        }
        Ok(())
    }

    fn nothing(&mut self, path: PathBuf, is: Is) -> Result<()> {
        if self.seen.insert(path.clone()) {
            let of = self.files.len();
            let is_file = matches!(is, Is::NoFile);
            self.files.push(KeptFile {
                was_at: path,
                kind: Kind::Nothing,
                entries: 1,
                folders: u64::from(!is_file),
                new: u64::from(is_file),
                of_git: None,
                only: None,
            });
            self.write(&Item { of, at: PathBuf::new(), is })?;
        }
        Ok(())
    }

    /// For `rv undo`: notes that something is missing now, or a folder without
    /// what is in it. `of` is the entry it belongs to, when there is one.
    pub(crate) fn note(
        &mut self,
        of: Option<usize>,
        was_at: &Path,
        at: &Path,
        is: Is,
        of_git: Option<usize>,
    ) -> Result<usize> {
        let of = of.unwrap_or_else(|| {
            let was_at = was_at.to_owned();
            self.files.push(KeptFile {
                was_at,
                kind: Kind::Nothing,
                entries: 0,
                folders: 0,
                new: 0,
                of_git,
                only: None,
            });
            self.files.len() - 1
        });
        if let Some(file) = self.files.get_mut(of) {
            match is {
                Is::Folder { .. } => {
                    file.kind = Kind::Folder;
                    file.folders += 1;
                }
                Is::NoFile => file.new += 1,
                // It counts among the entries, and is no file.
                Is::NoFolder => file.folders += 1,
                _ => {}
            }
        }
        self.count(of);
        self.write(&Item { of, at: at.to_owned(), is })?;
        Ok(of)
    }

    /// The path with the links in its folder resolved. `None` when that folder
    /// is not there.
    pub(crate) fn place(&mut self, path: &Path) -> Option<PathBuf> {
        let Some(name) = path.file_name() else { return path.canonicalize().ok() };
        let folder = path.parent()?;
        if !self.folders.contains_key(folder) {
            self.folders.insert(folder.to_owned(), folder.canonicalize().ok());
        }
        Some(self.folders.get(folder)?.as_ref()?.join(name))
    }

    fn is_kept(&self, path: &Path) -> bool {
        self.seen.contains(path) || path.ancestors().skip(1).any(|a| self.whole.contains(a))
    }

    /// Files come and go by themselves in the system's temporary folders. They
    /// count only when the agent works there, or keeps them in Git.
    fn is_temporary(&self, path: &Path) -> bool {
        const TEMPORARY: [&str; 6] = [
            "/tmp",
            "/private/tmp",
            "/var/tmp",
            "/private/var/tmp",
            "/var/folders",
            "/private/var/folders",
        ];
        !self.is_by_git
            && self.project.as_ref().is_some_and(|project| !path.starts_with(project))
            && TEMPORARY.iter().any(|t| path.starts_with(t) && path != Path::new(t))
    }

    // Copying.

    /// Copies what waited: files that move onto others, and folders that a
    /// tool can fill again.
    pub(crate) fn rest(&mut self) -> Result<()> {
        // Undo gives the old file its name back. What was moved there needs
        // its own again.
        let moved = if self.moved_onto { std::mem::take(&mut self.moved) } else { Vec::new() };
        for source in &moved {
            for source in find::matches(source, &mut self.limits) {
                self.take(&source, Fate::Changed, None)?;
            }
        }
        let all = self.hurry();
        for later in std::mem::take(&mut self.later) {
            let Later { of, at, path, meta } = later;
            if self.fits(&path) {
                self.folder(of, at, path, meta)?;
            } else {
                self.missing.add(&path, Why::Rebuilt, 0);
            }
        }
        self.limits.deadline = all;
        if self.files.iter().all(|file| file.entries == 0) {
            self.files.clear();
        }
        if self.over.is_none() && !self.limits.one_more() {
            self.missing
                .say("rv could not look for every file that this command names.".to_owned());
        }
        Ok(())
    }

    /// Leaves only [`Budget::quick`] from now on, and gives the deadline that
    /// held before.
    fn hurry(&mut self) -> Instant {
        let all = self.limits.deadline;
        self.limits.deadline = all.min(Instant::now() + self.budget.quick);
        all
    }

    /// Whether a folder that can be filled again is small enough to keep.
    fn fits(&mut self, folder: &Path) -> bool {
        let clones = folder
            .metadata()
            .is_ok_and(|m| self.clones.get(&m.dev()).is_some_and(|(works, _)| *works));
        let mut most = Limits { names: REBUILT_ENTRIES.min(self.limits.names), ..self.limits };
        if self.budget.is_unlimited() {
            most = self.limits;
        }
        let mut bytes = 0;
        let mut waiting = vec![folder.to_owned()];
        while let Some(folder) = waiting.pop() {
            let Ok(entries) = folder.read_dir() else { continue };
            for entry in entries.flatten() {
                if !most.one_more() {
                    return false;
                }
                let Ok(meta) = entry.metadata() else { continue };
                if meta.is_dir() {
                    waiting.push(entry.path());
                } else {
                    bytes += files::taken(&meta);
                }
            }
        }
        clones || bytes <= REBUILT_BYTES.max(self.budget.bytes / 8).min(self.bytes_left)
    }

    /// Keeps a folder and all it holds.
    fn folder(&mut self, of: usize, at: PathBuf, path: PathBuf, meta: Metadata) -> Result<()> {
        let walked = self.walk(of, at, path, meta);
        self.copy_batch().and(walked)
    }

    fn walk(&mut self, of: usize, at: PathBuf, path: PathBuf, meta: Metadata) -> Result<()> {
        let plain = self.plain_folders(&path, &meta);
        // What a tool makes again waits, but not when it is all there is.
        let is_rebuilt = find::is_rebuilt(&path);
        let mut waiting = vec![(at, path, meta, None)];
        while let Some((at, path, meta, within)) = waiting.pop() {
            if self.own.contains(&(meta.dev(), meta.ino()))
                || (self.skips_projects && path.join(".git").exists())
            {
                continue;
            }
            let entries = match path.read_dir() {
                Ok(entries) => entries,
                Err(_) => {
                    self.missing.add(&path, Why::Unreadable, 0);
                    continue;
                }
            };
            if !self.goes_on(of) {
                return Ok(());
            }
            let (whole, within) = match within {
                None => {
                    let whole = self.whole(&path, &meta, &plain)?;
                    (whole.clone().map(Kept::Within), whole)
                }
                within => (None, within),
            };
            self.write(&Item {
                of,
                at: at.clone(),
                is: Is::Folder { looks: Looks::of(&path, &meta), whole },
            })?;
            self.count(of);
            if let Some(file) = self.files.get_mut(of) {
                file.folders += 1;
            }
            for entry in entries.flatten() {
                let (path, name): (PathBuf, OsString) = (entry.path(), entry.file_name());
                let Ok(meta) = entry.metadata() else { continue };
                let is_kept =
                    self.first.contains(&path) || (self.in_case && self.is_not_for(&path, &meta));
                if is_kept || self.stays.contains(&path) {
                    continue;
                }
                let within = within.as_ref().map(|within| within.join(&name));
                let at = at.join(name);
                if !meta.is_dir() {
                    let goes_on = if self.is_everyday(&meta) {
                        self.beside_others(of, at, path, meta, within)?
                    } else {
                        self.one(of, at, &path, &meta)?
                    };
                    if !goes_on {
                        return Ok(());
                    }
                } else if !is_rebuilt && find::is_rebuilt(&path) {
                    self.later.push(Later { of, at, path, meta });
                } else {
                    waiting.push((at, path, meta, within));
                }
            }
        }
        Ok(())
    }

    /// Whether there is room and time for one more file. Otherwise says that
    /// the rest of an entry is missing.
    fn goes_on(&mut self, of: usize) -> bool {
        if self.over.is_none() && self.limits.one_more() {
            return true;
        }
        let why = if self.limits.names == 0 { Why::TooMany } else { Why::TooSlow };
        let why = *self.over.get_or_insert(why);
        if let Some(file) = self.files.get(of) {
            let partly = file.entries > 0 || self.batch.iter().any(|one| one.of == of);
            self.missing.add_rest(&file.was_at, why, partly);
        }
        false
    }

    fn count(&mut self, of: usize) {
        if let Some(file) = self.files.get_mut(of) {
            file.entries += 1;
        }
    }

    /// Whether a file can be copied beside others: it has one name, and is not
    /// large or on a disk that makes clones.
    fn is_everyday(&self, meta: &Metadata) -> bool {
        // What a disk can do shows with the first of its files.
        let (clones, failed) = self.clones.get(&meta.dev()).copied().unwrap_or_default();
        let is_small = meta.len() <= files::SMALL && files::taken(meta) <= self.bytes_left;
        meta.is_file()
            && meta.nlink() == 1
            && meta.len() > 0
            && (clones || (failed > 1 && is_small))
    }

    /// Puts an everyday file into the batch, and copies the batch when it is
    /// full. `false` when nothing more can be kept.
    fn beside_others(
        &mut self,
        of: usize,
        at: PathBuf,
        path: PathBuf,
        meta: Metadata,
        within: Option<PathBuf>,
    ) -> Result<bool> {
        if !self.goes_on(of) {
            return Ok(false);
        }
        let clones = self.clones.get(&meta.dev()).is_some_and(|(works, _)| *works);
        if !clones {
            self.bytes_left -= files::taken(&meta);
        }
        self.batch.push(Waiting { of, at, path, meta, clones, within });
        if self.batch.len() == BATCH {
            self.copy_batch()?;
        }
        Ok(self.over.is_none())
    }

    /// Copies the files of the batch, several at once.
    fn copy_batch(&mut self) -> Result<()> {
        let batch = std::mem::take(&mut self.batch);
        if batch.is_empty() {
            return Ok(());
        }
        self.open_folder()?;
        let first = self.numbered + 1;
        self.numbered += u32::try_from(batch.len()).unwrap_or(u32::MAX - self.numbered);
        let files = self.folder.join(FILES);
        let done = match &self.open {
            Some((_, folder)) => {
                copy_all(&batch, first, (folder.as_fd(), &files), self.limits.deadline)
            }
            None => Vec::new(),
        };
        let mut done = done.into_iter();
        for one in batch {
            let Waiting { of, at, path, meta, clones, .. } = one;
            match done.next().unwrap_or(Copied::No) {
                Copied::Yes { kept, looks, taken, changed } => {
                    self.bytes += taken;
                    if changed {
                        self.missing.add(&path, Why::ChangedMeanwhile, 0);
                    }
                    let is = Is::File { looks, kept: Some(kept), inode: None };
                    self.write(&Item { of, at, is })?;
                    self.count(of);
                    continue;
                }
                Copied::Late => _ = self.over.get_or_insert(Why::TooSlow),
                Copied::No => {}
            }
            if !clones {
                self.bytes_left += files::taken(&meta);
            }
            if let Some(why @ (Why::TooSlow | Why::DiskFull)) = self.over {
                if let Some(file) = self.files.get(of) {
                    self.missing.add_rest(&file.was_at, why, file.entries > 0);
                }
            } else {
                self.file(of, at, &path, &meta)?;
            }
        }
        Ok(())
    }

    /// Copies one file or link. `false` when nothing more can be kept.
    fn one(&mut self, of: usize, at: PathBuf, path: &Path, meta: &Metadata) -> Result<bool> {
        if !self.goes_on(of) {
            return Ok(false);
        }
        let kind = meta.file_type();
        if kind.is_symlink() {
            if let Ok(to) = path.read_link() {
                self.write(&Item { of, at, is: Is::Link { to } })?;
                self.count(of);
            }
            return Ok(true);
        }
        if kind.is_socket() || kind.is_fifo() || kind.is_block_device() || kind.is_char_device() {
            self.missing.add(path, Why::NotAFile, 0);
            return Ok(true);
        }
        self.file(of, at, path, meta)
    }

    fn file(&mut self, of: usize, at: PathBuf, path: &Path, meta: &Metadata) -> Result<bool> {
        let number = (meta.dev(), meta.ino());
        let kept = match self.several_names.get(&number) {
            Some(kept) => *kept,
            None => match self.copy(path, meta)? {
                Ok(kept) => kept,
                Err(why) => {
                    self.missing.add(path, why, meta.len());
                    // A full disk stays full.
                    if matches!(why, Why::DiskFull | Why::TooSlow) {
                        self.over = Some(why);
                    }
                    return Ok(self.over.is_none());
                }
            },
        };
        let inode = (meta.nlink() > 1).then_some(number);
        if inode.is_some() {
            self.several_names.insert(number, kept);
        }
        let kept = kept.map(Kept::Number);
        self.write(&Item { of, at, is: Is::File { looks: Looks::of(path, meta), kept, inode } })?;
        self.count(of);
        Ok(true)
    }

    /// Copies a file's contents and gives the number they are kept under.
    /// The inner error is why this one file is missing; the outer one is rv's
    /// own folder failing.
    fn copy(&mut self, path: &Path, listed: &Metadata) -> Result<Result<Option<u32>, Why>> {
        let Ok(from) = files::open(path) else { return Ok(Err(Why::Unreadable)) };
        let Ok(meta) = from.metadata() else { return Ok(Err(Why::Unreadable)) };
        if !meta.is_file() || meta.ino() != listed.ino() {
            return Ok(Err(Why::ChangedMeanwhile));
        }
        if meta.len() == 0 {
            return Ok(Ok(None));
        }
        self.open_folder()?;
        let number = self.numbered + 1;
        let name = OsString::from(number.to_string());
        let is_clone = self.cloned(&from, &meta, &name);
        if !is_clone {
            let size = files::taken(&meta);
            if size > self.bytes_left {
                // One that never fits is too big, however full the disk is.
                let is_full = self.is_disk_short && size <= self.budget.bytes;
                return Ok(Err(if is_full { Why::DiskFull } else { Why::TooBig }));
            }
            let Some((_, folder)) = &self.open else { return Ok(Err(Why::Unreadable)) };
            let copied = files::create(folder.as_fd(), &name)
                .and_then(|made| files::copy(&from, &meta, &made, self.limits.deadline));
            if let Err(e) = copied {
                let _ = rustix::fs::unlinkat(folder, &name, AtFlags::empty());
                return Ok(Err(match e.kind() {
                    io::ErrorKind::TimedOut => Why::TooSlow,
                    io::ErrorKind::StorageFull | io::ErrorKind::QuotaExceeded => Why::DiskFull,
                    _ => Why::Unreadable,
                }));
            }
            self.bytes_left -= size;
        }
        self.numbered = number;
        self.bytes += files::taken(&meta);
        if !is_clone && !is_still(&from, &meta) {
            self.missing.add(path, Why::ChangedMeanwhile, 0);
        }
        Ok(Ok(Some(number)))
    }

    /// Tries to clone, until it is clear that this disk cannot.
    fn cloned(&mut self, from: &File, meta: &Metadata, name: &OsStr) -> bool {
        let (works, failed) = self.clones.get(&meta.dev()).copied().unwrap_or_default();
        if !works && failed > 1 {
            return false;
        }
        let Some((_, folder)) = &self.open else { return false };
        let cloned = files::clone(from, folder.as_fd(), name).is_ok();
        let state = if cloned { (true, 0) } else { (works, failed.saturating_add(1)) };
        self.clones.insert(meta.dev(), state);
        cloned
    }

    // rv's own folder.

    /// Makes the copy's folder, once.
    fn open_folder(&mut self) -> Result<()> {
        if self.open.is_some() {
            return Ok(());
        }
        let files = self.folder.join(FILES);
        for folder in [&self.folder, &files] {
            DirBuilder::new().mode(0o700).create(folder).map_err(Error::file("Making", folder))?;
        }
        if let Some((free, leave)) = free(&self.folder) {
            let room = free.saturating_sub(leave);
            self.is_disk_short = room < self.bytes_left;
            self.bytes_left = self.bytes_left.min(room);
        }
        let folder = File::open(&files).map_err(Error::file("Opening", &files))?;
        let list = self.folder.join(FILE);
        let above = File::open(&self.folder).map_err(Error::file("Opening", &self.folder))?;
        let file = files::create(above.as_fd(), OsStr::new(FILE))
            .map_err(Error::file("Writing", &list))?;
        self.open = Some((BufWriter::with_capacity(1 << 16, file), folder.into()));
        Ok(())
    }

    fn write(&mut self, item: &Item) -> Result<()> {
        self.open_folder()?;
        let path = self.folder.join(FILE);
        let Some((contents, _)) = &mut self.open else { return Ok(()) };
        serde_json::to_writer(&mut *contents, item)
            .map_err(io::Error::from)
            .and_then(|()| contents.write_all(b"\n"))
            .map_err(Error::file("Writing", &path))
    }

    /// Ends the list. Everything but `copy.json` is on the disk then.
    pub(crate) fn close(&mut self) -> Result<()> {
        self.open_folder()?;
        let path = self.folder.join(FILE);
        match self.open.as_mut().map(|(contents, _)| contents.flush()) {
            Some(Err(e)) => Err(Error::file("Writing", &path)(e)),
            _ => Ok(()),
        }
    }

    /// Copies a file of Git's own into the copy without listing it.
    pub(crate) fn aside(&mut self, path: &Path) -> Result<Option<u32>> {
        let Ok(meta) = path.metadata() else { return Ok(None) };
        Ok(self.copy(path, &meta)?.unwrap_or(None))
    }
}

/// Copies files into a folder under the numbers from `first` on, and says for
/// each what became of it, in their order.
fn copy_all(
    batch: &[Waiting],
    first: u32,
    folder: (BorrowedFd<'_>, &Path),
    deadline: Instant,
) -> Vec<Copied> {
    let part = |(first, part): (u32, &[Waiting])| -> Vec<Copied> {
        (first..).zip(part).map(|(number, one)| copy_one(one, number, folder, deadline)).collect()
    };
    if batch.len() < FEW {
        return part((first, batch));
    }
    let size = batch.len().div_ceil(AT_ONCE);
    let numbers = (first..).step_by(size);
    std::thread::scope(|scope| {
        let workers: Vec<_> = numbers
            .zip(batch.chunks(size))
            .map(|(first, files)| {
                let worker =
                    std::thread::Builder::new().spawn_scoped(scope, move || part((first, files)));
                (worker, first, files)
            })
            .collect();
        let hands = workers.into_iter().flat_map(|(worker, first, files)| match worker {
            Ok(worker) => {
                worker.join().unwrap_or_else(|_| files.iter().map(|_| Copied::No).collect())
            }
            // No thread to be had.
            Err(_) => part((first, files)),
        });
        hands.collect()
    })
}

fn copy_one(
    one: &Waiting,
    number: u32,
    (folder, files): (BorrowedFd<'_>, &Path),
    deadline: Instant,
) -> Copied {
    if Instant::now() > deadline {
        return Copied::Late;
    }
    // Its folder was copied before it was looked at, so the same size and time
    // are the same file. Otherwise it is copied by itself.
    if let Some(within) = &one.within
        && files.join(within).symlink_metadata().is_ok_and(|there| is_unchanged(&there, &one.meta))
    {
        return Copied::Yes {
            kept: Kept::Within(within.clone()),
            looks: Looks::of(&one.path, &one.meta),
            taken: files::taken(&one.meta),
            changed: false,
        };
    }
    let Ok(from) = files::open(&one.path) else { return Copied::No };
    let Ok(meta) = from.metadata() else { return Copied::No };
    let is_as_listed = meta.is_file() && meta.ino() == one.meta.ino() && meta.len() > 0;
    if !is_as_listed || (!one.clones && meta.len() > one.meta.len()) {
        return Copied::No;
    }
    let name = OsString::from(number.to_string());
    if one.clones {
        if files::clone(&from, folder, &name).is_err() {
            return Copied::No;
        }
    } else {
        let Ok(made) = files::create(folder, &name) else { return Copied::No };
        if files::copy(&from, &meta, &made, deadline).is_err() {
            let _ = rustix::fs::unlinkat(folder, &name, AtFlags::empty());
            return Copied::No;
        }
    }
    Copied::Yes {
        kept: Kept::Number(number),
        looks: Looks::of(&one.path, &one.meta),
        taken: files::taken(&meta),
        changed: !one.clones && !is_still(&from, &meta),
    }
}

/// Whether nobody wrote to a file while it was copied. A clone is the file as
/// it was at one moment, so it needs no such look.
fn is_still(file: &File, before: &Metadata) -> bool {
    file.metadata().is_ok_and(|after| is_unchanged(&after, before))
}

/// The same size and time: what `rsync` and Git take for the same file.
fn is_unchanged(a: &Metadata, b: &Metadata) -> bool {
    (a.file_type(), a.len(), a.mtime(), a.mtime_nsec())
        == (b.file_type(), b.len(), b.mtime(), b.mtime_nsec())
}

/// Free bytes on the disk of a folder, and how many rv leaves free.
fn free(folder: &Path) -> Option<(u64, u64)> {
    let disk = rustix::fs::statvfs(folder).ok()?;
    let all = disk.f_blocks.saturating_mul(disk.f_frsize);
    Some((disk.f_bavail.saturating_mul(disk.f_frsize), LEAVE_FREE.min(all / 20)))
}
