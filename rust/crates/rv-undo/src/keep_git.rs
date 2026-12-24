//! Keeps what a `git` command would throw away.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use rv_core::Result;

use crate::git::{self, Git, parts};
use crate::keep::{Fate, Keeping};
use crate::{KeptGit, KeptReference, Target, Unknown};

/// Git's notes about a merge, a rebase or a row of commits in progress.
const IN_PROGRESS: [&str; 13] = [
    "MERGE_HEAD",
    "MERGE_MSG",
    "MERGE_MODE",
    "MERGE_RR",
    "MERGE_AUTOSTASH",
    "AUTO_MERGE",
    "CHERRY_PICK_HEAD",
    "REVERT_HEAD",
    "REBASE_HEAD",
    "SQUASH_MSG",
    "rebase-merge",
    "rebase-apply",
    "sequencer",
];

/// One line of `git status`.
struct Changed {
    path: PathBuf,
    /// Whether what is staged differs from the last commit.
    staged: bool,
    /// Whether the file differs from what is staged.
    edited: bool,
    /// Whether the last commit has no such file.
    is_new: bool,
}

#[derive(Default)]
struct Status {
    head: Option<String>,
    branch: Option<String>,
    changed: Vec<Changed>,
}

impl Keeping {
    fn git(&mut self, within: &Path) -> Option<Git> {
        match Git::open(within, self.home.as_deref(), self.limits.deadline) {
            Ok(git) => git,
            Err(why) => {
                self.missing.say(why);
                None
            }
        }
    }

    pub(crate) fn uncommitted(
        &mut self,
        within: &Path,
        only: Option<&[String]>,
        to: &Target,
    ) -> Result<()> {
        let mut names = Vec::new();
        if let Some(only) = only {
            // `git checkout main` reads as a file or a branch. Only a file
            // that is there can lose something.
            let special = |name: &str| name.starts_with(':') || name.contains(['*', '?', '[']);
            let there = |name: &str| special(name) || within.join(name).symlink_metadata().is_ok();
            // `git checkout a.txt b.txt`
            if let Target::Revision(first) = to
                && there(first)
            {
                names.push(first.clone());
            }
            names.extend(only.iter().filter(|name| there(name)).cloned());
            if names.is_empty() {
                return Ok(());
            }
        }
        let only = only.map(|_| names.as_slice());
        let Some(git) = self.git(within) else { return self.by_name(within, only) };
        let Some(top) = git.place.top.clone() else { return Ok(()) };
        let status = match self.status(&git, only.unwrap_or(&[])) {
            Ok(status) => status,
            Err(why) => {
                self.missing.say(format!("rv could not ask Git what is not committed: {why}."));
                return self.by_name(within, only);
            }
        };
        if git.setting("submodule.recurse") == Some("true") && only.is_none() {
            self.missing.say("Unsaved work in this project's submodules was not kept.".to_owned());
        }

        let then = self.target(&git, to, status.head.as_deref());
        let moved = match (&status.head, &then) {
            (Some(head), Some(then)) if head != then => {
                self.between(&git, head, then, only.unwrap_or(&[]))
            }
            _ => Vec::new(),
        };
        let from_staged = *to == Target::Staged;
        let lost = status.changed.iter().filter(|c| c.edited || (c.staged && !from_staged));
        let lost: Vec<&Changed> = lost.collect();
        let busy =
            only.is_none() && IN_PROGRESS.iter().any(|name| git.place.dir.join(name).exists());
        let unclear = *to == Target::Unclear;
        let stays = only.is_some() || then == status.head;
        if lost.is_empty() && moved.is_empty() && !busy && stays && !unclear {
            return Ok(());
        }

        if !(from_staged && only.is_some()) {
            let of_git = self.git.len();
            let staged = self.aside(&git.place.dir.join("index"))?;
            self.git.push(KeptGit {
                within: within.to_owned(),
                only: only.map(<[String]>::to_vec),
                head: status.head,
                branch: status.branch,
                then,
                staged,
            });
            if busy {
                for name in IN_PROGRESS {
                    self.take(&git.place.dir.join(name), Fate::Changed, Some(of_git))?;
                }
            }
        }
        for file in &lost {
            let path = top.join(&file.path);
            if path.symlink_metadata().is_err() {
                self.new_file(&path)?;
            } else {
                self.take(&path, if file.is_new { Fate::Deleted } else { Fate::Changed }, None)?;
            }
        }
        for name in moved {
            self.new_file(&top.join(name))?;
        }
        if unclear { self.by_name(within, only) } else { Ok(()) }
    }

    /// Without an answer from Git: every file the command names itself.
    fn by_name(&mut self, within: &Path, only: Option<&[String]>) -> Result<()> {
        let named = only.unwrap_or(&[]).iter().map(|name| within.join(name));
        for path in named.filter(|path| path.is_file()).collect::<Vec<_>>() {
            self.take(&path, Fate::Changed, None)?;
        }
        Ok(())
    }

    /// The commit the files will come from.
    fn target(&self, git: &Git, to: &Target, head: Option<&str>) -> Option<String> {
        let deadline = self.limits.deadline;
        match to {
            Target::Staged | Target::Head => head.map(str::to_owned),
            Target::Revision(name) => git.commit(name, deadline),
            Target::Start => {
                let starts = ["rebase-merge/orig-head", "rebase-apply/orig-head", "sequencer/head"];
                let text = starts
                    .iter()
                    .find_map(|name| std::fs::read_to_string(git.place.dir.join(name)).ok());
                text.map(|t| t.trim().to_owned()).or_else(|| head.map(str::to_owned))
            }
            Target::Unclear => None,
        }
    }

    /// The files that are not the same in two commits.
    fn between(&mut self, git: &Git, from: &str, to: &str, only: &[String]) -> Vec<PathBuf> {
        let words = [
            "diff-tree",
            "-r",
            "-z",
            "--name-only",
            "--no-renames",
            "--no-ext-diff",
            "--no-textconv",
            "--ignore-submodules=all",
            from,
            to,
        ];
        match git.ask_about(&words, only, self.limits.deadline) {
            Ok(names) => parts(&names).map(git::path).collect(),
            Err(why) => {
                self.missing.say(format!("rv could not ask Git which files change: {why}."));
                Vec::new()
            }
        }
    }

    fn status(&self, git: &Git, only: &[String]) -> std::result::Result<Status, String> {
        let words = [
            "status",
            "--porcelain=v2",
            "--branch",
            "-z",
            "--untracked-files=no",
            "--ignore-submodules=all",
            "--no-renames",
        ];
        let answer = git.ask_about(&words, only, self.limits.deadline)?;
        let mut status = Status::default();
        for line in parts(&answer) {
            if let Some(head) = line.strip_prefix(b"# branch.oid ") {
                status.head =
                    Some(String::from_utf8_lossy(head).into_owned()).filter(|h| h != "(initial)");
            } else if let Some(name) = line.strip_prefix(b"# branch.head ") {
                let name = String::from_utf8_lossy(name).into_owned();
                status.branch = (name != "(detached)").then(|| format!("refs/heads/{name}"));
            } else if let [kind @ (b'1' | b'u'), b' ', staged, edited, b' ', rest @ ..] = line {
                // `N... 100644 100644 100644 <hash> <hash> name`, with one
                // more of each for a file that did not merge.
                let before = if *kind == b'1' { 6 } else { 8 };
                let Some(name) = rest.splitn(before + 1, |b| *b == b' ').nth(before) else {
                    continue;
                };
                status.changed.push(Changed {
                    path: git::path(name),
                    staged: *staged != b'.',
                    edited: *edited != b'.' || *kind == b'u',
                    is_new: *staged == b'A' && *kind == b'1',
                });
            }
        }
        Ok(status)
    }

    /// `git clean`: files that Git does not know.
    pub(crate) fn unknown(
        &mut self,
        within: &Path,
        only: &[String],
        which: Unknown,
        folders: bool,
        projects: bool,
    ) -> Result<()> {
        let git = self.git(within).filter(|git| git.place.top.is_some());
        let Some(git) = git else { return Ok(()) };
        // Folders go too when they are named.
        let folders = folders || !only.is_empty();
        let mut words = vec!["ls-files", "-z", "--others", "--directory"];
        match which {
            Unknown::NotIgnored => words.push("--exclude-standard"),
            Unknown::All => {}
            Unknown::Ignored => words.extend(["--ignored", "--exclude-standard"]),
        }
        let deadline = self.limits.deadline;
        let ignored =
            ["ls-files", "-z", "--others", "--directory", "--ignored", "--exclude-standard"];
        let listed = git.ask_about(&words, only, deadline).and_then(|names| {
            // An ignored file in an unknown folder stays where it is.
            let has_folders = folders && parts(&names).any(|name| name.ends_with(b"/"));
            let stays = if which == Unknown::NotIgnored && has_folders {
                git.ask_about(&ignored, only, deadline)?
            } else {
                Vec::new()
            };
            Ok((names, stays))
        });
        let (names, stays) = match listed {
            Ok(listed) => listed,
            Err(why) => {
                self.missing
                    .say(format!("rv could not ask Git which files it does not know: {why}."));
                return Ok(());
            }
        };
        let base = within.canonicalize().unwrap_or_else(|_| within.to_owned());
        self.stays =
            parts(&stays).map(|name| base.join(git::path(name)).components().collect()).collect();
        self.skips_projects = !projects;
        for name in parts(&names) {
            let path: PathBuf = base.join(git::path(name)).components().collect();
            let is_folder = name.ends_with(b"/");
            if (is_folder && !folders) || (!projects && path.join(".git").exists()) {
                continue;
            }
            self.take(&path, Fate::Deleted, None)?;
        }
        self.stays = HashSet::new();
        self.skips_projects = false;
        Ok(())
    }

    /// Branches, tags and stash entries that lose their name.
    pub(crate) fn names_lost(&mut self, within: &Path, names: &[String]) {
        let Some(git) = self.git(within) else { return };
        let mut kept = Vec::new();
        if names.iter().any(|n| n.starts_with("stash")) {
            let number = |name: &str| name.strip_prefix("stash@{")?.strip_suffix('}')?.parse().ok();
            let wanted: Vec<usize> = names.iter().filter_map(|n| number(n)).collect();
            let all = names.iter().any(|n| n == "stash");
            for (at, entry) in git::stash(&git.place).into_iter().enumerate() {
                if all || wanted.contains(&at) {
                    kept.push(("refs/stash".to_owned(), entry.commit, Some(entry.message)));
                }
            }
        }
        let names: Vec<&str> =
            names.iter().map(String::as_str).filter(|n| n.starts_with("refs/")).collect();
        if !names.is_empty() {
            let mut words = vec!["for-each-ref", "--format=%(objectname) %(refname)"];
            words.extend(&names);
            match git.ask(&words, None, self.limits.deadline) {
                Ok(answer) => {
                    for line in String::from_utf8_lossy(&answer).lines() {
                        // `refs/heads/a` also lists `refs/heads/a/b`.
                        if let Some((commit, name)) = line.split_once(' ')
                            && names.contains(&name)
                        {
                            kept.push((name.to_owned(), commit.to_owned(), None));
                        }
                    }
                }
                Err(why) => {
                    self.missing
                        .say(format!("rv could not ask Git where its branches point: {why}."));
                }
            }
        }
        for (name, commit, message) in kept {
            let settings = name.strip_prefix("refs/heads/").map(|b| git.settings_of(b));
            let reference = KeptReference {
                within: within.to_owned(),
                name,
                commit: Some(commit),
                then: None,
                message,
                settings: settings.unwrap_or_default(),
            };
            if !self.references.contains(&reference) {
                self.references.push(reference);
            }
        }
    }

    /// A second working folder, and the project's notes about it.
    pub(crate) fn worktree(&mut self, path: &Path) -> Result<()> {
        let notes = git::find(path).filter(|place| place.dir != place.common);
        self.take(path, Fate::Deleted, None)?;
        match notes {
            Some(place) => self.take(&place.dir, Fate::Deleted, None),
            None => Ok(()),
        }
    }
}
