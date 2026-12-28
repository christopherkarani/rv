//! One run of a box, as it stands on the disk.
//!
//! Every run has a folder of its own, and holds a lock in it for as long as
//! somebody looks after it. A folder whose lock is free was left behind by a
//! crash; what the box did is still in it.

use std::fs::{File, TryLockError};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::{Error, Host, Paths, Result, new_id};
use serde::{Deserialize, Serialize};

use crate::ProjectCopy;
use crate::copy::private_folder;
use crate::engine::Engine;
use crate::home::Landed;
use crate::talk::Talk;

/// How long a box may take to end.
const PATIENCE: Duration = Duration::from_secs(15);
/// How long rv tries again when the engine does not remove a box.
const ANOTHER_TRY: Duration = Duration::from_secs(2);

/// A run that this process looks after.
#[derive(Debug)]
pub struct Run {
    /// Its id.
    pub id: String,
    folder: PathBuf,
    _lock: File,
}

/// What to know about a run to bring its work home. From the moment it is
/// written, there may be work.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Record {
    /// The agent.
    pub host: Host,
    /// When it started.
    pub started_at: Timestamp,
    /// The two copies.
    pub copy: ProjectCopy,
    /// The variables of the keys it can use now. Never a value.
    #[serde(default)]
    pub keys: Vec<String>,
    /// The number of its [`Seat`](crate::seat::Seat), when it has one.
    #[serde(default)]
    pub seat: Option<u32>,
}

impl Record {
    /// Writes down which keys a box can use from now on. `folder` is
    /// [`Run::folder`]. Nothing when the box is over.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn lends(folder: &Path, keys: Vec<String>) -> Result<()> {
        let path = folder.join(RECORD);
        match read::<Self>(&path) {
            Some(record) if record.keys != keys => write(&path, &Self { keys, ..record }),
            _ => Ok(()),
        }
    }
}

/// A box that somebody else looks after now.
#[derive(Debug, Clone)]
pub struct AtWork {
    /// The folder of its run.
    pub folder: PathBuf,
    /// What is known of it.
    pub record: Record,
}

const RECORD: &str = "box.json";
/// That somebody closed a box from outside, and what it was doing then. It
/// lies in the run's own folder, where the box cannot write.
const CLOSED: &str = "closed";
/// The longest that is kept of what a box was doing.
const MOST_CUT_OFF: usize = 400;

/// The runs of this computer that somebody else made.
#[derive(Debug, Default)]
pub struct Others {
    /// Left behind by a crash.
    pub left: Vec<Run>,
    /// How many are at work now.
    pub count: usize,
    /// Those of them that run: a box that just starts is not among them.
    pub at_work: Vec<AtWork>,
}

impl AtWork {
    /// The box's id, as the log names it.
    #[must_use]
    pub fn id(&self) -> &str {
        self.folder.file_name().and_then(std::ffi::OsStr::to_str).unwrap_or_default()
    }

    /// Closes the box from outside. The rv that looks after it ends it as at
    /// the agent's end, brings the work home without asking anybody, and
    /// leaves word of it for [`Away::take`]. `cut_off` is what the agent was
    /// doing, to be shown there.
    ///
    /// # Errors
    ///
    /// When the box could not be told, or does not end.
    pub fn close(&self, engine: &Engine, cut_off: &str) -> Result<()> {
        let mark = self.folder.join(CLOSED);
        let cut_off: String = cut_off.chars().take(MOST_CUT_OFF).collect();
        write(&mark, &cut_off)?;
        let name = format!("rv-{}", self.id());
        // The rv that looks after it removes it then.
        if engine.stop(&name) { Ok(()) } else { engine.remove(&name) }
    }
}

impl Run {
    /// A new run, with its folder.
    ///
    /// # Errors
    ///
    /// When the folder cannot be made.
    pub fn begin(paths: &Paths) -> Result<Self> {
        let _turn = turn(paths, "runs")?;
        // An id is the time and the process, and one process can be quick.
        let mut id = new_id(Timestamp::now());
        while all(paths).join(&id).exists() {
            std::thread::sleep(Duration::from_millis(1));
            id = new_id(Timestamp::now());
        }
        let folder = all(paths).join(&id);
        private_folder(&folder.join("talk")).map_err(Error::file("Making", &folder))?;
        let lock = open_lock(&folder, "lock")?;
        lock.lock().map_err(Error::file("Locking", &folder))?;
        Ok(Self { id, folder, _lock: lock })
    }

    /// The runs of others.
    ///
    /// # Errors
    ///
    /// When their folder cannot be read.
    pub fn others(paths: &Paths) -> Result<Others> {
        let _turn = turn(paths, "runs")?;
        let folder = all(paths);
        let mut others = Others::default();
        for id in names(&folder)? {
            let folder = folder.join(&id);
            let lock = open_lock(&folder, "lock")?;
            match lock.try_lock() {
                Ok(()) => others.left.push(Self { id, folder, _lock: lock }),
                Err(TryLockError::WouldBlock) => {
                    others.count += 1;
                    let record = read::<Record>(&folder.join(RECORD));
                    others.at_work.extend(record.map(|record| AtWork { folder, record }));
                }
                Err(TryLockError::Error(why)) => return Err(Error::file("Locking", &folder)(why)),
            }
        }
        others.left.sort_by(|a, b| a.id.cmp(&b.id));
        Ok(others)
    }

    /// Waits until nobody looks after a run, and takes it over. `None` when
    /// it is done by then.
    #[must_use]
    pub fn take_over(paths: &Paths, id: &str) -> Option<Self> {
        let folder = all(paths).join(id);
        let lock = File::open(folder.join("lock")).ok()?;
        lock.lock().ok()?;
        let run = Self { id: id.to_owned(), folder, _lock: lock };
        run.record().is_some().then_some(run)
    }

    /// What the box is called.
    #[must_use]
    pub fn name(&self) -> String {
        format!("rv-{}", self.id)
    }

    /// The folder for the two copies and what else belongs to this run.
    #[must_use]
    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// The notes between the box and rv.
    #[must_use]
    pub fn talk(&self) -> Talk {
        Talk::at(self.folder.join("talk"))
    }

    /// The rv for inside, under a name in this box's own folder. A mounted file
    /// is looked up by its name each time, so an update of rv while the box is
    /// open would put another rv inside than the one that waits outside.
    ///
    /// # Errors
    ///
    /// [`Error::File`] when the folder does not take it.
    pub fn guard(&self, paths: &Paths) -> Result<PathBuf> {
        let (from, own) = (paths.helpers().join("rv-linux"), self.folder.join("rv-linux"));
        // Another name for the same file takes no space.
        std::fs::hard_link(&from, &own)
            .or_else(|_| std::fs::copy(&from, &own).map(|_| ()))
            .map_err(Error::file("Making", &own))?;
        Ok(own)
    }

    /// Writes down what a crash must not lose.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn write(&self, record: &Record) -> Result<()> {
        write(&self.folder.join(RECORD), record)
    }

    /// Whether somebody closed the box from outside, and what it was doing
    /// then, which may be nothing.
    #[must_use]
    pub fn closed(&self) -> Option<String> {
        read(&self.folder.join(CLOSED))
    }

    /// `None` when the box never started: there is no work.
    #[must_use]
    pub fn record(&self) -> Option<Record> {
        read(&self.folder.join(RECORD))
    }

    /// A lock that the engine's process holds for as long as it lives. It is
    /// handed on when that process starts.
    ///
    /// # Errors
    ///
    /// When it cannot be made.
    pub fn box_lock(&self) -> Result<File> {
        let lock = open_lock(&self.folder, "box.lock")?;
        lock.lock()
            .and_then(|()| Ok(rustix::io::fcntl_setfd(&lock, rustix::io::FdFlags::empty())?))
            .map_err(Error::file("Locking", &self.folder))?;
        Ok(lock)
    }

    /// Ends the box, if it still runs, and waits until nothing of it is left
    /// that could write into the copy.
    ///
    /// # Errors
    ///
    /// When it may still run.
    pub fn end_box(&self, engine: &Engine) -> Result<()> {
        let start = Instant::now();
        let lock = open_lock(&self.folder, "box.lock")?;
        loop {
            match engine.remove(&self.name()) {
                Ok(()) if lock.try_lock().is_ok() => return Ok(()),
                // Another rv may be ending the same box right now.
                Err(why) if start.elapsed() > ANOTHER_TRY => return Err(why),
                _ => {}
            }
            if start.elapsed() > PATIENCE {
                return Err(Error::NotHere(
                    "The box does not end, so its work waits. The next start tries again."
                        .to_owned(),
                ));
            }
            std::thread::sleep(Duration::from_millis(200));
        }
    }

    /// Removes everything of this run. Its work is home.
    ///
    /// # Errors
    ///
    /// When something stays behind. The next start removes it.
    pub fn done(self) -> Result<()> {
        let record = self.folder.join(RECORD);
        match std::fs::remove_file(&record) {
            Err(why) if why.kind() != ErrorKind::NotFound => {
                return Err(Error::file("Deleting", &record)(why));
            }
            _ => {}
        }
        // Under a name that no waiting rv knows.
        let gone = self.folder.with_file_name(format!(".gone-{}", self.id));
        std::fs::rename(&self.folder, &gone).map_err(Error::file("Deleting", &self.folder))?;
        remove(&gone).map_err(Error::file("Deleting", &gone))
    }
}

/// Whether a box runs, or left work behind that has not come home.
///
/// # Errors
///
/// When their folder cannot be read.
pub fn has_work(paths: &Paths) -> Result<bool> {
    let others = Run::others(paths)?;
    Ok(others.count > 0 || others.left.iter().any(|run| run.record().is_some()))
}

/// Removes folders that an earlier rv could not remove whole.
pub fn clear_gone(paths: &Paths) {
    for entry in all(paths).read_dir().into_iter().flatten().flatten() {
        if entry.file_name().to_string_lossy().starts_with(".gone-") {
            let _ = remove(&entry.path());
        }
    }
}

/// Removes a folder, also when a box shut some of its folders.
fn remove(folder: &Path) -> std::io::Result<()> {
    if std::fs::remove_dir_all(folder).is_ok() {
        return Ok(());
    }
    let mut folders = vec![folder.to_owned()];
    while let Some(at) = folders.pop() {
        let open = <std::fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o700);
        std::fs::set_permissions(&at, open)?;
        for entry in at.read_dir()? {
            let entry = entry?;
            // Not for a link to a folder.
            if entry.file_type()?.is_dir() {
                folders.push(entry.path());
            }
        }
    }
    std::fs::remove_dir_all(folder)
}

/// Waits for a turn at something that one rv does at a time. It lasts until
/// the file is dropped.
///
/// # Errors
///
/// When the lock cannot be made.
pub fn turn(paths: &Paths, at: &str) -> Result<File> {
    let folder = paths.boxes();
    private_folder(&folder).map_err(Error::file("Making", &folder))?;
    let lock = open_lock(&folder, &format!("{at}.lock"))?;
    lock.lock().map_err(Error::file("Locking", &folder))?;
    Ok(lock)
}

/// The same without waiting. `None` when it is somebody else's turn.
///
/// # Errors
///
/// When the lock cannot be made.
pub fn try_turn(paths: &Paths, at: &str) -> Result<Option<File>> {
    let folder = paths.boxes();
    private_folder(&folder).map_err(Error::file("Making", &folder))?;
    let lock = open_lock(&folder, &format!("{at}.lock"))?;
    match lock.try_lock() {
        Ok(()) => Ok(Some(lock)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(why)) => Err(Error::file("Locking", &folder)(why)),
    }
}

fn all(paths: &Paths) -> PathBuf {
    paths.boxes().join("copies")
}

/// Where the home of an agent's boxes is, whether or not it is there.
#[must_use]
pub fn home_of(paths: &Paths, host: Host) -> PathBuf {
    paths.boxes().join("home").join(host.word())
}

/// The agent's home on this computer: one for every box it gets.
///
/// # Errors
///
/// When it cannot be made.
pub fn home(paths: &Paths, host: Host) -> Result<PathBuf> {
    let home = home_of(paths, host);
    if !home.exists() {
        // Made whole before any box can put a link in it.
        let new = home.with_file_name(format!(".{}-{}", host.word(), std::process::id()));
        private_folder(&new.join(".rv/bin")).map_err(Error::file("Making", &new))?;
        let placed =
            std::fs::write(new.join(".rv/bin/rv"), "").and_then(|()| std::fs::rename(&new, &home));
        if placed.is_err() {
            // Another start was first.
            let _ = std::fs::remove_dir_all(&new);
        }
    }
    home.canonicalize().map_err(Error::file("Making", &home))
}

/// Where files wait that did not come home.
#[must_use]
pub fn held(paths: &Paths) -> PathBuf {
    paths.root().join("held")
}

/// Work that came home while nobody was looking. `rv` alone tells it once.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Away {
    /// The agent.
    pub host: Host,
    /// The project.
    pub project: PathBuf,
    /// When its box ended.
    pub at: Timestamp,
    /// What came home, or why nothing did.
    pub landed: std::result::Result<Landed, String>,
}

impl Away {
    /// Leaves word of a run.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn leave(&self, paths: &Paths, id: &str) -> Result<()> {
        let folder = paths.boxes().join("away");
        private_folder(&folder).map_err(Error::file("Making", &folder))?;
        write(&folder.join(format!("{id}.json")), self)
    }

    /// The word of one run, taken away so that `rv` alone does not tell it
    /// again. `None` while there is none.
    #[must_use]
    pub fn take(paths: &Paths, id: &str) -> Option<Self> {
        let path = paths.boxes().join("away").join(format!("{id}.json"));
        let away = read::<Self>(&path)?;
        let _ = std::fs::remove_file(&path);
        Some(away)
    }

    /// Everything since the last call, the oldest first.
    #[must_use]
    pub fn read(paths: &Paths) -> Vec<Self> {
        let folder = paths.boxes().join("away");
        let mut all: Vec<Self> = Vec::new();
        for name in names(&folder).unwrap_or_default() {
            let path = folder.join(name);
            all.extend(read::<Self>(&path));
            let _ = std::fs::remove_file(&path);
        }
        all.sort_by_key(|away| away.at);
        all
    }
}

/// The names in a folder, without hidden ones. None at all when there is no
/// folder.
fn names(folder: &Path) -> Result<Vec<String>> {
    let entries = match folder.read_dir() {
        Err(why) if why.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries.map_err(Error::file("Reading", folder))?,
    };
    let names = entries.flatten().filter_map(|entry| entry.file_name().into_string().ok());
    Ok(names.filter(|name| !name.starts_with('.')).collect())
}

fn open_lock(folder: &Path, name: &str) -> Result<File> {
    let path = folder.join(name);
    let file = File::options().create(true).truncate(false).write(true).open(&path);
    file.map_err(Error::file("Locking", &path))
}

pub(crate) fn write(path: &Path, what: &impl Serialize) -> Result<()> {
    let damaged =
        |why: serde_json::Error| Error::Damaged { path: path.to_owned(), why: why.to_string() };
    let text = serde_json::to_vec(what).map_err(damaged)?;
    let half = path.with_extension("half");
    let written = File::create(&half).and_then(|mut file| {
        std::io::Write::write_all(&mut file, &text)?;
        file.sync_all()?;
        std::fs::rename(&half, path)
    });
    written.map_err(Error::file("Writing", path))
}

pub(crate) fn read<T: for<'de> Deserialize<'de>>(path: &Path) -> Option<T> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn world() -> (tempfile::TempDir, Paths) {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv"), home.path());
        (home, paths)
    }

    fn record(run: &Run, project: &Path) -> Record {
        std::fs::create_dir_all(project).unwrap();
        let (copy, _) = ProjectCopy::make(project, run.folder()).unwrap();
        Record {
            host: Host::Claude,
            started_at: Timestamp::now(),
            copy,
            keys: Vec::new(),
            seat: None,
        }
    }

    #[test]
    fn a_run_is_left_behind_when_nobody_holds_it() {
        let (home, paths) = world();
        let first = Run::begin(&paths).unwrap();
        let second = Run::begin(&paths).unwrap();
        second.write(&record(&second, &home.path().join("shop"))).unwrap();
        let others = Run::others(&paths).unwrap();
        assert_eq!((others.left.len(), others.count), (0, 2));
        let id = second.id.clone();
        drop((first, second));
        // Another test that starts a program holds a copy of the locks until
        // that program runs.
        let others = (0..200)
            .map(|_| {
                std::thread::sleep(Duration::from_millis(5));
                Run::others(&paths).unwrap()
            })
            .find(|others| others.count == 0)
            .unwrap();
        assert_eq!(others.left.len(), 2);
        let with_work: Vec<_> = others.left.iter().filter_map(Run::record).collect();
        assert_eq!(with_work.len(), 1);
        drop(others);
        let run = Run::take_over(&paths, &id).unwrap();
        run.done().unwrap();
        assert!(Run::take_over(&paths, &id).is_none());
        assert_eq!(Run::others(&paths).unwrap().left.len(), 1);
    }

    #[test]
    fn an_update_leaves_an_open_box_as_it_is() {
        let (_home, paths) = world();
        let installed = paths.helpers().join("rv-linux");
        std::fs::create_dir_all(paths.helpers()).unwrap();
        std::fs::write(&installed, "old").unwrap();
        let run = Run::begin(&paths).unwrap();
        let guard = run.guard(&paths).unwrap();
        std::fs::write(paths.helpers().join("new"), "new").unwrap();
        std::fs::rename(paths.helpers().join("new"), &installed).unwrap();
        assert_eq!(std::fs::read(guard).unwrap(), b"old");
        run.done().unwrap();
        assert_eq!(std::fs::read(installed).unwrap(), b"new");
    }

    #[test]
    fn a_folder_that_a_box_shut_goes_too() {
        let (home, paths) = world();
        let run = Run::begin(&paths).unwrap();
        let shut = run.folder().join("work/a/b");
        std::fs::create_dir_all(&shut).unwrap();
        let outside = home.path().join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("file"), "x").unwrap();
        std::os::unix::fs::symlink(&outside, shut.join("link")).unwrap();
        let none = std::os::unix::fs::PermissionsExt::from_mode(0o0);
        std::fs::set_permissions(shut.parent().unwrap(), none).unwrap();
        run.done().unwrap();
        assert_eq!(std::fs::read(outside.join("file")).unwrap(), b"x");
        assert_eq!(std::fs::read_dir(all(&paths)).unwrap().count(), 0);
    }

    #[test]
    fn word_is_told_once() {
        let (home, paths) = world();
        let away = |second: i64, landed| Away {
            host: Host::Codex,
            project: home.path().join("api"),
            at: Timestamp::from_second(second).unwrap(),
            landed,
        };
        away(20, Ok(Landed::default())).leave(&paths, "a").unwrap();
        away(10, Err("The disk is full.".into())).leave(&paths, "b").unwrap();
        let told = Away::read(&paths);
        assert_eq!(told.len(), 2);
        assert!(told[0].landed.is_err());
        assert!(Away::read(&paths).is_empty());
    }

    #[test]
    fn a_home_is_made_once() {
        let (_home, paths) = world();
        let first = home(&paths, Host::Pi).unwrap();
        std::fs::write(first.join("sign-in"), "x").unwrap();
        assert_eq!(home(&paths, Host::Pi).unwrap(), first);
        assert!(first.join("sign-in").exists() && first.join(".rv/bin/rv").exists());
    }
}
