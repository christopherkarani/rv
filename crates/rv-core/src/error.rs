//! How rv fails. Every message is a full sentence a person can act on.

use std::path::{Path, PathBuf};

/// The result every rv crate returns.
pub type Result<T, E = Error> = std::result::Result<T, E>;

/// An rv failure, already worded for a person.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Error {
    /// Reading or writing a file failed.
    #[error("{doing} {} failed: {source}", path.display())]
    File {
        /// "Reading", "Writing", "Making", "Moving", …
        doing: &'static str,
        /// Which file.
        path: PathBuf,
        /// What the system said.
        source: std::io::Error,
    },
    /// A file rv owns has contents rv does not understand.
    #[error("{} is damaged: {why}", path.display())]
    Damaged {
        /// Which file.
        path: PathBuf,
        /// What is wrong with it.
        why: String,
    },
    /// The person named something that does not exist.
    #[error("{what}")]
    NotFound {
        /// The sentence, such as "No key called stripe.".
        what: String,
        /// The command that lists what does exist.
        try_this: Option<&'static str>,
    },
    /// The command line does not make sense.
    #[error("{what}")]
    Usage {
        /// The sentence.
        what: String,
        /// One example that works.
        try_this: Option<&'static str>,
    },
    /// A program rv depends on (git, msb, the agent) is missing or failed.
    #[error("{program} {why}")]
    Program {
        /// The program's name.
        program: String,
        /// "is not installed", "stopped with exit code 3: …".
        why: String,
    },
    /// This machine cannot do it.
    #[error("{0}")]
    NotHere(String),
    /// It weakens rv or hands out a key, and no person is here to say yes.
    #[error("Only a person can {deed}.")]
    NeedsPerson {
        /// "add a key", "take rv off this computer".
        deed: String,
        /// The agent that started the command, when there is one.
        by: Option<String>,
    },
}

impl Error {
    /// Wraps an I/O error with what was being done to which file.
    pub fn file(doing: &'static str, path: &Path) -> impl FnOnce(std::io::Error) -> Self {
        let path = path.to_path_buf();
        move |source| Self::File { doing, path, source }
    }

    /// The exit code `rv` ends with: 1 failed, 2 not there, 64 usage.
    #[must_use]
    pub const fn exit_code(&self) -> u8 {
        match self {
            Self::NotFound { .. } => 2,
            Self::Usage { .. } => 64,
            Self::File { .. }
            | Self::Damaged { .. }
            | Self::Program { .. }
            | Self::NotHere(_)
            | Self::NeedsPerson { .. } => 1,
        }
    }
}
