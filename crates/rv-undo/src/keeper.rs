//! The folder of all copies: make one, list them, put one back, sweep.

use std::fs::{File, Permissions};
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use jiff::Timestamp;
use rustix::fs::FlockOperation;
use rv_core::{Error, Host, Result};

use crate::contents;
use crate::keep::Keeping;
use crate::now::Now;
use crate::put::Putter;
use crate::{Budget, Copy, Doubt, Losses, PutBack, git};

/// Written last. A copy without it is unfinished.
const RECORD: &str = "copy.json";

/// Keeps copies in one folder, `Paths::undo()`.
#[derive(Debug, Clone)]
pub struct Keeper {
    folder: PathBuf,
    pub(crate) home: Option<PathBuf>,
    start: Option<PathBuf>,
}

const UNNAMED: &str =
    "Something else it deletes was not kept: its name was only known once the command ran.";

impl Keeper {
    /// Total space all copies may take. The oldest go first.
    pub const MOST_BYTES: u64 = 5 * 1024 * 1024 * 1024;
    /// How long a copy is kept.
    pub const MOST_DAYS: u32 = 14;
    /// What copies in case may take of [`Self::MOST_BYTES`], and how many there
    /// may be. Most of them bring nothing back, so they must not push out those
    /// that would.
    const IN_CASE_BYTES: u64 = 1024 * 1024 * 1024;
    const IN_CASE: usize = 10;
    /// An unfinished copy this old belongs to a process that was stopped.
    const UNFINISHED: Duration = Duration::from_secs(10 * 60);

    /// A keeper for `folder`.
    #[must_use]
    pub fn at(folder: impl Into<PathBuf>) -> Self {
        Self { folder: folder.into(), home: None, start: None }
    }

    /// Whose files they are. Git finds the person's own ignore file by it.
    #[must_use]
    pub fn with_home(mut self, home: impl Into<PathBuf>) -> Self {
        self.home = Some(home.into());
        self
    }

    /// The folder the command runs in. Files in the system's temporary
    /// folders come and go by themselves, so they are kept only when the
    /// command runs there too.
    #[must_use]
    pub fn started_in(mut self, folder: impl Into<PathBuf>) -> Self {
        self.start = Some(folder.into());
        self
    }

    /// The folder copies live in.
    #[must_use]
    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// Copies what `losses` names, before the command runs. `None` when
    /// nothing was there to lose. Uses file-system clones where it can
    /// (APFS, Btrfs, XFS) and plain copies inside `budget` elsewhere. A copy
    /// says when the command deletes something else too that had no name.
    ///
    /// # Errors
    ///
    /// When rv's own folder cannot be written. A file that cannot be copied
    /// is not an error; it is named in [`Copy::missing`].
    pub fn keep(
        &self,
        id: &str,
        host: Host,
        command: &str,
        losses: &Losses,
        budget: Budget,
    ) -> Result<Option<Copy>> {
        if losses.named.is_empty() && losses.doubt == Doubt::None {
            return Ok(None);
        }
        self.make_folder()?;
        let mut keeping = Keeping::new(&self.folder, id, budget);
        keeping.home.clone_from(&self.home);
        let start = self.start.as_deref().and_then(|s| s.canonicalize().ok());
        let project = start.as_deref().and_then(git::find).and_then(|place| place.top).or(start);
        keeping.project.clone_from(&project);
        let mut each = losses.named.iter();
        let mut kept = keeping
            .before_all(&losses.named)
            .and_then(|()| each.try_for_each(|loss| keeping.loss(loss)))
            .and_then(|()| keeping.rest());
        if losses.doubt > Doubt::None && kept.is_ok() {
            kept = keeping.in_case(losses).map(|found| {
                if !found && losses.has_unnamed() && !keeping.is_empty() {
                    keeping.missing.say(UNNAMED.to_owned());
                }
            });
        }
        let copy = Copy {
            id: id.to_owned(),
            at: Timestamp::now(),
            host,
            command: command.to_owned(),
            project,
            files: Vec::new(),
            references: Vec::new(),
            git: Vec::new(),
            missing: Vec::new(),
            lost: None,
            bytes: 0,
            undoes: None,
            put_back: None,
        };
        kept.and_then(|()| self.finish(keeping, copy)).inspect_err(|_| self.remove(id))
    }

    /// Writes the record, which makes a copy whole. `None` when there is
    /// nothing in it and nothing to say.
    pub(crate) fn finish(&self, mut keeping: Keeping, mut copy: Copy) -> Result<Option<Copy>> {
        if keeping.is_empty() && keeping.missing.is_empty() {
            self.remove(&copy.id);
            return Ok(None);
        }
        keeping.close()?;
        copy.files = std::mem::take(&mut keeping.files);
        copy.references = std::mem::take(&mut keeping.references);
        copy.git = std::mem::take(&mut keeping.git);
        copy.lost = keeping.missing.lost(copy.project.as_deref());
        copy.missing = keeping.missing.sentences(copy.project.as_deref(), &keeping.budget);
        copy.bytes = keeping.bytes;
        self.record(&copy)?;
        Ok(Some(copy))
    }

    /// Writes `copy.json` in one step.
    pub(crate) fn record(&self, copy: &Copy) -> Result<()> {
        let path = self.folder.join(&copy.id).join(RECORD);
        let new = path.with_extension("new");
        let text = serde_json::to_vec(copy).map_err(std::io::Error::from);
        text.and_then(|text| std::fs::write(&new, text))
            .and_then(|()| std::fs::set_permissions(&new, Permissions::from_mode(0o600)))
            .and_then(|()| std::fs::rename(&new, &path))
            .map_err(Error::file("Writing", &path))
    }

    /// Every finished copy, newest first.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be read.
    pub fn list(&self) -> Result<Vec<Copy>> {
        let mut copies: Vec<Copy> =
            self.folders()?.iter().filter_map(|folder| read(folder)).collect();
        copies.sort_by(|a, b| (b.at, &b.id).cmp(&(a.at, &a.id)));
        Ok(copies)
    }

    /// The same copy with only what putting it back would bring now. What was
    /// kept in case is named by what is gone of it. A copy without anything
    /// of that kind stays as it is.
    #[must_use]
    pub fn now(&self, copy: Copy) -> Copy {
        if !copy.is_in_case() {
            return copy;
        }
        let Ok(items) = contents::read(&self.folder.join(&copy.id)) else { return copy };
        let files = Now::default().files(&copy.files, &items);
        Copy { files, ..copy }
    }

    /// The copy with this id, or whose id ends in it.
    ///
    /// # Errors
    ///
    /// When there is none, or more than one.
    pub fn find(&self, id: &str) -> Result<Copy> {
        let mut fitting = self.list()?;
        fitting.retain(|copy| !id.is_empty() && copy.id.ends_with(id));
        let what = match fitting.len() {
            1 => return fitting.pop().ok_or_else(|| none(id)),
            0 => return Err(none(id)),
            _ => format!("More than one copy ends in {id}. Give more of it."),
        };
        Err(Error::NotFound { what, try_this: Some("rv undo --list") })
    }

    /// The copies in rv's folder, finished or not.
    fn folders(&self) -> Result<Vec<PathBuf>> {
        let entries = match self.folder.read_dir() {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(Error::file("Reading", &self.folder)(e)),
        };
        let is_folder = |e: &std::fs::DirEntry| e.file_type().is_ok_and(|t| t.is_dir());
        Ok(entries.flatten().filter(is_folder).map(|e| e.path()).collect())
    }

    /// Puts a copy back, given its whole id or the end of it. What stands
    /// there now is kept first, under a new id.
    ///
    /// # Errors
    ///
    /// When there is no such copy, it is damaged, or what stands there now
    /// cannot be kept. Nothing has changed then. A file that cannot be put
    /// back is not an error; it is named in [`PutBack::left`].
    pub fn put_back(&self, id: &str) -> Result<PutBack> {
        let _lock = self.lock(FlockOperation::LockExclusive)?;
        let mut copy = self.find(id)?;
        let mut now = Timestamp::now();
        let mut new = rv_core::new_id(now);
        while self.folder.join(&new).exists() {
            now += jiff::SignedDuration::from_millis(1);
            new = rv_core::new_id(now);
        }
        let mut putter = Putter::new(self, &copy, &new)?;
        putter.plan()?;
        let replaced = Copy {
            id: new.clone(),
            at: now,
            undoes: Some(copy.id.clone()),
            put_back: None,
            missing: Vec::new(),
            lost: None,
            ..copy.clone()
        };
        let done = putter.finish(replaced).inspect_err(|_| self.remove(&new))?;
        if done.left.is_empty() {
            copy.put_back = Some(Timestamp::now());
            self.record(&copy)?;
        }
        Ok(done)
    }

    /// Removes unfinished copies, copies older than [`Self::MOST_DAYS`] and,
    /// oldest first, copies beyond [`Self::MOST_BYTES`]. Gives how many.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be read.
    pub fn sweep(&self) -> Result<usize> {
        if !self.folder.exists() {
            return Ok(0);
        }
        // Somebody is putting a copy back. The next sweep is soon.
        let Ok(_lock) = self.lock(FlockOperation::NonBlockingLockExclusive) else { return Ok(0) };
        let mut gone = 0;
        let mut copies = Vec::new();
        for folder in self.folders()? {
            if let Some(copy) = read(&folder) {
                copies.push(copy);
                continue;
            }
            let age = folder.metadata().and_then(|m| m.modified()).ok();
            let age = age.and_then(|at| SystemTime::now().duration_since(at).ok());
            if age.is_some_and(|age| age > Self::UNFINISHED) {
                gone += usize::from(discard(&folder));
            }
        }
        copies.sort_by(|a, b| (b.at, &b.id).cmp(&(a.at, &a.id)));
        let oldest =
            Timestamp::now() - jiff::SignedDuration::from_hours(24 * i64::from(Self::MOST_DAYS));
        let mut bytes = 0_u64;
        let (mut in_case, mut in_case_bytes) = (0, 0_u64);
        for (at, copy) in copies.iter().enumerate() {
            let mut is_over = false;
            if copy.is_in_case() && copy.undoes.is_none() {
                in_case += 1;
                in_case_bytes = in_case_bytes.saturating_add(copy.bytes);
                is_over = in_case > Self::IN_CASE || in_case_bytes > Self::IN_CASE_BYTES;
            }
            is_over |= bytes.saturating_add(copy.bytes) > Self::MOST_BYTES;
            // The newest stays, whatever its size.
            if copy.at < oldest || (at > 0 && is_over) {
                gone += usize::from(discard(&self.folder.join(&copy.id)));
            } else {
                bytes = bytes.saturating_add(copy.bytes);
            }
        }
        Ok(gone)
    }

    fn remove(&self, id: &str) {
        let folder = self.folder.join(id);
        if folder.exists() {
            discard(&folder);
        }
    }

    /// Makes rv's folder. Only its owner may look into it.
    fn make_folder(&self) -> Result<()> {
        let made = match self.folder.metadata() {
            Ok(meta) if meta.permissions().mode() & 0o077 == 0 => return Ok(()),
            Ok(_) => std::fs::set_permissions(&self.folder, Permissions::from_mode(0o700)),
            Err(_) => std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&self.folder),
        };
        made.map_err(Error::file("Making", &self.folder))
    }

    /// One `rv undo` or sweep at a time. The lock ends with the process.
    fn lock(&self, how: FlockOperation) -> Result<File> {
        self.make_folder()?;
        let path = self.folder.join(".lock");
        let file = File::options().create(true).truncate(false).write(true).open(&path);
        file.and_then(|file| {
            rustix::fs::flock(&file, how)?;
            Ok(file)
        })
        .map_err(Error::file("Locking", &path))
    }
}

fn none(id: &str) -> Error {
    let id = id.replace(char::is_control, "?");
    Error::NotFound { what: format!("No copy called {id}."), try_this: Some("rv undo --list") }
}

/// A finished copy. `None` when it is unfinished, damaged, or in the wrong
/// folder.
fn read(folder: &Path) -> Option<Copy> {
    let text = std::fs::read(folder.join(RECORD)).ok()?;
    let copy: Copy = serde_json::from_slice(&text).ok()?;
    folder.file_name().is_some_and(|name| name == copy.id.as_str()).then_some(copy)
}

/// Removes a copy. Its record goes first, so that half of one is never listed.
fn discard(folder: &Path) -> bool {
    let _ = std::fs::remove_file(folder.join(RECORD));
    crate::put::discard(folder).is_ok()
}
