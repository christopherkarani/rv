//! Puts a copy back.
//!
//! First a plan is made by comparing every item with the disk. Then what the
//! plan replaces or removes is kept in a copy of its own. Only then does
//! anything change. No step goes through a link: folders are opened name by
//! name, and a link on the way ends the step.

mod whole;

pub(crate) use whole::discard;

use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::File;
use std::os::fd::{AsFd as _, BorrowedFd};
use std::path::{Component, Path, PathBuf};

use rustix::fs::{AtFlags, FileType, Mode, OFlags, Stat, Timespec, Timestamps};
use rustix::io::Errno;
use rv_core::{Error, Result};

use crate::contents::{self, FILES, Is, Item, Kept, Looks};
use crate::files::{self, Folders, Way};
use crate::keep::{Fate, Keeping};
use crate::missing::short;
use crate::now::{Now, is_empty};
use crate::put_git::GitStep;
use crate::{Budget, Copy, Keeper, Only, PutBack};

/// The mode of a folder that was not in the copy, only on the way to it.
const NEW_FOLDER: u32 = 0o755;
/// What something is called while it is made.
const NEW: &str = ".rv-undo-new";

struct Step {
    path: PathBuf,
    /// What will be here.
    is: Is,
    /// What the plan found here.
    stood: Option<Stood>,
    /// Only the mode differs.
    only_mode: bool,
}

/// Enough of a file to tell later that it is still the same.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Stood {
    kind: FileType,
    mode: u32,
    size: i64,
    inode: (u64, u64),
    /// How many names it has.
    names: u64,
    changed: (i64, i64),
}

impl Stood {
    #[allow(
        clippy::cast_lossless,
        clippy::useless_conversion,
        clippy::unnecessary_cast,
        reason = "the types differ between systems"
    )]
    fn of(stat: &Stat) -> Self {
        Self {
            kind: FileType::from_raw_mode(stat.st_mode),
            mode: stat.st_mode as u32 & 0o7777,
            size: stat.st_size as i64,
            inode: (stat.st_dev as u64, stat.st_ino as u64),
            names: stat.st_nlink as u64,
            changed: (stat.st_mtime as i64, stat.st_mtime_nsec as i64),
        }
    }

    /// The file itself. How many names it has changes while undo takes
    /// another one of them away.
    const fn itself(self) -> (FileType, (u64, u64), i64, (i64, i64)) {
        (self.kind, self.inode, self.size, self.changed)
    }
}

pub(crate) struct Putter<'a> {
    pub(crate) keeper: &'a Keeper,
    pub(crate) copy: &'a Copy,
    items: Vec<Item>,
    /// The copy of what stands there now.
    pub(crate) replaced: Keeping,
    folders: Folders,
    steps: Vec<Step>,
    pub(crate) git: Vec<GitStep>,
    /// Folders that are not there yet, or that something else stands for.
    fresh: HashSet<PathBuf>,
    /// The step for a path; `None` when it is as it was. Two entries of a copy
    /// can hold the same file.
    planned: HashMap<PathBuf, Option<usize>>,
    /// The highest number of a file in the copy.
    highest: u32,
    /// The entry of `replaced` that notes what is missing in an entry of
    /// `copy`.
    notes: HashMap<usize, usize>,
    /// Folders that came back in one go, with what is in them.
    laid: HashSet<PathBuf>,
    /// Where the first name of a file with several names is.
    names: HashMap<(u64, u64), PathBuf>,
    pub(crate) done: PutBack,
}

impl<'a> Putter<'a> {
    pub(crate) fn new(keeper: &'a Keeper, copy: &'a Copy, new: &str) -> Result<Self> {
        let folder = keeper.folder().join(&copy.id);
        let items = contents::read(&folder)?;
        let damaged = |why: &str| Error::Damaged { path: folder.clone(), why: why.to_owned() };
        let own = keeper.folder().canonicalize().unwrap_or_else(|_| keeper.folder().to_owned());
        let clean = |path: &Path| path.components().all(|c| matches!(c, Component::Normal(_)));
        for file in &copy.files {
            let below =
                file.was_at.strip_prefix("/").is_ok_and(|p| clean(p) && p.file_name().is_some());
            if !below || file.was_at.starts_with(&own) {
                return Err(damaged("it names a place no copy can be from"));
            }
        }
        if items.iter().any(|item| item.of >= copy.files.len() || !item.is_clean()) {
            return Err(damaged("its list names files that are not in it"));
        }
        Ok(Self {
            keeper,
            copy,
            items,
            replaced: Keeping::new(keeper.folder(), new, Budget::unlimited()),
            folders: Folders::default(),
            steps: Vec::new(),
            git: Vec::new(),
            fresh: HashSet::new(),
            planned: HashMap::new(),
            highest: 0,
            notes: HashMap::new(),
            laid: HashSet::new(),
            names: HashMap::new(),
            done: PutBack::default(),
        })
    }

    pub(crate) fn short(&self, path: &Path) -> String {
        short(path, self.copy.project.as_deref())
    }

    pub(crate) fn left(&mut self, sentence: String) {
        if !self.done.left.contains(&sentence) {
            self.done.left.push(sentence);
        }
    }

    // The plan.

    /// Finds out what differs, and keeps what stands there now.
    pub(crate) fn plan(&mut self) -> Result<()> {
        let mut now = Now::default();
        let mut stays = HashSet::new();
        for (of, file) in self.copy.files.iter().enumerate() {
            if file.only != Some(Only::Whole) {
                continue;
            }
            let is_gone = now.is_gone(&file.was_at);
            if is_gone && file.entries == 0 {
                let what = self.short(&file.was_at);
                self.left(format!(
                    "{what} was not kept: it was too big, or there was no time for it."
                ));
            }
            if !is_gone || file.entries == 0 {
                stays.insert(of);
            }
        }
        for item in std::mem::take(&mut self.items) {
            let Some(file) = self.copy.files.get(item.of) else { continue };
            let path = if item.at.as_os_str().is_empty() {
                file.was_at.clone()
            } else {
                file.was_at.join(&item.at)
            };
            let is_there = |now: &mut Now| {
                let holds_something = matches!(item.is, Is::File { kept: Some(_), .. });
                !now.is_gone(&path) && !(holds_something && is_empty(&path))
            };
            if stays.contains(&item.of) || (file.only.is_some() && is_there(&mut now)) {
                continue;
            }
            self.plan_one(path, item, file.of_git)?;
        }
        self.plan_git()?;
        self.replaced.rest()
    }

    fn plan_one(&mut self, path: PathBuf, item: Item, of_git: Option<usize>) -> Result<()> {
        let Item { of, at, is } = item;
        if let Some(step) = self.planned.get(&path) {
            // A folder that was only on the way to something is listed too.
            if let (Is::Folder { .. }, Some(step)) =
                (&is, step.and_then(|at| self.steps.get_mut(at)))
            {
                step.is = is;
            }
            return Ok(());
        }
        self.planned.insert(path.clone(), None);
        if let Is::File { kept: Some(Kept::Number(number)), .. } = is {
            self.highest = self.highest.max(number);
        }
        let gone = matches!(is, Is::NoFile | Is::NoFolder);
        let stood = match self.look(&path) {
            Ok(stood) => stood,
            Err(Way::Missing(_)) if gone => return Ok(()),
            Err(Way::Missing(first)) => {
                self.plan_folders(&first, &path)?;
                None
            }
            Err(way) => {
                let what = self.short(&path);
                let sentence = match &way {
                    Way::Link(at) => format!(
                        "{what} was not put back: {} is a link now, and rv does not write through it.",
                        self.short(at)
                    ),
                    Way::File(at) => {
                        format!("{what} was not put back: {} is a file now.", self.short(at))
                    }
                    Way::Missing(at) | Way::Shut(at) => {
                        format!("{what} was not put back: rv may not open {}.", self.short(at))
                    }
                };
                self.left(sentence);
                return Ok(());
            }
        };
        let kind = stood.map(|s| s.kind);
        let mut only_mode = false;
        match (&is, kind) {
            (Is::NoFile, None | Some(FileType::Directory)) => return Ok(()),
            (Is::NoFolder, kind) if kind != Some(FileType::Directory) => return Ok(()),
            (Is::Folder { .. } | Is::NoFolder, Some(FileType::Directory)) => {
                if let Is::Folder { looks, .. } = &is
                    && stood.is_some_and(|s| s.mode == looks.mode)
                {
                    return Ok(());
                }
                only_mode = is != Is::NoFolder;
                self.note(of, &at, &path, of_git)?;
            }
            (Is::Link { to }, Some(FileType::Symlink))
                if path.read_link().is_ok_and(|now| now == *to) =>
            {
                return Ok(());
            }
            (Is::File { looks, kept, inode }, Some(FileType::RegularFile))
                if self.is_same(&path, kept.as_ref()) =>
            {
                if let Some(inode) = inode {
                    self.names.entry(*inode).or_insert_with(|| path.clone());
                }
                if stood.is_some_and(|s| s.mode == looks.mode) {
                    return Ok(());
                }
                only_mode = true;
                if !self.keep(&path, of_git)? {
                    return Ok(());
                }
            }
            (_, None) => {
                let nothing =
                    if matches!(is, Is::Folder { .. }) { Is::NoFolder } else { Is::NoFile };
                self.note_as(of, &at, &path, nothing, of_git)?;
            }
            // An empty folder makes room for a file; a full one does not.
            (_, Some(FileType::Directory)) => self.note(of, &at, &path, of_git)?,
            _ => {
                if !self.keep(&path, of_git)? {
                    return Ok(());
                }
            }
        }
        if matches!(is, Is::Folder { .. }) && !only_mode {
            self.fresh.insert(path.clone());
        }
        self.step(Step { path, is, stood, only_mode });
        Ok(())
    }

    pub(crate) fn is_planned(&self, path: &Path) -> bool {
        self.planned.contains_key(path)
    }

    /// Plans a file that is not in the copy.
    pub(crate) fn plan_file(&mut self, path: PathBuf, is: Is) -> Result<()> {
        // It has no entry to belong to, so it gets one of its own.
        self.plan_one(path, Item { of: usize::MAX, at: PathBuf::new(), is }, None)
    }

    /// Adds a file to the copy that is put back, and gives its number.
    pub(crate) fn add_blob(&mut self, bytes: &[u8]) -> Result<Option<u32>> {
        if bytes.is_empty() {
            return Ok(None);
        }
        self.highest += 1;
        let path = self.blob(self.highest);
        let _ = std::fs::remove_file(&path);
        std::fs::write(&path, bytes).map_err(Error::file("Writing", &path))?;
        Ok(Some(self.highest))
    }

    fn step(&mut self, step: Step) {
        self.planned.insert(step.path.clone(), Some(self.steps.len()));
        self.steps.push(step);
    }

    /// Notes a folder as it stands now, without what is in it.
    fn note(&mut self, of: usize, at: &Path, path: &Path, of_git: Option<usize>) -> Result<()> {
        let meta = path.symlink_metadata().map_err(Error::file("Reading", path))?;
        let is = Is::Folder { looks: Looks::of(path, &meta), whole: None };
        self.note_as(of, at, path, is, of_git)
    }

    fn note_as(
        &mut self,
        of: usize,
        at: &Path,
        path: &Path,
        is: Is,
        of_git: Option<usize>,
    ) -> Result<()> {
        let Some(file) = self.copy.files.get(of) else {
            return self.replaced.note(None, path, at, is, of_git).map(drop);
        };
        let entry = self.notes.get(&of).copied();
        let entry = self.replaced.note(entry, &file.was_at, at, is, of_git)?;
        self.notes.insert(of, entry);
        Ok(())
    }

    /// Plans the folders on the way to `path` that are missing, from `first`.
    fn plan_folders(&mut self, first: &Path, path: &Path) -> Result<()> {
        let above: Vec<&Path> =
            path.ancestors().skip(1).take_while(|p| p.starts_with(first)).collect();
        for folder in above.into_iter().rev() {
            if self.planned.contains_key(folder) {
                continue;
            }
            self.replaced.note(None, folder, Path::new(""), Is::NoFolder, None)?;
            self.fresh.insert(folder.to_owned());
            let looks = Looks { mode: NEW_FOLDER, ..Looks::default() };
            self.step(Step {
                path: folder.to_owned(),
                is: Is::Folder { looks, whole: None },
                stood: None,
                only_mode: false,
            });
        }
        Ok(())
    }

    /// What stands at a path. `Err` when its folder cannot be reached.
    fn look(&mut self, path: &Path) -> std::result::Result<Option<Stood>, Way> {
        let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else { return Ok(None) };
        if self.fresh.contains(folder) {
            return Ok(None);
        }
        let folder = self.folders.open(folder)?;
        match rustix::fs::statat(folder, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => Ok(Some(Stood::of(&stat))),
            Err(Errno::NOENT) => Ok(None),
            Err(_) => Err(Way::Shut(path.to_owned())),
        }
    }

    /// Keeps what stands at a path. `false` when it cannot be kept, and so
    /// has to stay as it is.
    fn keep(&mut self, path: &Path, of_git: Option<usize>) -> Result<bool> {
        let before = self.replaced.missing.count();
        self.replaced.take(path, Fate::Deleted, of_git)?;
        let kept = self.replaced.missing.count() == before;
        if !kept {
            let what = self.short(path);
            self.left(format!(
                "{what} was not put back: rv could not keep a copy of what is there now."
            ));
        }
        Ok(kept)
    }

    pub(crate) fn home(&self) -> Option<PathBuf> {
        self.keeper.home.clone()
    }

    pub(crate) fn blob(&self, number: u32) -> PathBuf {
        self.kept(&Kept::Number(number))
    }

    fn kept(&self, kept: &Kept) -> PathBuf {
        kept.below(&self.keeper.folder().join(&self.copy.id).join(FILES))
    }

    fn is_same(&self, path: &Path, kept: Option<&Kept>) -> bool {
        let Ok(now) = files::open(path) else { return false };
        match kept {
            None => now.metadata().is_ok_and(|m| m.len() == 0),
            Some(kept) => files::open(&self.kept(kept))
                .and_then(|old| files::same(&now, &old))
                .unwrap_or(false),
        }
    }

    // The change.

    /// Writes the copy of what stands there now, and then does every step.
    pub(crate) fn finish(mut self, replaced: Copy) -> Result<PutBack> {
        if self.steps.is_empty() && self.git.is_empty() {
            return Ok(self.done);
        }
        let empty = Keeping::new(self.keeper.folder(), &replaced.id, Budget::unlimited());
        let keeping = std::mem::replace(&mut self.replaced, empty);
        self.done.replaced = self.keeper.finish(keeping, replaced)?.map(|copy| copy.id);

        let steps = std::mem::take(&mut self.steps);
        let (mut gone, back): (Vec<Step>, Vec<Step>) =
            steps.into_iter().partition(|s| matches!(s.is, Is::NoFile | Is::NoFolder));
        // Files first, then the folders they were in, the innermost first.
        gone.sort_by_key(|s| {
            (s.is == Is::NoFolder, std::cmp::Reverse(s.path.components().count()))
        });
        self.folders.forget();
        for step in &gone {
            self.remove(step);
        }
        let mut full = false;
        for step in &back {
            if full {
                self.left("The disk is full, so the rest was not put back.".to_owned());
                break;
            }
            match self.make(step) {
                Ok(()) if matches!(step.is, Is::Folder { .. }) => self.done.folders += 1,
                Ok(()) => self.done.files += 1,
                Err(why) => {
                    full = matches!(why, Some(Errno::NOSPC | Errno::DQUOT));
                    let what = self.short(&step.path);
                    let why = why.map_or_else(
                        || "it changed a moment ago".to_owned(),
                        |e| std::io::Error::from(e).kind().to_string(),
                    );
                    self.left(format!("{what} was not put back: {why}."));
                }
            }
        }
        // Now that they are full, folders get their own mode and time.
        for step in back.iter().rev() {
            if let Is::Folder { looks, .. } = &step.is
                && let Err(e) = self.look_like(&step.path, looks, !step.only_mode)
            {
                let what = self.short(&step.path);
                let why = std::io::Error::from(e).kind();
                self.left(format!("{what} is back without its own mode: {why}."));
            }
        }
        self.finish_git();
        Ok(self.done)
    }

    /// The open folder of a path, and its name in it.
    fn place<'b>(
        &'b mut self,
        path: &'b Path,
    ) -> std::result::Result<(BorrowedFd<'b>, &'b OsStr), Errno> {
        let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
            return Err(Errno::INVAL);
        };
        let folder = self.folders.open(folder).map_err(|way| match way {
            Way::Missing(_) => Errno::NOENT,
            Way::Link(_) => Errno::LOOP,
            Way::File(_) => Errno::NOTDIR,
            Way::Shut(_) => Errno::ACCESS,
        })?;
        Ok((folder, name))
    }

    fn remove(&mut self, step: &Step) {
        let is_folder = step.is == Is::NoFolder;
        let flags = if is_folder { AtFlags::REMOVEDIR } else { AtFlags::empty() };
        let now = self.look(&step.path).ok().flatten();
        let same = now.map(Stood::itself) == step.stood.map(Stood::itself);
        let removed = self.place(&step.path).and_then(|(folder, name)| {
            if !is_folder && !same {
                return Err(Errno::AGAIN);
            }
            match rustix::fs::unlinkat(folder, name, flags) {
                Err(Errno::ACCESS) => {
                    writable(&step.path, |folder, name| rustix::fs::unlinkat(folder, name, flags))
                }
                done => done,
            }
        });
        match removed {
            Ok(()) => {
                self.folders.forget();
                self.done.removed += usize::from(!is_folder);
            }
            // Something else is in it by now, so it stays.
            Err(_) if is_folder => {}
            Err(_) => {
                let what = self.short(&step.path);
                self.left(format!("{what} was not there before, and rv could not remove it."));
            }
        }
    }

    /// Does one step. `Err(None)` when what stands there is not what the plan
    /// saw.
    fn make(&mut self, step: &Step) -> std::result::Result<(), Option<Errno>> {
        if step.only_mode {
            return match &step.is {
                Is::File { looks, .. } => self.look_like(&step.path, looks, false).map_err(Some),
                _ => Ok(()),
            };
        }
        if self.is_laid(step) {
            return Ok(());
        }
        let now = {
            let (folder, name) = self.place(&step.path)?;
            match rustix::fs::statat(folder, name, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(stat) => Some(Stood::of(&stat)),
                Err(Errno::NOENT) => None,
                Err(e) => return Err(Some(e)),
            }
        };
        let was_folder = step.stood.is_some_and(|s| s.kind == FileType::Directory);
        if was_folder {
            let (folder, name) = self.place(&step.path)?;
            rustix::fs::unlinkat(folder, name, AtFlags::REMOVEDIR)?;
            self.folders.forget();
        } else if now.map(Stood::itself) != step.stood.map(Stood::itself) {
            return Err(None);
        }
        match &step.is {
            Is::Folder { .. } => {
                let there = step.stood.is_some() && !was_folder;
                if step.stood.is_none() && self.lay(step) {
                    return Ok(());
                }
                let (folder, name) = self.place(&step.path)?;
                if there {
                    rustix::fs::unlinkat(folder, name, AtFlags::empty())?;
                }
                rustix::fs::mkdirat(folder, name, Mode::RWXU)?;
            }
            Is::Link { to } => {
                self.through_new(&step.path, |folder, new| rustix::fs::symlinkat(to, folder, new))?
            }
            Is::File { looks, kept, inode } => self.file(step, looks, kept.as_ref(), *inode)?,
            Is::NoFile | Is::NoFolder => {}
        }
        Ok(())
    }

    fn file(
        &mut self,
        step: &Step,
        looks: &Looks,
        kept: Option<&Kept>,
        inode: Option<(u64, u64)>,
    ) -> std::result::Result<(), Errno> {
        // Another name of a file that is back already.
        if let Some(first) = inode.and_then(|inode| self.names.get(&inode)).cloned()
            && let (Some(from), Some(name)) = (first.parent(), first.file_name())
            && let Ok(from) = Folders::default().open(from)
            && self
                .through_new(&step.path, |folder, new| {
                    rustix::fs::linkat(from, name, folder, new, AtFlags::empty())
                })
                .is_ok()
        {
            return Ok(());
        }
        let from = kept.map(|kept| files::open(&self.kept(kept))).transpose();
        let from = from.map_err(|e| Errno::from_io_error(&e).unwrap_or(Errno::IO))?;
        let several = step.stood.is_some_and(|s| s.names > 1);
        if several && step.stood.map(|s| s.inode) == inode {
            // Still the same file, and its other names have to follow.
            self.write_into(&step.path, from.as_ref())?;
            return self.look_like(&step.path, looks, false);
        }
        let mut lost = Vec::new();
        // One that takes another's place counts as new, so that build tools
        // notice it.
        let time = step.stood.is_none().then_some(looks.time).filter(|time| *time != (0, 0));
        let made = self.through_new(&step.path, |folder, new| {
            let file = fill(folder, new, from.as_ref())?;
            lost = files::set_extras(file.as_fd(), &looks.extras());
            finish(file.as_fd(), looks.mode, time)
        });
        match made {
            Err(Errno::ACCESS | Errno::PERM | Errno::ROFS) if step.stood.is_some() && !several => {
                self.write_into(&step.path, from.as_ref())?;
            }
            made => made?,
        }
        if let Some(inode) = inode {
            self.names.insert(inode, step.path.clone());
        }
        if let Some(first) = lost.first() {
            let what = self.short(&step.path);
            self.left(format!(
                "{what} is back without its label {}.",
                first.replace(char::is_control, "?")
            ));
        }
        Ok(())
    }

    /// Makes something under a new name beside `path`, and moves it into place
    /// in one step. A half-written file never has the real name.
    fn through_new(
        &mut self,
        path: &Path,
        make: impl FnOnce(BorrowedFd<'_>, &OsStr) -> std::result::Result<(), Errno>,
    ) -> std::result::Result<(), Errno> {
        // Always the same name, and one undo at a time: what a killed one left
        // behind goes when the next one comes to the same file.
        let new = OsStr::new(NEW);
        let (folder, name) = self.place(path)?;
        let _ = rustix::fs::unlinkat(folder, new, AtFlags::empty());
        let moved =
            make(folder, new).and_then(|()| rustix::fs::renameat(folder, new, folder, name));
        // After a move this finds nothing, except when both were names of one
        // file; then it is one name too many.
        let _ = rustix::fs::unlinkat(folder, new, AtFlags::empty());
        moved
    }

    /// Writes into a file whose folder allows no new ones.
    fn write_into(&mut self, path: &Path, from: Option<&File>) -> std::result::Result<(), Errno> {
        let (folder, name) = self.place(path)?;
        let flags = OFlags::WRONLY | OFlags::TRUNC | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let file = File::from(rustix::fs::openat(folder, name, flags, Mode::empty())?);
        pour(from, &file)
    }

    /// Gives a file or folder the mode it had, and with `all` its time and
    /// labels too.
    fn look_like(
        &mut self,
        path: &Path,
        looks: &Looks,
        all: bool,
    ) -> std::result::Result<(), Errno> {
        let (folder, name) = self.place(path)?;
        let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
        let open = rustix::fs::openat(folder, name, flags, Mode::empty())?;
        if all {
            files::set_extras(open.as_fd(), &looks.extras());
        }
        finish(open.as_fd(), looks.mode, Some(looks.time).filter(|time| all && *time != (0, 0)))
    }
}

/// A new file with the bytes of `from`.
fn fill(
    folder: BorrowedFd<'_>,
    name: &OsStr,
    from: Option<&File>,
) -> std::result::Result<File, Errno> {
    let flags = OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    if let Some(from) = from
        && files::clone(from, folder, name).is_ok()
    {
        return Ok(rustix::fs::openat(folder, name, flags, Mode::empty())?.into());
    }
    let file =
        files::create(folder, name).map_err(|e| Errno::from_io_error(&e).unwrap_or(Errno::IO))?;
    pour(from, &file)?;
    Ok(file)
}

fn pour(from: Option<&File>, to: &File) -> std::result::Result<(), Errno> {
    let Some(from) = from else { return Ok(()) };
    let deadline = std::time::Instant::now() + Budget::unlimited().time;
    from.metadata()
        .and_then(|meta| files::copy(from, &meta, to, deadline))
        .map_err(|e| Errno::from_io_error(&e).unwrap_or(Errno::IO))
}

/// Does something in the folder of a path, which its owner has made
/// read-only, and leaves the folder as it was.
fn writable(
    path: &Path,
    does: impl FnOnce(BorrowedFd<'_>, &OsStr) -> rustix::io::Result<()>,
) -> rustix::io::Result<()> {
    let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(Errno::INVAL);
    };
    let folder = files::open(folder).map_err(|_| Errno::ACCESS)?;
    let mode = Mode::from_raw_mode(rustix::fs::fstat(&folder)?.st_mode);
    rustix::fs::fchmod(&folder, mode | Mode::WUSR | Mode::XUSR)?;
    let done = does(folder.as_fd(), name);
    rustix::fs::fchmod(&folder, mode).and(done)
}

#[allow(clippy::useless_conversion, reason = "the types differ between systems")]
fn finish(
    on: BorrowedFd<'_>,
    mode: u32,
    time: Option<(i64, i64)>,
) -> std::result::Result<(), Errno> {
    let mode = rustix::fs::RawMode::try_from(mode & 0o7777).unwrap_or(0o600);
    rustix::fs::fchmod(on, Mode::from_bits_truncate(mode))?;
    if let Some((tv_sec, nanos)) = time {
        let at = Timespec { tv_sec, tv_nsec: nanos.try_into().unwrap_or(0) };
        rustix::fs::futimens(on, &Timestamps { last_access: at, last_modification: at })?;
    }
    Ok(())
}
