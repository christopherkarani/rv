//! Where rv keeps its files.
//!
//! Everything sits in one folder, found from where the running binary is:
//! `<root>/bin/rv` means the folder is `<root>`. No environment variable can
//! move it, because a project's agent settings can set environment variables
//! for the hook, and that would let an agent point rv at an empty folder.

use std::path::{Path, PathBuf};

use crate::error::{Error, Result};

/// The folder's name inside the home folder while the Rust rv lives beside
/// the Swift one. The Swift rv owns `~/.config/rv` and `~/.rv`; this rv never
/// reads or writes either.
pub const ROOT_NAME: &str = ".rv2";

/// The command's name on `PATH` until the switch-over.
pub const COMMAND_NAME: &str = "rv2";

/// Every path rv uses, derived from one root.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Paths {
    root: PathBuf,
    home: PathBuf,
}

impl Paths {
    /// Paths under `root` for a person whose home folder is `home`. Tests use
    /// this with a temporary folder.
    #[must_use]
    pub fn at(root: impl Into<PathBuf>, home: impl Into<PathBuf>) -> Self {
        Self { root: root.into(), home: home.into() }
    }

    /// The installed rv's paths, from the location of the running binary.
    ///
    /// # Errors
    ///
    /// When the binary does not sit in `<home>/<ROOT_NAME>/bin/`.
    pub fn installed() -> Result<Self> {
        let exe = std::env::current_exe()
            .and_then(std::fs::canonicalize)
            .map_err(Error::file("Finding", Path::new("rv")))?;
        Self::from_binary(&exe).ok_or_else(|| {
            Error::NotHere(format!(
                "This rv runs from {}, not from an installed folder. Run {COMMAND_NAME} setup.",
                exe.display()
            ))
        })
    }

    /// The paths for a binary at `<home>/<ROOT_NAME>/bin/rv`.
    #[must_use]
    pub fn from_binary(binary: &Path) -> Option<Self> {
        let bin = binary.parent()?;
        let root = bin.parent()?;
        let home = root.parent()?;
        let placed = bin.file_name()? == "bin" && root.file_name()? == ROOT_NAME;
        placed.then(|| Self::at(root, home))
    }

    /// The home folder.
    #[must_use]
    pub fn home(&self) -> &Path {
        &self.home
    }

    /// rv's folder. Agents may not write here and may not read `keys/`.
    #[must_use]
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// The rv binary the hooks call by its full path.
    #[must_use]
    pub fn binary(&self) -> PathBuf {
        self.root.join("bin/rv")
    }

    /// Which packs and hosts are on.
    #[must_use]
    pub fn config(&self) -> PathBuf {
        self.root.join("config.json")
    }

    /// One JSON line per decision, one file per month.
    #[must_use]
    pub fn log(&self) -> PathBuf {
        self.root.join("log")
    }

    /// Copies kept for `rv undo`, one folder per command.
    #[must_use]
    pub fn undo(&self) -> PathBuf {
        self.root.join("undo")
    }

    /// Key names, where each may go, and (only without a system keychain) the
    /// encrypted values.
    #[must_use]
    pub fn keys(&self) -> PathBuf {
        self.root.join("keys")
    }

    /// The MCP servers every agent shares: which they are, and what each one
    /// offers. Never a key or a sign-in.
    #[must_use]
    pub fn servers(&self) -> PathBuf {
        self.root.join("mcp")
    }

    /// The website sign-ins that box browsers have, sealed.
    #[must_use]
    pub fn browser(&self) -> PathBuf {
        self.root.join("browser")
    }

    /// Anonymous counts that wait to be sent. Not there when nothing is sent.
    #[must_use]
    pub fn analytics(&self) -> PathBuf {
        self.root.join("analytics")
    }

    /// What `rv term` remembers from one look to the next.
    #[must_use]
    pub fn term(&self) -> PathBuf {
        self.root.join("term.json")
    }

    /// The boxes' image, the agents' homes and the copies of projects.
    #[must_use]
    pub fn boxes(&self) -> PathBuf {
        self.root.join("box")
    }

    /// The versions before this one, a folder each, for `rv upgrade --undo`.
    #[must_use]
    pub fn before(&self) -> PathBuf {
        self.root.join("before")
    }

    /// The programs beside rv: `rv-linux`, the guard for the inside of a box,
    /// and `msb` with its `libkrunfw`, which the first box gets.
    #[must_use]
    pub fn helpers(&self) -> PathBuf {
        self.root.join("lib")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn root_comes_from_the_binary() {
        let paths = Paths::from_binary(Path::new("/Users/ann/.rv2/bin/rv")).unwrap();
        assert_eq!(paths.home(), Path::new("/Users/ann"));
        assert_eq!(paths.config(), Path::new("/Users/ann/.rv2/config.json"));
        assert_eq!(paths.binary(), Path::new("/Users/ann/.rv2/bin/rv"));
    }

    #[test]
    fn a_stray_binary_has_no_folder() {
        assert_eq!(Paths::from_binary(Path::new("/tmp/target/release/rv")), None);
        assert_eq!(Paths::from_binary(Path::new("/Users/ann/.rv2/rv")), None);
    }

    #[test]
    fn nothing_lives_in_the_swift_rv_folders() {
        let paths = Paths::from_binary(Path::new("/Users/ann/.rv2/bin/rv")).unwrap();
        for path in [paths.config(), paths.log(), paths.undo(), paths.keys(), paths.boxes()] {
            assert!(!path.starts_with("/Users/ann/.config/rv"), "{}", path.display());
            assert!(!path.starts_with("/Users/ann/.rv"), "{}", path.display());
        }
    }
}
