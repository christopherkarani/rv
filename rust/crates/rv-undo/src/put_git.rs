//! Puts back where branches, stashes and `HEAD` pointed, and what was staged.
//!
//! A name is moved only while it still points where the undone command left
//! it. Newer commits are never dropped.

use std::path::{Path, PathBuf};
use std::time::Instant;

use rv_core::Result;

use crate::contents::{FILES, Is, Kept, Looks};
use crate::git::{self, Git, parts, stash};
use crate::put::Putter;
use crate::staged::{Names, Staged, no_files};
use crate::{Budget, KeptGit, KeptReference};

/// One change to a project's Git data.
pub(crate) struct GitStep {
    git: Git,
    does: Does,
}

enum Does {
    /// Moves `HEAD` back, or the branch it is on.
    Head {
        move_it: Option<Move>,
        /// The kept list of staged files.
        staged: Option<PathBuf>,
        /// The list as `rv undo` left it, when this undoes that.
        left: Option<PathBuf>,
        /// Which files. Empty for all.
        only: Vec<String>,
        /// The commit the command took its files from, as far as rv can tell.
        then: Option<String>,
    },
    Name {
        name: String,
        from: Option<String>,
        to: Option<String>,
        settings: Vec<(String, String)>,
    },
    Stash {
        commit: String,
        message: String,
        add: bool,
    },
}

enum Move {
    /// The branch goes back to an older commit.
    Name { name: String, from: String, to: Option<String> },
    /// `HEAD` goes back to another branch.
    Branch(String),
    /// `HEAD` goes back to a commit on no branch.
    Commit(String),
}

pub(crate) fn deadline() -> Instant {
    Instant::now() + Budget::unlimited().time
}

fn short_name(name: &str) -> &str {
    ["refs/heads/", "refs/tags/", "refs/"].iter().find_map(|s| name.strip_prefix(s)).unwrap_or(name)
}

impl Putter<'_> {
    pub(crate) fn plan_git(&mut self) -> Result<()> {
        for (at, kept) in self.copy.git.iter().enumerate() {
            self.plan_head(at, kept)?;
            // Every project keeps its place, which `KeptFile::of_git` names.
            if self.replaced.git.len() == at {
                self.replaced.git.push(KeptGit { staged: None, ..kept.clone() });
            }
        }
        // The oldest stash entry goes in first.
        for kept in self.copy.references.iter().rev() {
            self.plan_name(kept);
        }
        self.replaced.references.reverse();
        Ok(())
    }

    fn open_git(&mut self, within: &Path) -> Option<Git> {
        let home = self.home();
        match Git::open(within, home.as_deref(), deadline()) {
            Ok(Some(git)) => Some(git),
            Ok(None) => {
                let what = self.short(within);
                self.left(format!("{what} is not in a Git project any more."));
                None
            }
            Err(why) => {
                self.left(why);
                None
            }
        }
    }

    fn plan_head(&mut self, at: usize, kept: &KeptGit) -> Result<()> {
        let Some(git) = self.open_git(&kept.within) else { return Ok(()) };
        let head = git.commit("HEAD", deadline());
        let branch = git.line(&["symbolic-ref", "--quiet", "HEAD"], deadline());
        let staged = kept.staged.map(|number| self.blob(number));

        let mut move_it = None;
        let mut stays = (&head, &branch) == (&kept.head, &kept.branch) || kept.only.is_some();
        if !stays {
            match self.way_back(&git, kept, head.as_deref(), branch.as_deref()) {
                Ok(way) => {
                    move_it = Some(way);
                    stays = true;
                }
                Err(sentence) => self.left(sentence),
            }
        }
        // rv did not know where the command would go, so it could not keep the
        // files that differ. Git has them.
        if let (Some(_), None, Some(now), Some(old)) = (&move_it, &kept.then, &head, &kept.head)
            && let Err(why) = self.plan_committed(&git, old, now)
        {
            self.left(format!("The files of the last commit were not put back: {why}."));
        }
        let same_index = staged.as_ref().is_some_and(|staged| {
            let now = std::fs::read(git.place.dir.join("index"));
            now.is_ok_and(|now| std::fs::read(staged).is_ok_and(|old| old == now))
        });
        let staged = staged.filter(|_| stays && !same_index);
        let copied = self.replaced.aside(&git.place.dir.join("index"))?;
        self.replaced.git.push(KeptGit {
            within: kept.within.clone(),
            only: kept.only.clone(),
            head: head.clone(),
            branch,
            then: kept.head.clone(),
            staged: copied,
        });
        if move_it.is_some() || staged.is_some() {
            let left = self.staged_before(at);
            let only = kept.only.clone().unwrap_or_default();
            let then = if kept.only.is_some() {
                kept.then.clone()
            } else {
                head.or_else(|| no_files(&git))
            };
            self.git.push(GitStep { git, does: Does::Head { move_it, staged, left, only, then } });
        }
        Ok(())
    }

    /// Plans the files that differ between two commits and are not in the copy,
    /// with what Git has of them.
    fn plan_committed(&mut self, git: &Git, old: &str, now: &str) -> Result<(), String> {
        let Some(top) = git.place.top.clone() else { return Ok(()) };
        let words = ["diff-tree", "-r", "-z", "--no-renames", "--no-ext-diff", now, old];
        let answer = git.ask(&words, None, deadline())?;
        // `:<mode> <mode> <hash> <hash> M`, then the name.
        let mut halves = parts(&answer);
        let mut files = Vec::new();
        while let (Some(what), Some(name)) = (halves.next(), halves.next()) {
            let what = String::from_utf8_lossy(what).into_owned();
            let mut what = what.split(' ').skip(1);
            let (mode, _, hash) = (what.next(), what.next(), what.next());
            let path = top.join(git::path(name));
            if let (Some(mode), Some(hash)) = (mode, hash)
                && mode != "160000"
                && !self.is_planned(&path)
            {
                files.push((path, name.to_owned(), mode.to_owned(), hash.to_owned()));
            }
        }
        // Without its filter program, Git gives something else than the file.
        let names = files.iter().flat_map(|f| [f.1.as_slice(), &[0]].concat()).collect();
        let filtered =
            git.ask(&["check-attr", "-z", "--stdin", "filter"], Some(names), deadline())?;
        let filtered: Vec<&[u8]> = parts(&filtered).collect();
        let is_filtered = |name: &[u8]| {
            filtered.chunks(3).any(
                |c| matches!(c, [n, _, v] if *n == name && *v != b"unspecified" && *v != b"unset"),
            )
        };
        for (path, name, mode, hash) in files {
            if is_filtered(&name) {
                let what = self.short(&path);
                self.left(format!("{what} was not put back. This does it: git checkout -- {what}"));
                continue;
            }
            let is = if mode == "000000" {
                Is::NoFile
            } else {
                let bytes = git.ask(&["cat-file", "blob", &hash], None, deadline())?;
                if mode == "120000" {
                    Is::Link { to: git::path(&bytes) }
                } else {
                    let mode = if mode == "100755" { 0o755 } else { 0o644 };
                    let kept = self.add_blob(&bytes).map_err(|e| e.to_string())?;
                    let kept = kept.map(Kept::Number);
                    Is::File { looks: Looks { mode, ..Looks::default() }, kept, inode: None }
                }
            };
            self.plan_file(path, is).map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    /// How `HEAD` gets back to where it was. `Err` says why it stays.
    fn way_back(
        &self,
        git: &Git,
        kept: &KeptGit,
        head: Option<&str>,
        branch: Option<&str>,
    ) -> Result<Move, String> {
        let place = branch.map_or_else(|| "HEAD".to_owned(), |b| short_name(b).to_owned());
        let moved_on = || {
            format!(
                "{place} has moved on since, so rv left it, and what is staged, where they are."
            )
        };
        let Some(now) = head else { return Err(moved_on()) };
        let as_left = match (&kept.then, &kept.head) {
            (Some(then), _) => then == now,
            (None, Some(old)) => git::moved_once(&git.place.dir.join("logs/HEAD"), old, now),
            (None, None) => false,
        };
        if !as_left {
            return Err(moved_on());
        }
        if let Some(old) = &kept.head
            && git.commit(old, deadline()).as_ref() != Some(old)
        {
            return Err(format!("{place} was not moved back: Git has thrown the old commit away."));
        }
        match (&kept.branch, &kept.head) {
            (Some(old), to) if Some(old.as_str()) == branch => {
                Ok(Move::Name { name: old.clone(), from: now.to_owned(), to: to.clone() })
            }
            (Some(old), to) if git.commit(old, deadline()) == *to => Ok(Move::Branch(old.clone())),
            (Some(_), _) => Err(moved_on()),
            (None, Some(to)) => Ok(Move::Commit(to.clone())),
            (None, None) => Err(moved_on()),
        }
    }

    fn plan_name(&mut self, kept: &KeptReference) {
        let Some(git) = self.open_git(&kept.within) else { return };
        let mut replaced = kept.clone();
        let name = short_name(&kept.name).to_owned();
        let exists = |commit: &str| {
            git.commit(commit, deadline()).as_deref() == Some(commit)
                || git.line(&["cat-file", "-t", commit], deadline()).is_some()
        };
        let does = if kept.name == "refs/stash" {
            let message = kept.message.clone().unwrap_or_default();
            let Some(commit) = kept.commit.clone().or_else(|| kept.then.clone()) else { return };
            let is_there = stash(&git.place).iter().any(|s| s.commit == commit);
            let add = kept.commit.is_some();
            if is_there == add {
                return;
            }
            if add && !exists(&commit) {
                let message = message.replace(char::is_control, "?");
                self.left(format!("The stash entry “{message}” is gone: Git has thrown it away."));
                return;
            }
            (replaced.commit, replaced.then) =
                if add { (None, Some(commit.clone())) } else { (Some(commit.clone()), None) };
            Does::Stash { commit, message, add }
        } else {
            let now = git.line(
                &["rev-parse", "--verify", "--quiet", "--end-of-options", &kept.name],
                deadline(),
            );
            if now == kept.commit {
                return;
            }
            if let Some(now) = &now {
                let old = kept.commit.as_deref().unwrap_or("");
                let log = git.place.common.join("logs").join(&kept.name);
                let as_left = match &kept.then {
                    Some(then) => then == now,
                    // Git keeps no list of where a tag was.
                    None => {
                        !kept.name.starts_with("refs/heads/") || git::moved_once(&log, old, now)
                    }
                };
                let head = git.line(&["symbolic-ref", "--quiet", "HEAD"], deadline());
                let sentence = if head.as_ref() == Some(&kept.name) {
                    Some(format!("{name} is the branch you are on, so rv left it where it is."))
                } else if as_left {
                    None
                } else {
                    Some(format!("{name} has moved on since, so rv left it where it is."))
                };
                if let Some(mut sentence) = sentence {
                    if let Some(old) = &kept.commit {
                        let old = old.get(..10).unwrap_or(old);
                        sentence.push_str(&format!(" It was at {old} before."));
                    }
                    self.left(sentence);
                    return;
                }
            }
            if let Some(commit) = &kept.commit
                && !exists(commit)
            {
                self.left(format!("{name} was not put back: Git has thrown its commits away."));
                return;
            }
            replaced.commit.clone_from(&now);
            replaced.then.clone_from(&kept.commit);
            let settings = kept.settings.iter().filter(|(key, _)| git.setting(key).is_none());
            Does::Name {
                name: kept.name.clone(),
                from: now,
                to: kept.commit.clone(),
                settings: settings.cloned().collect(),
            }
        };
        self.replaced.references.push(replaced);
        self.git.push(GitStep { git, does });
    }

    // The change.

    /// Runs after the files are back.
    pub(crate) fn finish_git(&mut self) {
        for GitStep { git, does } in std::mem::take(&mut self.git) {
            match does {
                Does::Head { move_it, staged, left, only, then } => {
                    let list = Staged { git: &git, only: &only };
                    let newer =
                        staged.as_ref().map(|_| list.since(then.as_deref(), left.as_deref()));
                    if self.put_head(&git, move_it)
                        && let (Some(staged), Some(newer)) = (staged, newer)
                    {
                        self.put_staged(&list, &staged, newer);
                    }
                }
                Does::Name { name, from, to, settings } => {
                    match set_name(&git, &name, from.as_deref(), to.as_deref()) {
                        Ok(()) => self.done.references += 1,
                        Err(why) => {
                            self.left(format!("{} was not put back: {why}.", short_name(&name)));
                            continue;
                        }
                    }
                    for (key, value) in settings {
                        let _ = git.ask(
                            &["config", "--local", "--add", &key, &value],
                            None,
                            deadline(),
                        );
                    }
                }
                Does::Stash { commit, message, add } => {
                    let done = if add {
                        git.ask(
                            &["stash", "store", "--quiet", "-m", &message, &commit],
                            None,
                            deadline(),
                        )
                    } else {
                        let at = stash(&git.place).iter().position(|s| s.commit == commit);
                        let entry = format!("stash@{{{}}}", at.unwrap_or(usize::MAX));
                        git.ask(&["stash", "drop", "--quiet", &entry], None, deadline())
                    };
                    match done {
                        Ok(_) => self.done.references += 1,
                        Err(why) => self.left(format!("A stash entry was not put back: {why}.")),
                    }
                }
            }
        }
    }

    /// Moves `HEAD` back. `false` when it did not work.
    fn put_head(&mut self, git: &Git, move_it: Option<Move>) -> bool {
        let done = match &move_it {
            None => return true,
            Some(Move::Name { name, from, to }) => set_name(git, name, Some(from), to.as_deref()),
            Some(Move::Branch(name)) => git
                .ask(&["symbolic-ref", "-m", "rv undo", "HEAD", name], None, deadline())
                .map(drop),
            Some(Move::Commit(to)) => {
                let words = ["update-ref", "--no-deref", "-m", "rv undo", "HEAD", to];
                git.ask(&words, None, deadline()).map(drop)
            }
        };
        if let Err(why) = &done {
            self.left(format!("HEAD was not moved back: {why}."));
        }
        self.done.git |= done.is_ok();
        done.is_ok()
    }

    /// The list of staged files that `rv undo` put in place, when this copy
    /// undoes it.
    fn staged_before(&self, at: usize) -> Option<PathBuf> {
        let undone = self.keeper.find(self.copy.undoes.as_deref()?).ok()?;
        let number = undone.git.get(at)?.staged?;
        Some(self.keeper.folder().join(undone.id).join(FILES).join(number.to_string()))
    }

    fn put_staged(&mut self, list: &Staged<'_>, staged: &Path, newer: Result<Names, String>) {
        let done = newer.and_then(|newer| list.put(staged, &newer));
        let (changed, newer, lost) = match done {
            Ok(done) => done,
            Err(why) => return self.left(format!("What was staged was not put back: {why}.")),
        };
        self.done.git |= changed;
        if newer > 0 {
            self.left(format!("Files staged since then stay staged as they are now: {newer}."));
        }
        if lost > 0 {
            self.left(format!(
                "Files not staged again, because Git has thrown their contents away: {lost}."
            ));
        }
    }
}

fn set_name(git: &Git, name: &str, from: Option<&str>, to: Option<&str>) -> Result<(), String> {
    // Git moves it only while it still points to `from`. An empty word means
    // that it must not be there.
    let from = from.unwrap_or("");
    let done = match to {
        Some(to) => git.ask(&["update-ref", "-m", "rv undo", name, to, from], None, deadline()),
        None => git.ask(&["update-ref", "-d", name, from], None, deadline()),
    };
    done.map(drop)
}
