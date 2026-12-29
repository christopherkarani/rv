//! What the branches of a repository point to, read from Git's own files.
//!
//! `git branch -D pr-12` loses nothing when the last commit of `pr-12` is
//! also the last commit of another branch, or on the remote.

use std::collections::HashMap;
use std::fs::File;
use std::io::Read as _;
use std::path::{Path, PathBuf};

const MOST_BYTES: u64 = 8 * 1024 * 1024;
const MOST_REFS: usize = 20_000;

/// Whether the last commit of each of these local branches is kept somewhere
/// that is not one of them. No when there is a doubt.
pub(super) fn are_kept(folder: &Path, branches: &[&str]) -> bool {
    all(folder).is_some_and(|refs| {
        let own = |name: &str| {
            name.strip_prefix("refs/heads/").is_some_and(|name| branches.contains(&name))
        };
        // A stash goes, and a bisect ends.
        let keeps = |name: &str| {
            ["refs/heads/", "refs/remotes/", "refs/tags/", "FETCH_HEAD"]
                .iter()
                .any(|start| name.starts_with(start))
                && !own(name)
        };
        !branches.is_empty()
            && branches.iter().all(|branch| {
                let tip = refs.get(&format!("refs/heads/{branch}"));
                tip.is_some_and(|tip| {
                    refs.iter().any(|(name, commit)| commit == tip && keeps(name))
                })
            })
    })
}

/// Every reference and the commit it points to.
fn all(folder: &Path) -> Option<HashMap<String, String>> {
    let git = folder.ancestors().map(|above| above.join(".git")).find(|git| git.exists())?;
    let git = if git.is_dir() {
        git
    } else {
        // `gitdir: /home/ann/shop/.git/worktrees/a`
        let to = PathBuf::from(text(&git)?.strip_prefix("gitdir:")?.trim());
        git.parent()?.join(to)
    };
    let common = text(&git.join("commondir")).map(|to| git.join(to.trim()));
    let mut refs = HashMap::new();
    // What was fetched last is on the remote: `gh pr checkout 12`.
    if let Some(fetched) = text(&git.join("FETCH_HEAD")) {
        for (at, line) in fetched.lines().enumerate() {
            let commit = line.split_whitespace().next().filter(|commit| is_commit(commit));
            // `'refs/pull/12/head' of github.com:ann/shop`, and no folder.
            let is_far = line.split_once("' of ").is_some_and(|(_, from)| from.contains(':'));
            if let Some(commit) = commit.filter(|_| is_far) {
                refs.insert(format!("FETCH_HEAD {at}"), commit.to_owned());
            }
        }
    }
    let git = common.unwrap_or(git);
    if !git.join("refs").is_dir() || git.join("reftable").exists() {
        return None;
    }
    for line in text(&git.join("packed-refs")).unwrap_or_default().lines() {
        if let Some((commit, name)) = line.split_once(' ').filter(|(commit, _)| is_commit(commit)) {
            refs.insert(name.trim().to_owned(), commit.to_owned());
        }
    }
    let mut folders = vec![git.join("refs")];
    let mut left = MOST_REFS;
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(&folder).ok()?.flatten() {
            left = left.checked_sub(1)?;
            let path = entry.path();
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                folders.push(path);
                continue;
            }
            let name = path.strip_prefix(&git).ok().and_then(Path::to_str).map(str::to_owned);
            // `ref: refs/remotes/origin/main` points to another one of these.
            let commit = text(&path).map(|commit| commit.trim().to_owned());
            if let (Some(name), Some(commit)) = (name, commit.filter(|commit| is_commit(commit))) {
                refs.insert(name, commit);
            }
        }
    }
    Some(refs)
}

fn is_commit(text: &str) -> bool {
    matches!(text.len(), 40 | 64) && text.chars().all(|c| c.is_ascii_hexdigit())
}

fn text(place: &Path) -> Option<String> {
    // Asked before it is opened: opening a pipe would wait for its writer.
    if !place.metadata().is_ok_and(|it| it.is_file() && it.len() <= MOST_BYTES) {
        return None;
    }
    let mut text = String::new();
    File::open(place).ok()?.take(MOST_BYTES).read_to_string(&mut text).ok()?;
    Some(text)
}
