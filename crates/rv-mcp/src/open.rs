//! The apps that have rv's servers right now.
//!
//! An app reads its list of servers when it starts, so one that was open
//! before rv came has none of them yet. Only a running gateway proves that an
//! app has them: each writes one small file for as long as it runs.

use std::path::{Path, PathBuf};

use rv_core::App;
use serde::{Deserialize, Serialize};

use crate::activity::is_running;
use crate::files;

/// An app that is open, and started rv for its servers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Open {
    /// Which app.
    pub app: App,
    /// The folder it works in, when rv could see that.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder: Option<PathBuf>,
    /// Whether it is in a box, whose project is the folder.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub in_box: bool,
    /// The rv that answers it.
    pid: u32,
}

/// An app is open. It is closed when this is dropped.
pub(crate) struct Seen(PathBuf);

/// Says that an app is open. It gets its servers also when that cannot be
/// written down.
pub(crate) fn begin(folder: &Path, app: App, at: Option<&Path>, in_box: bool) -> Seen {
    let file = files::fresh(&place(folder));
    let open = Open { app, folder: at.map(Path::to_owned), in_box, pid: std::process::id() };
    let _ = files::write(&file, &open);
    Seen(file)
}

impl Drop for Seen {
    fn drop(&mut self) {
        let _ = files::delete(&self.0);
    }
}

fn place(folder: &Path) -> PathBuf {
    folder.join("open")
}

/// Every app that is open with rv's servers, each app and folder once.
#[must_use]
pub fn all(folder: &Path) -> Vec<Open> {
    let files = std::fs::read_dir(place(folder)).into_iter().flatten().flatten();
    let mut all: Vec<Open> = Vec::new();
    for file in files {
        let Some(open) = files::read::<Open>(&file.path()).ok().flatten() else { continue };
        if !is_running(open.pid) {
            // Its rv was killed.
            let _ = files::delete(&file.path());
            continue;
        }
        let is_same = |one: &Open| {
            (one.app, one.in_box, &one.folder) == (open.app, open.in_box, &open.folder)
        };
        if !all.iter().any(is_same) {
            all.push(open);
        }
    }
    all.sort_by(|a, b| {
        (a.in_box, a.app.word(), &a.folder).cmp(&(b.in_box, b.app.word(), &b.folder))
    });
    all
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_app_is_seen_while_it_is_open() {
        let home = tempfile::tempdir().unwrap();
        assert!(all(home.path()).is_empty());
        let shop = Path::new("/h/shop");
        let boxed = begin(home.path(), App::Claude, Some(shop), true);
        let first = begin(home.path(), App::Codex, Some(shop), false);
        let second = begin(home.path(), App::Codex, Some(shop), false);
        let seen: Vec<_> = all(home.path()).into_iter().map(|one| (one.app, one.in_box)).collect();
        assert_eq!(seen, [(App::Codex, false), (App::Claude, true)]);
        drop((boxed, first));
        assert_eq!(all(home.path()).len(), 1);
        drop(second);
        assert!(all(home.path()).is_empty());
    }

    #[test]
    fn a_killed_rv_leaves_no_app_behind() {
        let home = tempfile::tempdir().unwrap();
        let mut child = std::process::Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        let open = Open { app: App::Cursor, folder: None, in_box: false, pid: child.id() };
        files::write(&place(home.path()).join("1.json"), &open).unwrap();
        assert!(all(home.path()).is_empty());
        assert_eq!(std::fs::read_dir(place(home.path())).unwrap().count(), 0);
    }
}
