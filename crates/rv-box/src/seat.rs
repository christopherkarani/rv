//! Where OpenCode and Codex keep what only one computer at a time may use.
//!
//! All boxes of an agent share its home, and every box is a computer of its
//! own. OpenCode has a program in the background that writes its address down
//! in that home, and ends when it finds another address there. It also has its
//! chats in a database, which two computers damage when both write into it.
//! With two boxes open, each ended the other's program every few seconds, and
//! went on with the other's chats in its own project. So each open box has a
//! seat of its own in the home, with a database and a folder for the rest.
//!
//! Codex has several databases there, and two boxes damaged them within a
//! minute. A new seat of Codex begins without any: Codex reads its chats again
//! from their own files, which all boxes share. Its program in the background
//! is left out in every box (`box-inside` says so).
//!
//! Claude and Pi keep their chats in files of their own, one for each, and
//! two boxes of them did no harm to each other.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::File;
use std::path::Path;

use rv_core::{Error, Host, Paths, Result};

use crate::HOME_INSIDE;
use crate::run::{Run, try_turn};

/// A box's place in its agent's home, for as long as the file is held.
#[derive(Debug)]
pub struct Seat {
    /// 1 is where the agent keeps things by itself.
    pub number: u32,
    host: Host,
    lock: File,
}

impl Seat {
    /// A free seat: the one where this project's chats are, or else the first.
    /// `None` for an agent that needs none. One start at a time asks for it.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be read or written.
    pub fn take(paths: &Paths, host: Host, project: &Path) -> Result<Option<Self>> {
        if !matches!(host, Host::Opencode | Host::Codex) {
            return Ok(None);
        }
        // A box of an rv that knew no seats is on the first one.
        let is_old = Run::others(paths)?
            .at_work
            .iter()
            .any(|other| other.record.host == host && other.record.seat.is_none());
        let file = paths.boxes().join("seats.json");
        let mut known: BTreeMap<String, u32> = std::fs::read(&file)
            .ok()
            .and_then(|text| serde_json::from_slice(&text).ok())
            .unwrap_or_default();
        // Each agent has its own seats. OpenCode was here first, and its projects
        // stand in the file without a name before them.
        let project = match host {
            Host::Opencode => project.to_string_lossy().into_owned(),
            _ => format!("{}:{}", host.word(), project.display()),
        };
        let last = known.get(&project).copied();
        for number in last.into_iter().chain(1..) {
            if is_old && number == 1 {
                continue;
            }
            let Some(lock) = try_turn(paths, &format!("seat-{}-{number}", host.word()))? else {
                continue;
            };
            if last.is_none() {
                known.insert(project, number);
                let half = file.with_extension("half");
                serde_json::to_vec(&known)
                    .map_err(std::io::Error::from)
                    .and_then(|text| std::fs::write(&half, text))
                    .and_then(|()| std::fs::rename(&half, &file))
                    .map_err(Error::file("Writing", &file))?;
            }
            return Ok(Some(Self { number, host, lock }));
        }
        Err(Error::NotHere("Too many boxes are open.".to_owned()))
    }

    /// What tells the agent of its seat.
    #[must_use]
    pub fn environment(&self) -> Vec<(String, OsString)> {
        if self.number == 1 {
            return Vec::new();
        }
        if self.host == Host::Codex {
            let folder = format!("{HOME_INSIDE}/.codex/seat-{}", self.number);
            return vec![("CODEX_SQLITE_HOME".to_owned(), folder.into())];
        }
        let name = format!("opencode-{}", self.number);
        [
            ("OPENCODE_DB", format!("{HOME_INSIDE}/.local/share/opencode/{name}.db")),
            ("XDG_STATE_HOME", format!("{HOME_INSIDE}/.local/state/{name}")),
        ]
        .map(|(variable, value)| (variable.to_owned(), value.into()))
        .to_vec()
    }

    /// Lets the program that starts next hold the seat too, and with it the
    /// box, also when this rv is gone.
    ///
    /// # Errors
    ///
    /// When the system says no.
    pub fn hand_on(&self) -> Result<()> {
        rustix::io::fcntl_setfd(&self.lock, rustix::io::FdFlags::empty())
            .map_err(|why| Error::file("Locking", Path::new("a seat"))(why.into()))
    }
}

#[cfg(test)]
mod tests {
    use jiff::Timestamp;

    use super::*;
    use crate::ProjectCopy;
    use crate::run::Record;

    fn number(seat: Option<&Seat>) -> u32 {
        seat.unwrap().number
    }

    #[test]
    fn a_box_from_before_the_seats_is_on_the_first() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv"), home.path());
        let project = home.path().join("shop");
        std::fs::create_dir(&project).unwrap();
        let run = Run::begin(&paths).unwrap();
        let copy = ProjectCopy::make(&project, run.folder()).unwrap().0;
        let mut record = Record {
            host: Host::Opencode,
            started_at: Timestamp::now(),
            copy,
            keys: Vec::new(),
            seat: None,
        };
        run.write(&record).unwrap();
        let take = || Seat::take(&paths, Host::Opencode, Path::new("/new")).unwrap();
        assert_eq!(number(take().as_ref()), 2);
        record.seat = Some(3);
        run.write(&record).unwrap();
        let other = Seat::take(&paths, Host::Opencode, Path::new("/other")).unwrap();
        assert_eq!(number(other.as_ref()), 1);
    }
}
