//! Decides whether a call runs or stops.
//!
//! [`judge`] is the whole guard. It is a function of the call and of
//! [`Around`]; it reads no file, starts no process and keeps no state. The
//! order of the checks is written down in `rust/ARCHITECTURE.md`, "How the
//! guard decides", and is the order of the code in [`judge`].

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod args;
mod databases;
mod judge;
mod own_scripts;
pub mod places;
pub mod rules;
mod touches;
mod watch;

use std::path::PathBuf;

use rv_core::Config;

pub use databases::settings_files;
pub use judge::{judge, read};
pub use watch::{DEADLINE, judge_in_time};

/// What the guard needs to know besides the call. The caller finds these out;
/// the guard does no I/O.
#[derive(Debug, Clone)]
pub struct Around {
    /// Which packs are on.
    pub config: Config,
    /// The person's home folder.
    pub home: PathBuf,
    /// rv's own folder, which agents may not change.
    pub rv_root: PathBuf,
    /// The Git project the call starts in, when there is one.
    pub project: Option<PathBuf>,
    /// A folder, and a variable that its settings point at a database on
    /// another computer. Only for the commands that [`settings_files`] names.
    pub far_databases: Vec<(PathBuf, &'static str)>,
}
