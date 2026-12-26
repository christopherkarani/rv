//! `contents.jsonl`: every file, link and folder in a copy, one per line, in
//! the order they are put back. The bytes themselves are in `files/`: one
//! numbered file each, readable only by their owner whatever the original
//! was, or a folder that was copied in one go (`w1`), with its files under
//! their own names. The original's mode is written here.

use std::io::{BufRead as _, BufReader};
use std::path::{Component, Path, PathBuf};

use rv_core::{Error, Result};
use serde::{Deserialize, Serialize};

use crate::files::Extra;
use crate::names;

pub(crate) const FILE: &str = "contents.jsonl";
pub(crate) const FILES: &str = "files";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Item {
    /// The place in `Copy::files` it belongs to.
    pub(crate) of: usize,
    /// Its path below that one's. Empty for that one itself.
    #[serde(default, skip_serializing_if = "is_empty", with = "names")]
    pub(crate) at: PathBuf,
    #[serde(flatten)]
    pub(crate) is: Is,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "is", rename_all = "kebab-case")]
pub(crate) enum Is {
    File {
        #[serde(flatten)]
        looks: Looks,
        /// Its file in `files/`. `None` when it was empty. Two names of one
        /// file have the same number.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kept: Option<Kept>,
        /// The file's own number on its disk, when it had more names than one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        inode: Option<(u64, u64)>,
    },
    Link {
        #[serde(with = "names")]
        to: PathBuf,
    },
    Folder {
        #[serde(flatten)]
        looks: Looks,
        /// Its name in `files/`, when it was copied in one go.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        whole: Option<Kept>,
    },
    /// No file was here.
    NoFile,
    /// No folder was here. Undo removes it when nothing is left in it.
    NoFolder,
}

/// Where something is in `files/`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub(crate) enum Kept {
    Number(u32),
    /// In a folder that was copied in one go: `w1/src/a.txt`.
    Within(#[serde(with = "names")] PathBuf),
}

impl Kept {
    /// Its path below `files`.
    pub(crate) fn below(&self, files: &Path) -> PathBuf {
        match self {
            Self::Number(number) => files.join(number.to_string()),
            Self::Within(at) => files.join(at),
        }
    }
}

impl Item {
    /// Whether it names nothing outside the place it belongs to.
    pub(crate) fn is_clean(&self) -> bool {
        let kept = match &self.is {
            Is::File { kept, .. } => kept.as_ref(),
            Is::Folder { whole, .. } => whole.as_ref(),
            _ => None,
        };
        let is_below = |path: &Path| path.components().all(|c| matches!(c, Component::Normal(_)));
        is_below(&self.at) && !matches!(kept, Some(Kept::Within(at)) if !is_below(at))
    }
}

/// What a file or folder has besides its contents.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Looks {
    /// The permission bits.
    pub(crate) mode: u32,
    /// When it was changed last: seconds and nanoseconds.
    pub(crate) time: (i64, i64),
    /// Extended attributes, in hex.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) extras: Vec<(String, String)>,
}

impl Looks {
    pub(crate) fn of(path: &Path, meta: &std::fs::Metadata) -> Self {
        use std::os::unix::fs::MetadataExt as _;
        let extras = crate::files::extras(path);
        Self {
            mode: meta.mode() & 0o7777,
            time: (meta.mtime(), meta.mtime_nsec()),
            extras: extras.iter().map(|(n, v)| (names::hex(n), names::hex(v))).collect(),
        }
    }

    pub(crate) fn extras(&self) -> Vec<Extra> {
        self.extras.iter().filter_map(|(n, v)| Some((names::bytes(n)?, names::bytes(v)?))).collect()
    }
}

fn is_empty(path: &Path) -> bool {
    path.as_os_str().is_empty()
}

/// Every item of a finished copy.
pub(crate) fn read(folder: &Path) -> Result<Vec<Item>> {
    let path = folder.join(FILE);
    let file = match std::fs::File::open(&path) {
        Ok(file) => file,
        // A copy that holds only branches has no list.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(Error::file("Reading", &path)(e)),
    };
    let lines = BufReader::new(file).split(b'\n');
    lines
        .map(|line| {
            let line = line.map_err(Error::file("Reading", &path))?;
            serde_json::from_slice(&line)
                .map_err(|e| Error::Damaged { path: path.clone(), why: e.to_string() })
        })
        .collect()
}
