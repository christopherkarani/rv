//! What each server did last, and what it does right now.
//!
//! The log has every call. This is what `rv mcp` shows without reading months
//! of it: one small file for a server's last call, and one for each call that
//! is not finished.

use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{App, Result};
use serde::{Deserialize, Serialize};

use crate::{Trouble, files};

/// One call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Call {
    /// Which server.
    pub server: String,
    /// Which of its tools.
    pub tool: String,
    /// Which app asked.
    pub app: App,
    /// When it began, or, for the last one, ended.
    pub at: Timestamp,
    /// The rv that passes it on.
    pid: u32,
}

/// A call that is going on. It is over when this is dropped.
pub(crate) struct Going {
    file: PathBuf,
    last: PathBuf,
    call: Call,
}

fn last_file(folder: &Path, server: &str) -> PathBuf {
    folder.join("last").join(format!("{server}.json"))
}

/// Says that a call has begun. Whoever cannot write that down still makes the
/// call.
pub(crate) fn begin(folder: &Path, server: &str, tool: &str, app: App) -> Going {
    let at = Timestamp::now();
    let (server, tool) = (server.to_owned(), tool.to_owned());
    let file = folder.join("now").join(format!("{}.json", rv_core::new_id(at)));
    let last = last_file(folder, &server);
    let call = Call { server, tool, app, at, pid: std::process::id() };
    let _ = files::write(&file, &call);
    Going { file, last, call }
}

impl Drop for Going {
    fn drop(&mut self) {
        self.call.at = Timestamp::now();
        let _ = files::write(&self.last, &self.call);
        let _ = files::delete(&self.file);
    }
}

/// The last finished call of a server.
#[must_use]
pub fn last(folder: &Path, server: &str) -> Option<Call> {
    files::read(&last_file(folder, server)).ok().flatten()
}

/// The calls that are going on.
#[must_use]
pub fn now(folder: &Path) -> Vec<Call> {
    let files = std::fs::read_dir(folder.join("now")).into_iter().flatten().flatten();
    let calls = files.filter_map(|file| {
        let call = files::read::<Call>(&file.path()).ok().flatten()?;
        if is_running(call.pid) {
            return Some(call);
        }
        // Its rv was killed.
        let _ = files::delete(&file.path());
        None
    });
    calls.collect()
}

fn is_running(pid: u32) -> bool {
    let pid = i32::try_from(pid).ok().and_then(rustix::process::Pid::from_raw);
    pid.is_some_and(|pid| rustix::process::test_kill_process(pid) != Err(rustix::io::Errno::SRCH))
}

fn trouble_file(folder: &Path, server: &str) -> PathBuf {
    folder.join("trouble").join(format!("{server}.json"))
}

/// An agent could not use a server, and that will not change by itself.
pub(crate) fn failed(folder: &Path, server: &str, why: &Trouble) {
    if why.stays() {
        let _ = files::write(&trouble_file(folder, server), why);
    }
}

/// A server works, or works again.
pub fn works(folder: &Path, server: &str) {
    let _ = files::delete(&trouble_file(folder, server));
}

/// Why agents could not use a server when they last tried.
#[must_use]
pub fn trouble(folder: &Path, server: &str) -> Option<Trouble> {
    files::read(&trouble_file(folder, server)).ok().flatten()
}

pub(crate) fn forget(folder: &Path, server: &str) -> Result<()> {
    works(folder, server);
    files::delete(&last_file(folder, server))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_call_is_seen_while_it_runs_and_after() {
        let home = tempfile::tempdir().unwrap();
        assert!(last(home.path(), "tasks").is_none() && now(home.path()).is_empty());
        let going = begin(home.path(), "tasks", "remember", App::Cursor);
        let seen = now(home.path());
        assert_eq!((seen.len(), seen[0].tool.as_str()), (1, "remember"));
        assert!(last(home.path(), "tasks").is_none());
        drop(going);
        assert!(now(home.path()).is_empty());
        let call = last(home.path(), "tasks").unwrap();
        assert_eq!((call.app, call.tool.as_str()), (App::Cursor, "remember"));
        forget(home.path(), "tasks").unwrap();
        assert!(last(home.path(), "tasks").is_none());
    }

    #[test]
    fn trouble_is_known_until_it_is_over() {
        let home = tempfile::tempdir().unwrap();
        failed(home.path(), "linear", &Trouble::Slow);
        assert_eq!(trouble(home.path(), "linear"), None);
        for why in [Trouble::SignIn, Trouble::NotInstalled("npx".into()), Trouble::Stopped(None)] {
            failed(home.path(), "linear", &why);
            assert_eq!(trouble(home.path(), "linear"), Some(why));
        }
        works(home.path(), "linear");
        works(home.path(), "linear");
        assert_eq!(trouble(home.path(), "linear"), None);
    }

    #[test]
    fn a_killed_rv_leaves_no_call_behind() {
        let home = tempfile::tempdir().unwrap();
        let mut going = begin(home.path(), "tasks", "recall", App::Claude);
        let mut child = std::process::Command::new("true").spawn().unwrap();
        going.call.pid = child.id();
        child.wait().unwrap();
        files::write(&going.file, &going.call).unwrap();
        assert!(now(home.path()).is_empty() && !going.file.exists());
    }
}
