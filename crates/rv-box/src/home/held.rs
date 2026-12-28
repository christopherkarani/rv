//! What a box brought along and rv kept aside. `rv held` shows it, and a
//! person can still let a file in.
//!
//! Each landing has a folder for its files and a note beside it, which says
//! whose they are and where they belong.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Error, Host, Result, new_id};
use rv_undo::{Budget, Keeper, Kind, Loss};
use serde::{Deserialize, Serialize};

use super::land::{Held, Landed, held_as, in_folder};
use super::place::{Place, Ready};
use crate::run;
use crate::tree::{self, Seen, Take, What};

/// The note beside the files of one landing.
#[derive(Debug, Serialize, Deserialize)]
struct Note {
    at: Timestamp,
    host: Host,
    project: PathBuf,
    files: Vec<Held>,
}

/// Writes the note, so that the files can be found again.
pub(super) fn note(landed: &Landed, host: Host, project: &Path) -> Result<()> {
    let Some(folder) = &landed.held_in else { return Ok(()) };
    let files = landed.held.clone();
    let note = Note { at: Timestamp::now(), host, project: project.to_owned(), files };
    run::write(&folder.with_extension("json"), &note)
}

/// One thing that waits outside the project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Waiting {
    /// When its box ended.
    pub at: Timestamp,
    /// The agent of that box.
    pub host: Host,
    /// Where it belongs.
    pub project: PathBuf,
    /// Its path there, and why it did not come home.
    pub held: Held,
    /// Where it is now.
    pub file: PathBuf,
    /// The same file from boxes before that one.
    older: Vec<PathBuf>,
}

/// What stands in the project where a file would go.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stands {
    /// Nothing.
    Nothing,
    /// The very same.
    Same,
    /// Something else.
    Other,
    /// The project itself is gone.
    NoProject,
}

/// Everything that waits in `folder`, newest first. Of a file that several
/// boxes brought, only the newest.
#[must_use]
pub fn waiting(folder: &Path) -> Vec<Waiting> {
    let entries = folder.read_dir().into_iter().flatten().flatten().map(|entry| entry.path());
    let is_note = |path: &PathBuf| path.extension().is_some_and(|end| end == "json");
    let read = |path: PathBuf| Some((path.with_extension(""), run::read::<Note>(&path)?));
    let mut notes: Vec<(PathBuf, Note)> = entries.filter(is_note).filter_map(read).collect();
    notes.sort_by(|(a, one), (b, other)| (other.at, b).cmp(&(one.at, a)));
    let mut all: Vec<Waiting> = Vec::new();
    let mut seen: HashMap<(PathBuf, PathBuf), usize> = HashMap::new();
    for (folder, note) in notes {
        for held in note.files {
            let file = held_as(&folder.join(&held.path));
            if file.symlink_metadata().is_err() {
                continue;
            }
            // Commits of two boxes are never the same thing.
            let newest = held.runs.as_ref().map(|_| (note.project.clone(), held.path.clone()));
            if let Some(newest) = newest {
                if let Some(newer) = seen.get(&newest).and_then(|at| all.get_mut(*at)) {
                    newer.older.push(file);
                    continue;
                }
                seen.insert(newest, all.len());
            }
            let (project, older) = (note.project.clone(), Vec::new());
            all.push(Waiting { at: note.at, host: note.host, project, held, file, older });
        }
    }
    all
}

impl Waiting {
    /// Whether a person can let it in. What could not come home for another
    /// reason than that this computer would run it stays where it is.
    #[must_use]
    pub const fn can_come(&self) -> bool {
        self.held.runs.is_some()
    }

    /// Its full path in the project.
    #[must_use]
    pub fn goes_to(&self) -> PathBuf {
        self.project.join(&self.held.path)
    }

    /// What is in its place now.
    #[must_use]
    pub fn stands(&self) -> Stands {
        if !self.project.is_dir() {
            return Stands::NoProject;
        }
        let there = self.goes_to();
        match (tree::look(&self.file), tree::look(&there)) {
            (_, Ok(None)) => Stands::Nothing,
            (Ok(Some(ours)), Ok(Some(theirs))) if is_same(self, &ours, &theirs) => Stands::Same,
            _ => Stands::Other,
        }
    }

    /// Puts it into the project. What it replaces is kept first, and the id
    /// of that copy comes back. The caller has the turn.
    ///
    /// # Errors
    ///
    /// When it cannot be kept or written. The project is as it was then.
    pub fn let_in(&self, keeper: &Keeper, command: &str) -> Result<String> {
        let there = self.goes_to();
        let no = |why: &str| Error::NotHere(format!("{} {why}", self.held.path.display()));
        if !self.can_come() {
            return Err(no("can't come into the project like this."));
        }
        let id = new_id(Timestamp::now());
        Place::clear(&self.project);
        let mut place =
            Place::open(&self.project, &id).map_err(Error::file("Writing", &self.project))?;
        let now = tree::look(&there).map_err(Error::file("Reading", &there))?;
        let is_folder = |seen: &Seen| seen.what == What::Folder;
        let ours = tree::look(&self.file).map_err(Error::file("Reading", &self.file))?;
        let ours = ours.ok_or_else(|| no("isn't there any more."))?;
        if now.as_ref().is_some_and(is_folder) || (is_folder(&ours) && now.is_some()) {
            return Err(no("is in the project already, and rv doesn't mix two folders."));
        }
        let (ready, new) = self.ready(&mut place, &ours)?;
        let loss = if now.is_some() { Loss::Exactly(vec![there.clone()]) } else { Loss::New(new) };
        let keeper = keeper.clone().started_in(&self.project);
        let kept = keeper.keep(&id, self.host, command, &vec![loss].into(), Budget::unlimited())?;
        let is_kept = kept.is_some_and(|copy| {
            let mut files = copy.files.iter();
            now.is_none() || files.any(|file| file.was_at == there && file.kind != Kind::Nothing)
        });
        if !is_kept {
            return Err(no("stays outside: rv couldn't keep a copy of the one that is there."));
        }
        let is_in = place.put(&ready, &self.held.path, now.as_ref());
        if !is_in.map_err(Error::file("Writing", &there))? {
            return Err(no("changed in the project just now. Look at it again."));
        }
        // It is in the project; one more in rv's folder does no harm.
        let _ = self.delete();
        Ok(id)
    }

    /// Gets it ready in the project, and says which names are new.
    fn ready(&self, place: &mut Place, ours: &Seen) -> Result<(Ready, Vec<PathBuf>)> {
        let there = self.goes_to();
        let failed = Error::file("Copying", &self.file);
        match &ours.what {
            What::File => {
                let ready = place.file(&self.file, None, ours.mode | 0o600).map_err(failed)?;
                Ok((ready, vec![there]))
            }
            What::Link(target) => Ok((place.link(target).map_err(failed)?, vec![there])),
            What::Folder => {
                const WHOLE: &str = "whole";
                copy_back(&self.file, &place.stage().join(WHOLE)).map_err(failed)?;
                let names = tree::read(&place.stage().join(WHOLE), |_, _, _| Take::All)?;
                let new = names.iter().map(|(path, seen)| match seen.what {
                    What::Folder => in_folder(&there.join(path)),
                    _ => there.join(path),
                });
                Ok((Place::made(WHOLE), new.chain([in_folder(&there)]).collect()))
            }
            What::Other => Err(Error::NotHere(format!("{} is no file.", self.file.display()))),
        }
    }

    /// Deletes it, and the ones that older boxes brought. It does not come
    /// back.
    ///
    /// # Errors
    ///
    /// When it cannot be deleted.
    pub fn delete(&self) -> Result<()> {
        for file in self.older.iter().chain([&self.file]) {
            let is_folder = file.symlink_metadata().is_ok_and(|meta| meta.is_dir());
            let gone =
                if is_folder { std::fs::remove_dir_all(file) } else { std::fs::remove_file(file) };
            gone.map_err(Error::file("Deleting", file))?;
            self.sweep(file);
        }
        Ok(())
    }

    /// Removes the folders that are empty now, and with the last file of a
    /// landing its note.
    fn sweep(&self, file: &Path) {
        let depth = self.held.path.components().count();
        for folder in file.ancestors().skip(1).take(depth) {
            // It fails on the first one that holds something else.
            if std::fs::remove_dir(folder).is_err() {
                return;
            }
        }
        if let Some(landing) = file.ancestors().nth(depth) {
            let _ = std::fs::remove_file(landing.with_extension("json"));
            let _ = landing.parent().map(std::fs::remove_dir);
        }
    }
}

fn is_same(waiting: &Waiting, ours: &Seen, theirs: &Seen) -> bool {
    match (&ours.what, &theirs.what) {
        (What::Link(one), What::Link(other)) => one == other,
        (What::File, What::File) => {
            ours.runs() == theirs.runs()
                && ours.size == theirs.size
                && std::fs::read(&waiting.file)
                    .is_ok_and(|one| std::fs::read(waiting.goes_to()).is_ok_and(|two| one == two))
        }
        _ => false,
    }
}

/// Copies a folder, and gives what [`held_as`] named otherwise its own name.
fn copy_back(from: &Path, to: &Path) -> std::io::Result<()> {
    std::fs::create_dir(to)?;
    for entry in from.read_dir()? {
        let entry = entry?;
        let name = entry.file_name();
        let own = if name == super::land::GIT_FROM_BOX { ".git".into() } else { name };
        let (from, to) = (entry.path(), to.join(own));
        match tree::look(&from)?.map(|seen| seen.what) {
            Some(What::Folder) => copy_back(&from, &to)?,
            Some(What::Link(target)) => std::os::unix::fs::symlink(target, &to)?,
            Some(What::File) => rv_undo::copy_file(&from, &to)?,
            Some(What::Other) | None => {}
        }
    }
    Ok(())
}
