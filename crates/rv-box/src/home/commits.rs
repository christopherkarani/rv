//! The box's commits and branches.
//!
//! rv never runs Git in the box's own `.git`: its settings could start
//! programs. The commits and the branch names, which are only data, are put
//! into an empty repository that rv makes, and `git fetch` takes them from
//! there. It checks every object it takes.

use std::collections::{BTreeMap, HashSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use rv_core::{Error, Result};
use rv_undo::{Loss, Target};

use super::settings;
use crate::ProjectCopy;
use crate::copy::git_folders;
use crate::tree::{self, Take, What};

/// What the box's repository has that the project's had not when it started.
#[derive(Debug)]
pub(super) struct Commits {
    /// rv's own repository, with the box's data in it.
    pub(super) inbox: PathBuf,
    moved: Vec<Moved>,
    head: Head,
    start: Head,
    /// Entries of `git stash`, the newest first, and what they say.
    stashes: Vec<(String, String)>,
    pub(super) count: usize,
    /// Why Git cannot read the box's repository. Its files come home without.
    broken: Option<String>,
}

/// A branch, a tag or a note of where another repository was.
#[derive(Debug)]
struct Moved {
    name: String,
    was: Option<String>,
    now: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Head {
    Branch(String),
    Commit(String),
}

/// What to do in the project.
#[derive(Debug, Default)]
pub(super) struct Plan {
    /// A name, the commit it gets and the one it has.
    updates: Vec<(String, String, Option<String>)>,
    head: Option<Head>,
    /// `HEAD` names another commit afterwards: this one.
    then: Option<String>,
    /// The branch the person is on, which goes back together with `HEAD`.
    current: Option<String>,
    /// Branches that the person moved too, and the name the box's got.
    pub(super) beside: Vec<(String, String)>,
}

const HEADS: &str = "refs/heads/";

impl Commits {
    /// Reads the box's repository. `None` when it is as it was.
    pub(super) fn look(copy: &ProjectCopy) -> Result<Option<Self>> {
        let (boxed, before) = (copy.work.join(".git"), copy.before.join(".git"));
        let is_folder = |path: &Path| {
            tree::look(path).is_ok_and(|seen| seen.is_some_and(|seen| seen.what == What::Folder))
        };
        if !is_folder(&boxed) || is_same(copy, &boxed, &before)? {
            return Ok(None);
        }
        let is_new = !is_folder(&before);
        let inbox = make_inbox(copy, &boxed, &before, is_new)?;
        let old = if is_new { BTreeMap::new() } else { names(&before)? };
        let start = if is_new { Head::Branch(String::new()) } else { self::head(&before)? };
        let commits = Self::read(inbox.clone(), &before, is_new, &old, start.clone());
        let commits = commits.unwrap_or_else(|why| Self {
            inbox,
            moved: Vec::new(),
            head: start.clone(),
            start,
            stashes: Vec::new(),
            count: 0,
            broken: Some(why.to_string()),
        });
        let is_nothing = commits.moved.is_empty()
            && commits.stashes.is_empty()
            && commits.head == commits.start
            && commits.broken.is_none();
        Ok((!is_nothing).then_some(commits))
    }

    fn read(
        inbox: PathBuf,
        before: &Path,
        is_new: bool,
        old: &BTreeMap<String, String>,
        start: Head,
    ) -> Result<Self> {
        let new = names(&inbox)?;
        let is_wanted = |name: &str| {
            ["refs/heads/", "refs/tags/", "refs/remotes/", "refs/notes/"]
                .iter()
                .any(|kind| name.starts_with(kind))
        };
        let moved: Vec<Moved> = new
            .iter()
            .filter(|(name, now)| is_wanted(name) && old.get(*name) != Some(now))
            .map(|(name, now)| {
                let (name, was) = (name.clone(), old.get(name).cloned());
                Moved { name, was, now: now.clone() }
            })
            .collect();
        let had: HashSet<String> = if is_new {
            HashSet::new()
        } else {
            stashes(before).into_iter().map(|s| s.0).collect()
        };
        let stashes = stashes(&inbox).into_iter().filter(|(id, _)| !had.contains(id)).collect();
        let head = head(&inbox)?;
        let mut commits = Self { inbox, moved, head, start, stashes, count: 0, broken: None };
        commits.count = commits.count(old)?;
        Ok(commits)
    }

    /// How many commits the box made, without those it only fetched.
    fn count(&self, old: &BTreeMap<String, String>) -> Result<usize> {
        let mut text = String::new();
        for moved in &self.moved {
            let is_own = moved.name.starts_with(HEADS);
            text += &format!("{}{}\n", if is_own { "" } else { "^" }, moved.now);
        }
        if let Head::Commit(id) = &self.head {
            text += &format!("{id}\n");
        }
        if !text.lines().any(|line| !line.starts_with('^')) {
            return Ok(0);
        }
        for id in old.values() {
            text += &format!("^{id}\n");
        }
        let count =
            git(&self.inbox, &["rev-list", "--count", "--stdin", "--ignore-missing"], &text)?;
        Ok(count.trim().parse().unwrap_or(0))
    }

    /// Takes the objects into the project. Nothing in it names them yet.
    pub(super) fn fetch(&self, project: &Path) -> Result<()> {
        if let Some(why) = &self.broken {
            return Err(Error::NotHere(why.clone()));
        }
        let mut wanted: Vec<&str> = self.moved.iter().map(|moved| &*moved.now).collect();
        wanted.extend(self.stashes.iter().map(|(id, _)| &**id));
        if let Head::Commit(id) = &self.head {
            wanted.push(id);
        }
        if wanted.is_empty() {
            return Ok(());
        }
        let inbox = self.inbox.display().to_string();
        let checks = [
            "protocol.file.allow=always",
            "fetch.fsckObjects=true",
            // Old histories have these, and they do no harm.
            "fetch.fsck.badTimezone=warn",
            "fetch.fsck.missingSpaceBeforeDate=warn",
            "fetch.fsck.zeroPaddedFilemode=warn",
        ];
        let mut words: Vec<&str> = checks.iter().flat_map(|check| ["-c", check]).collect();
        words.extend(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head"]);
        words.extend(["--no-recurse-submodules", "--no-auto-maintenance", "--stdin", &inbox]);
        git(project, &words, &(wanted.join("\n") + "\n")).map(drop)
    }

    /// Where each branch goes. A name that the person moved too stays, and
    /// the box's gets another one.
    pub(super) fn plan(&self, copy: &ProjectCopy) -> Result<Plan> {
        let project = &copy.project;
        let mut plan = Plan::default();
        if self.broken.is_some() {
            return Ok(plan);
        }
        if !project.join(".git").exists() {
            plan.updates =
                self.moved.iter().map(|m| (m.name.clone(), m.now.clone(), None)).collect();
            plan.then = commit_of(&self.head, &names(&self.inbox)?);
            return Ok(plan);
        }
        let own = names(project)?;
        let own_head = head(project)?;
        let own_commit = commit_of(&own_head, &own);
        let (mut is_as_it_was, mut is_half_home) = (false, false);
        if copy.before.join(".git").exists() && staged(project)? == staged(&copy.before)? {
            let is_at_start = own_commit == commit_of(&self.start, &names(&copy.before)?);
            is_as_it_was = is_at_start && own_head == self.start;
            // A landing that died before it wrote the list of staged files.
            is_half_home = !is_at_start
                && own_head == self.head
                && own_commit == commit_of(&self.head, &names(&self.inbox)?);
        }
        let elsewhere = checked_out_elsewhere(project, &own_head)?;
        for moved in &self.moved {
            let now = own.get(&moved.name);
            if now == Some(&moved.now) {
                continue;
            }
            let is_current = own_head == Head::Branch(moved.name.clone());
            let is_free = now == moved.was.as_ref()
                && !plan.has_no_room_for(&moved.name, &own)
                && !elsewhere.contains(&moved.name)
                && (!is_current || is_as_it_was);
            if is_free {
                plan.updates.push((moved.name.clone(), moved.now.clone(), now.cloned()));
            } else if ["refs/heads/", "refs/tags/"].iter().any(|kind| moved.name.starts_with(kind))
            {
                plan.beside(&moved.name, &moved.now, &own);
            }
        }
        let to = match &self.head {
            Head::Branch(name) => {
                let beside = plan.beside.iter().find(|(old, _)| old == name);
                Head::Branch(beside.map_or_else(|| name.clone(), |(_, new)| new.clone()))
            }
            Head::Commit(id) => Head::Commit(id.clone()),
        };
        if is_as_it_was {
            let is_there = |name: &String| elsewhere.contains(name);
            let is_free = !matches!(&to, Head::Branch(name) if is_there(name));
            if to != own_head && is_free {
                plan.head = Some(to);
            }
        } else if let Head::Commit(id) = &self.head
            && !self.is_on_a_branch(id)?
        {
            plan.beside("refs/heads/work", id, &own);
        }
        let mut then = own.clone();
        then.extend(plan.updates.iter().map(|(name, to, _)| (name.clone(), to.clone())));
        let then = commit_of(plan.head.as_ref().unwrap_or(&own_head), &then);
        plan.then = then.filter(|then| is_half_home || own_commit.as_ref() != Some(then));
        if let Head::Branch(name) = own_head {
            plan.current = Some(name);
        }
        Ok(plan)
    }

    fn is_on_a_branch(&self, id: &str) -> Result<bool> {
        let words = ["for-each-ref", "--count=1", "--contains", id, "--format=%(refname)"];
        Ok(!git(&self.inbox, &words, "")?.is_empty())
    }

    /// Makes a whole repository in `folder` for a project that had none, with
    /// the box's commits and its plain settings.
    pub(super) fn make_repository(
        &self,
        copy: &ProjectCopy,
        plan: &Plan,
        folder: &Path,
    ) -> Result<()> {
        let branch = match &self.head {
            Head::Branch(name) => name.strip_prefix(HEADS).unwrap_or("main"),
            Head::Commit(_) => "main",
        };
        std::fs::create_dir(folder).map_err(Error::file("Making", folder))?;
        let format = format(&copy.work.join(".git"));
        let words = ["init", "--quiet", "--initial-branch", branch, "--object-format", &format];
        git(folder, &words, "")?;
        for setting in settings::in_file(&copy.work.join(".git/config")).unwrap_or_default() {
            let is_gits = ["core.", "extensions."].iter().any(|own| setting.name.starts_with(own));
            if let Some(value) = setting.value.as_ref().filter(|_| setting.is_plain() && !is_gits) {
                git(folder, &["config", "--local", "--add", &setting.name, value], "")?;
            }
        }
        self.fetch(folder)?;
        self.land(folder, plan)
    }

    /// Moves the branches, and `HEAD` with the list of staged files. Every
    /// name must still be where it was.
    pub(super) fn land(&self, project: &Path, plan: &Plan) -> Result<()> {
        let updates: String = plan
            .updates
            .iter()
            .map(|(name, to, was)| match was {
                Some(was) => format!("update {name} {to} {was}\n"),
                None => format!("create {name} {to}\n"),
            })
            .collect();
        if !updates.is_empty() {
            let words = ["update-ref", "-m", "rv: from the box", "--create-reflog", "--stdin"];
            git(project, &words, &updates)?;
        }
        match &plan.head {
            Some(Head::Branch(name)) => {
                git(project, &["symbolic-ref", "-m", "rv: from the box", "HEAD", name], "")?;
            }
            Some(Head::Commit(id)) => {
                git(
                    project,
                    &["update-ref", "--no-deref", "-m", "rv: from the box", "HEAD", id],
                    "",
                )?;
            }
            None => {}
        }
        if plan.then.is_some() {
            git(project, &["reset", "--quiet", "--mixed"], "")?;
        }
        for (id, message) in self.stashes.iter().rev() {
            git(project, &["stash", "store", "--quiet", "-m", message, id], "")?;
        }
        Ok(())
    }
}

impl Plan {
    /// Whether a name is a folder of another one, or the other way round. Git
    /// has both only as one.
    fn has_no_room_for(&self, name: &str, own: &BTreeMap<String, String>) -> bool {
        let is_in = |one: &str, other: &str| {
            one.strip_prefix(other).is_some_and(|rest| rest.starts_with('/'))
        };
        let updates = self.updates.iter().map(|(name, ..)| name);
        own.keys().chain(updates).any(|other| is_in(name, other) || is_in(other, name))
    }

    fn beside(&mut self, name: &str, to: &str, own: &BTreeMap<String, String>) {
        // `feature/a` has no room beside a `feature`, and `feature-a` has.
        let kind = name.match_indices('/').nth(1).map_or(0, |(at, _)| at + 1);
        let (kind, short) = name.split_at_checked(kind).unwrap_or(("", name));
        let flat = format!("{kind}{}", short.replace('/', "-"));
        let names = (1..).flat_map(|number| {
            let end = if number == 1 { String::new() } else { format!("-{number}") };
            [name, &flat].map(|name| format!("{name}-from-box{end}"))
        });
        let is_free = |new: &String| {
            own.get(new).is_none_or(|id| id == to)
                && !self.updates.iter().any(|(name, ..)| name == new)
                && !self.has_no_room_for(new, own)
        };
        let Some(new) = names.into_iter().find(is_free) else { return };
        if own.get(&new).is_none() {
            self.updates.push((new.clone(), to.to_owned(), None));
        }
        self.beside.push((name.to_owned(), new));
    }

    /// What `rv undo` must keep first.
    pub(super) fn losses(&self, project: &Path) -> Vec<Loss> {
        let within = project.to_owned();
        let mut losses = Vec::new();
        if let Some(then) = &self.then {
            let to = Target::Revision(then.clone());
            losses.push(Loss::Uncommitted { within: within.clone(), only: None, to });
        }
        let is_lost = |(name, _, was): &&(String, String, Option<String>)| {
            was.is_some() && self.current.as_ref() != Some(name)
        };
        let names: Vec<String> =
            self.updates.iter().filter(is_lost).map(|(name, ..)| name.clone()).collect();
        if !names.is_empty() {
            losses.push(Loss::References { within, names });
        }
        losses
    }
}

/// Whether nothing was written in the parts of a repository that say which
/// commits it has.
fn is_same(copy: &ProjectCopy, boxed: &Path, before: &Path) -> Result<bool> {
    let read = |folder: &Path| {
        if !folder.exists() {
            return Ok(tree::Tree::new());
        }
        tree::read(folder, |path, _, _| if is_a_name(path) { Take::All } else { Take::Nothing })
    };
    let (new, old) = (read(boxed)?, read(before)?);
    let is_file = |(_, seen): &(&PathBuf, &tree::Seen)| seen.what != What::Folder;
    Ok(!old.is_empty()
        && new
            .iter()
            .filter(is_file)
            .map(|(path, _)| path)
            .eq(old.iter().filter(is_file).map(|(path, _)| path))
        && new.values().all(|seen| seen.what == What::Folder || seen.touched < copy.made_at))
}

fn is_a_name(path: &Path) -> bool {
    path == Path::new("logs")
        || path == Path::new("logs/refs")
        || path == Path::new("logs/refs/stash")
        || ["HEAD", "packed-refs", "refs", "reftable"].iter().any(|name| path.starts_with(name))
}

/// Whether a file under `objects` holds commits or files. Not taken are the
/// lists that Git makes to find them faster: they could lie.
fn is_an_object(path: &Path) -> bool {
    let mut parts = path.iter().map(|part| part.to_str().unwrap_or(""));
    let (Some(folder), Some(name), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let is_hex = |text: &str| text.bytes().all(|b| b.is_ascii_hexdigit());
    if folder == "pack" {
        let is_pack = |end| name.strip_prefix("pack-").and_then(|name| name.strip_suffix(end));
        return is_pack(".pack").or_else(|| is_pack(".idx")).is_some_and(is_hex);
    }
    folder.len() == 2 && is_hex(folder) && name.len() >= 38 && is_hex(name)
}

/// The kind of names a repository gives its objects.
fn format(repository: &Path) -> String {
    let settings = settings::in_file(&repository.join("config")).unwrap_or_default();
    let of = settings.into_iter().find(|setting| setting.name == "extensions.objectformat");
    of.and_then(|setting| setting.value).filter(|value| value == "sha256").unwrap_or("sha1".into())
}

/// A repository of rv's own, with the box's commits and branches as data.
fn make_inbox(copy: &ProjectCopy, boxed: &Path, before: &Path, is_new: bool) -> Result<PathBuf> {
    let folder = copy.work.with_file_name("inbox");
    match std::fs::remove_dir_all(&folder) {
        Err(why) if !tree::is_absent(&why) => return Err(Error::file("Removing", &folder)(why)),
        _ => std::fs::create_dir(&folder).map_err(Error::file("Making", &folder))?,
    }
    let trusted = if is_new { boxed } else { before };
    let format = format(trusted);
    let mut words = vec!["init", "--quiet", "--bare", "--template=", "--object-format", &format];
    if boxed.join("reftable").is_dir() {
        words.push("--ref-format=reftable");
    }
    git(&folder, &words, "")?;
    git(&folder, &["config", "uploadpack.allowAnySHA1InWant", "true"], "")?;

    let put = |from: &Path, to: &Path| {
        let make = to.parent().map_or(Ok(()), std::fs::create_dir_all);
        make.and_then(|()| std::fs::remove_file(to).or(Ok(())))
            .and_then(|()| reflink_copy::reflink_or_copy(from, to).map(drop))
            .map_err(Error::file("Copying", from))
    };
    let names =
        tree::read(boxed, |path, _, _| if is_a_name(path) { Take::All } else { Take::Nothing })?;
    for (path, seen) in names {
        if seen.what == What::File {
            put(&boxed.join(&path), &folder.join(&path))?;
        }
    }
    let read = |from: &Path| {
        if from.is_dir() { tree::read(from, |_, _, _| Take::All) } else { Ok(tree::Tree::new()) }
    };
    let (new, old) = (read(&boxed.join("objects"))?, read(&before.join("objects"))?);
    for (path, seen) in new {
        if seen.what == What::File && is_an_object(&path) && !old.contains_key(&path) {
            put(&boxed.join("objects").join(&path), &folder.join("objects").join(&path))?;
        }
    }
    if !is_new {
        if let Some((_, common)) = git_folders(&copy.project) {
            let list = folder.join("objects/info/alternates");
            std::fs::create_dir_all(folder.join("objects/info"))
                .and_then(|()| {
                    std::fs::write(&list, format!("{}\n", common.join("objects").display()))
                })
                .map_err(Error::file("Writing", &list))?;
        }
        if before.join("shallow").is_file() {
            put(&before.join("shallow"), &folder.join("shallow"))?;
        }
    }
    Ok(folder)
}

/// Every name in a repository and the object it stands for.
fn names(repository: &Path) -> Result<BTreeMap<String, String>> {
    let words = ["for-each-ref", "--format=%(objectname) %(refname) %(symref)"];
    let text = git(repository, &words, "")?;
    let line = |line: &str| {
        let mut parts = line.split(' ');
        let (id, name, target) = (parts.next()?, parts.next()?, parts.next()?);
        target.is_empty().then(|| (name.to_owned(), id.to_owned()))
    };
    Ok(text.lines().filter_map(line).collect())
}

fn head(repository: &Path) -> Result<Head> {
    if let Ok(name) = git(repository, &["symbolic-ref", "--quiet", "HEAD"], "") {
        return Ok(Head::Branch(name.trim_end().to_owned()));
    }
    let id = git(repository, &["rev-parse", "--verify", "HEAD^{commit}"], "")?;
    Ok(Head::Commit(id.trim_end().to_owned()))
}

fn commit_of(head: &Head, names: &BTreeMap<String, String>) -> Option<String> {
    match head {
        Head::Branch(name) => names.get(name).cloned(),
        Head::Commit(id) => Some(id.clone()),
    }
}

/// The list of staged files.
fn staged(repository: &Path) -> Result<String> {
    git(repository, &["ls-files", "--stage", "-z"], "")
}

fn stashes(repository: &Path) -> Vec<(String, String)> {
    let words = ["reflog", "show", "--format=%H%x09%gs", "refs/stash", "--"];
    let text = git(repository, &words, "").unwrap_or_default();
    let line =
        |line: &str| line.split_once('\t').map(|(id, text)| (id.to_owned(), text.to_owned()));
    text.lines().filter_map(line).collect()
}

/// Branches that another checkout of the project stands on, and the one that a
/// rebase here will move when it ends.
fn checked_out_elsewhere(project: &Path, own: &Head) -> Result<HashSet<String>> {
    let text = git(project, &["worktree", "list", "--porcelain"], "")?;
    let names = text.lines().filter_map(|line| line.strip_prefix("branch "));
    let names = names.filter(|name| *own != Head::Branch((*name).to_owned()));
    let mut all: HashSet<String> = names.map(str::to_owned).collect();
    for notes in ["rebase-merge/head-name", "rebase-apply/head-name"] {
        let words = ["rev-parse", "--path-format=absolute", "--git-path", notes];
        let place = git(project, &words, "")?;
        all.extend(std::fs::read_to_string(place.trim_end()).map(|name| name.trim().to_owned()));
    }
    Ok(all)
}

/// Runs Git in a repository of the person's or of rv's own, without any
/// hook.
pub(super) fn git(folder: &Path, words: &[&str], input: &str) -> Result<String> {
    let failed = |why: String| Error::Program { program: "git".to_owned(), why };
    let mut child = Command::new("git")
        .arg("-C")
        .arg(folder)
        .args(["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0"])
        .args(words)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C")
        // A damaged repository must not make Git look for one further up.
        .env("GIT_CEILING_DIRECTORIES", folder.parent().unwrap_or(folder))
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|why| failed(format!("could not be started: {why}")))?;
    let writer = child.stdin.take();
    let output = std::thread::scope(|scope| {
        scope.spawn(move || writer.map(|mut writer| writer.write_all(input.as_bytes())));
        child.wait_with_output()
    });
    let output = output.map_err(|why| failed(format!("stopped: {why}")))?;
    if output.status.success() {
        return Ok(String::from_utf8_lossy(&output.stdout).into_owned());
    }
    let said = String::from_utf8_lossy(&output.stderr);
    let line =
        said.lines().map(str::trim).rfind(|line| !line.is_empty()).unwrap_or("no reason given");
    Err(failed(format!(
        "{} failed: {line}",
        words.iter().find(|w| !w.contains('=') && **w != "-c").unwrap_or(&"")
    )))
}
