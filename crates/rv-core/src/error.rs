//! How rv fails. Every message is a full sentence a person can act on.

use std::path::{Path, PathBuf};

/// The result every rv crate returns.
pub type Result<T, E = Error> = std::result::Result<T, E>;

/// An rv failure, already worded for a person.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Error {
    /// Reading or writing a file failed.
    #[error("{doing} {} failed: {}", path.display(), said(source))]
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

/// `Permission denied`, without the system's number for it.
#[must_use]
pub fn said(source: &std::io::Error) -> String {
    let said = source.to_string();
    let number = source.raw_os_error().map(|number| format!(" (os error {number})"));
    number.and_then(|number| said.strip_suffix(&number).map(str::to_owned)).unwrap_or(said)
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

#[cfg(test)]
mod tests {
    use std::io;

    use super::*;

    #[test]
    fn a_person_reads_words_and_no_number() {
        let fails = |source| Error::file("Reading", Path::new("/a/b"))(source).to_string();
        // 13 is `EACCES`, on Linux and on a Mac.
        let shut = io::Error::from_raw_os_error(13);
        assert_eq!(fails(shut), "Reading /a/b failed: Permission denied");
        assert_eq!(fails(io::Error::other("it broke")), "Reading /a/b failed: it broke");
    }
}
