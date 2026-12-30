//! What a box and rv tell each other: small files in a folder they share.
//!
//! An agent can write there too. So rv reads these as anything else that
//! comes from a box: bounded, without following links, and only to show it.

use std::fs::File;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Error, Host, Result};
use serde::{Deserialize, Serialize};

use crate::tree;

/// More than any note holds.
const MOST: u64 = 256 * 1024;

/// How far a box is.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Note {
    /// It runs.
    Booted,
    /// The installer of this agent's makers runs.
    Installing(Host),
    /// The agent can start.
    Ready {
        /// Whether it keeps a sign-in already.
        signed_in: bool,
    },
    /// It cannot, and why.
    Failed(String),
    /// The agent ended.
    Ended {
        /// What rv stopped in there.
        stops: Vec<Stopped>,
    },
}

/// Something rv stopped in a box, without a word on why: an agent could have
/// written this itself, and rv's advice must be rv's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stopped {
    /// The entry in the box's log.
    pub id: String,
    /// When.
    pub at: Timestamp,
    /// In which folder of the box.
    pub cwd: Option<PathBuf>,
    /// `shell`, `read` or `write`.
    pub kind: String,
    /// The command or path.
    pub what: String,
}

/// The folder of notes of one box.
#[derive(Debug, Clone)]
pub struct Talk {
    folder: PathBuf,
}

/// The box's last note.
const NOTE: &str = "note";
/// rv's word that the agent may draw now.
const GO: &str = "go";
/// The person's rule packs.
const CONFIG: &str = "config.json";
const LOOK: &str = "look.json";

impl Talk {
    /// The notes in a folder.
    #[must_use]
    pub fn at(folder: impl Into<PathBuf>) -> Self {
        Self { folder: folder.into() }
    }

    /// Where OpenCode's database from the home of earlier rv lies for a
    /// moment, so that the box takes its sign-ins: see [`crate::before`].
    #[must_use]
    pub fn opencode_before(&self) -> PathBuf {
        self.folder.join("opencode-before.db")
    }

    /// The box's side: leaves a note in place of the last one.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn say(&self, note: &Note) -> Result<()> {
        let path = self.folder.join(NOTE);
        let text = serde_json::to_vec(note)
            .map_err(|why| Error::Damaged { path: path.clone(), why: why.to_string() })?;
        self.put(NOTE, &text)
    }

    /// rv's side: the box's last note. `None` before the first one, and for
    /// anything that is not one.
    #[must_use]
    pub fn heard(&self) -> Option<Note> {
        serde_json::from_slice(&self.get(NOTE)?).ok()
    }

    /// rv's side: the agent may start.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn go(&self) -> Result<()> {
        self.put(GO, b"")
    }

    /// The box's side: whether rv said [`Self::go`].
    #[must_use]
    pub fn may_go(&self) -> bool {
        self.folder.join(GO).exists()
    }

    /// rv's side, before the box starts: the guard's settings.
    ///
    /// # Errors
    ///
    /// When they cannot be written.
    pub fn give_config(&self, text: &[u8]) -> Result<()> {
        self.put(CONFIG, text)
    }

    /// The box's side: the guard's settings, when the person has any.
    #[must_use]
    pub fn config(&self) -> Option<Vec<u8>> {
        self.get(CONFIG)
    }

    /// rv's side, before the box starts: how the agent looks outside.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn give_look(&self, text: &[u8]) -> Result<()> {
        self.put(LOOK, text)
    }

    /// The box's side: how the agent looks outside, when the person chose it.
    #[must_use]
    pub fn look(&self) -> Option<Vec<u8>> {
        self.get(LOOK)
    }

    fn put(&self, name: &str, bytes: &[u8]) -> Result<()> {
        let path = self.folder.join(name);
        let half = self.folder.join(format!(".{name}"));
        // Never into what stands there: a link of the box's leads anywhere.
        let _ = std::fs::remove_file(&half);
        File::create_new(&half)
            .and_then(|mut file| file.write_all(bytes))
            .and_then(|()| std::fs::rename(&half, &path))
            .map_err(Error::file("Writing", &path))
    }

    fn get(&self, name: &str) -> Option<Vec<u8>> {
        read(&self.folder.join(name))
    }
}

fn read(path: &Path) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    let file = tree::open(path).ok()?;
    file.take(MOST + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= MOST).then_some(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_box_cannot_make_rv_write_somewhere_else() {
        let folder = tempfile::tempdir().unwrap();
        let outside = folder.path().join("profile");
        std::fs::write(&outside, "mine").unwrap();
        let shared = folder.path().join("talk");
        std::fs::create_dir(&shared).unwrap();
        for name in [GO, ".go"] {
            std::os::unix::fs::symlink(&outside, shared.join(name)).unwrap();
        }
        let talk = Talk::at(&shared);
        talk.go().unwrap();
        assert!(talk.may_go());
        assert_eq!(std::fs::read(&outside).unwrap(), b"mine");
        // A pipe would keep rv waiting.
        assert!(
            std::process::Command::new("mkfifo")
                .arg(shared.join(".go"))
                .status()
                .unwrap()
                .success()
        );
        talk.go().unwrap();
    }

    #[test]
    fn a_box_cannot_make_rv_read_something_else() {
        let folder = tempfile::tempdir().unwrap();
        let talk = Talk::at(folder.path());
        assert_eq!(talk.heard(), None);
        talk.say(&Note::Ready { signed_in: true }).unwrap();
        assert_eq!(talk.heard(), Some(Note::Ready { signed_in: true }));
        let note = folder.path().join(NOTE);
        let elsewhere = folder.path().join("secret");
        std::fs::rename(&note, &elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, &note).unwrap();
        assert_eq!(talk.heard(), None);
        std::fs::remove_file(&note).unwrap();
        // A pipe would keep rv waiting.
        assert!(std::process::Command::new("mkfifo").arg(&note).status().unwrap().success());
        assert_eq!(talk.heard(), None);
        std::fs::remove_file(&note).unwrap();
        std::fs::write(&note, vec![b' '; 300 * 1024]).unwrap();
        assert_eq!(talk.heard(), None);
    }
}
