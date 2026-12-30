//! Where OpenCode and Codex keep what only one computer at a time may use.
//!
//! All boxes of an agent in one project share its home there, and every box
//! is a computer of its own. OpenCode has a program in the background that writes its address down
//! in that home, and ends when it finds another address there. It also has its
//! chats in a database, which two computers damage when both write into it.
//! With two boxes open, each ended the other's program every few seconds, and
//! went on with the other's chats in its own project. So each open box has a
//! seat of its own in the home, with a database and a folder for the rest.
//!
//! Codex has several databases there, and two boxes damaged them within a
//! minute. A new seat of Codex begins without any: Codex reads its chats again
//! from their own files, which all its boxes in the project share. Its program in the background
//! is left out in every box (`box-inside` says so).
//!
//! Claude and Pi keep their chats in files of their own, one for each, and
//! two boxes of them did no harm to each other.

use std::ffi::OsString;
use std::fs::File;
use std::path::Path;

use rv_core::{Error, Host, Paths, Result};

use crate::HOME_INSIDE;
use crate::run::try_turn;

/// More boxes of one agent in one project than anybody opens.
const MOST: u32 = 64;

/// A box's place in its agent's home, for as long as the file is held.
#[derive(Debug)]
pub struct Seat {
    /// 1 is where the agent keeps things by itself.
    pub number: u32,
    host: Host,
    lock: File,
}

impl Seat {
    /// The first free seat in a project's home. `None` for an agent that
    /// needs none.
    ///
    /// # Errors
    ///
    /// When rv's folder cannot be written.
    pub fn take(paths: &Paths, host: Host, home: &Path) -> Result<Option<Self>> {
        if !matches!(host, Host::Opencode | Host::Codex) {
            return Ok(None);
        }
        let home = home.file_name().unwrap_or_default().to_string_lossy();
        for number in 1..=MOST {
            let at = format!("seat-{}-{home}-{number}", host.word());
            if let Some(lock) = try_turn(paths, &at)? {
                return Ok(Some(Self { number, host, lock }));
            }
        }
        Err(Error::NotHere("Too many boxes of this project are open.".to_owned()))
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
