//! What the box did to the project's files, next to what the person did
//! meanwhile.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::{OsStr, OsString};
use std::io::{self, BufRead as _, BufReader};
use std::path::{Path, PathBuf};

use rv_core::{Error, Result};

use super::{Change, ChangeKind, Fate, Lines, agent_hooks, care, lines, settings};
use crate::ProjectCopy;
use crate::copy::taken;
use crate::hide::{self, Hiding, contents};
use crate::tree::{self, Seen, Take, Tree, What, folded};

/// A larger file has its keys looked for, and is then taken as it is.
const LARGEST_TEXT: u64 = 64 * 1024 * 1024;

/// One name to change in the project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Step {
    /// Its path in the project, and in the copy.
    pub(super) path: PathBuf,
    pub(super) act: Act,
    /// What stands there now.
    pub(super) now: Option<Seen>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Act {
    /// The box's file, or `text` in its place where a key went back in.
    File {
        text: Option<Vec<u8>>,
        mode: u32,
    },
    Link(PathBuf),
    /// Only for Git's own folders, which are broken without their empty ones.
    Folder,
    Remove,
}

/// Everything about the files.
#[derive(Debug, Default)]
pub(super) struct Compared {
    pub(super) changes: Vec<Change>,
    /// Files that come home without a word: what Git LFS keeps.
    pub(super) quiet: Vec<Step>,
    pub(super) folders: Vec<NewFolder>,
    /// Folders that the box removed.
    pub(super) emptied: Vec<PathBuf>,
}

#[derive(Debug)]
pub(super) struct NewFolder {
    pub(super) path: PathBuf,
    pub(super) mode: u32,
    /// One with something in it is made when that lands.
    pub(super) is_empty: bool,
}

pub(super) fn compare(copy: &ProjectCopy) -> Result<Compared> {
    is_ours(copy)?;
    tree::open_up(&copy.work);
    compared(copy)
}

/// The same while the box runs: nothing in it is touched, so a folder that it
/// shut cannot be read.
pub(super) fn so_far(copy: &ProjectCopy) -> Result<Compared> {
    is_ours(copy)?;
    compared(copy)
}

fn is_ours(copy: &ProjectCopy) -> Result<()> {
    let is_the_same = tree::look(&copy.work)
        .map_err(Error::file("Reading", &copy.work))?
        .is_some_and(|seen| seen.what == What::Folder && seen.inode == copy.work_is);
    if !is_the_same {
        return Err(Error::Damaged {
            path: copy.work.clone(),
            why: "it is not the folder that rv made for the box".to_owned(),
        });
    }
    Ok(())
}

fn compared(copy: &ProjectCopy) -> Result<Compared> {
    let (before, _) = walk(&copy.before, None, |_| false)?;
    let (work, _) = walk(&copy.work, Some(&before), |_| false)?;
    // A folder that the box had must open again: what the person did in it
    // cannot be told otherwise.
    let is_new = |path: &Path| !path.starts_with(".git") && !before.contains_key(path);
    let (now, shut) = walk(&copy.project, Some(&before), is_new)?;
    let by_git = settings::runs(&copy.project).into_iter().map(|path| (path, "when git runs it"));
    let by_agents = agent_hooks::runs(&copy.project).into_iter();
    let by_agents = by_agents.map(|path| (path, "as an agent's hook"));
    let runs = by_git.chain(by_agents).map(|(path, when)| (folded(&path), when)).collect();
    let mut look = Look {
        copy,
        hiding: Hiding::again(&copy.project, copy.hidden.clone()),
        git_names: git_names(&work),
        before,
        work,
        now,
        shut,
        runs,
        shifted: BTreeMap::new(),
        given: HashSet::new(),
        removed: HashSet::new(),
        done: Compared::default(),
    };
    look.all()?;
    look.done.changes.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(look.done)
}

/// The names of a tree that count, and of Git's own folder what can matter
/// besides the commits, which come home another way. With the folders that
/// cannot be read, of those that may be shut.
fn walk(
    root: &Path,
    before: Option<&Tree>,
    may_be_shut: impl Fn(&Path) -> bool,
) -> Result<(Tree, Vec<PathBuf>)> {
    let take = |path: &Path, seen: &Seen, beside: &HashSet<OsString>| {
        let mut parts = path.iter().skip(1).map(|part| part.to_str().unwrap_or(""));
        if !path.starts_with(".git") {
            let was_there = |path: &Path| before.is_some_and(|before| before.contains_key(path));
            // A `target` that was source is still that beside a new `Cargo.toml`.
            let is_beside = |name: &str| {
                !was_there(path)
                    && (beside.contains(OsStr::new(name)) || was_there(&path.with_file_name(name)))
            };
            return taken(root, path, seen, is_beside);
        }
        match parts.next() {
            None if seen.what == What::Folder => Take::All,
            Some("hooks" | "config" | "config.worktree" | "info" | "modules" | "commondir") => {
                Take::All
            }
            Some("lfs") if parts.next().is_none_or(|name| name == "objects") => Take::All,
            _ => Take::Nothing,
        }
    };
    tree::read_open(root, take, may_be_shut)
}

/// The names Git knows its own folders by, wherever they are.
fn git_names(work: &Tree) -> BTreeSet<String> {
    let is_one = |path: &&PathBuf| {
        let name = path.file_name().and_then(OsStr::to_str).unwrap_or("").to_lowercase();
        ["head", "objects", "refs", "commondir"].contains(&name.as_str())
    };
    work.keys().filter(is_one).map(|path| folded(path)).collect()
}

const LEADS_OUT: &str = "it is a link that leads out of the project";
const SHUT: &str = "rv can't open the folder it belongs in";

struct Look<'a> {
    copy: &'a ProjectCopy,
    hiding: Hiding,
    before: Tree,
    work: Tree,
    now: Tree,
    /// Folders of the project that rv may not read, and the box did not have.
    shut: Vec<PathBuf>,
    runs: Vec<care::Run>,
    git_names: BTreeSet<String>,
    /// Folders whose place is taken here, and the name they get instead.
    shifted: BTreeMap<PathBuf, PathBuf>,
    /// Names given to the box's version of something.
    given: HashSet<PathBuf>,
    /// What the box took away, and goes here too.
    removed: HashSet<PathBuf>,
    done: Compared,
}

impl Look<'_> {
    fn all(&mut self) -> Result<()> {
        let names: BTreeSet<PathBuf> =
            self.before.keys().chain(self.work.keys()).cloned().collect();
        let mut git: BTreeMap<PathBuf, Vec<PathBuf>> = BTreeMap::new();
        let mut later = Vec::new();
        for path in names {
            if !self.box_changed(&path)? {
                continue;
            }
            if let Some(folder) = care::git_folder(&path, &self.git_names) {
                git.entry(folder).or_default().push(path);
            } else if self.is_under_a_link(&path) {
                // It goes, or stays, with the link that took the place of its folder.
            } else if self.is_gone(&path) {
                self.gone(&path)?;
            } else {
                later.push(path);
            }
        }
        for path in later {
            self.came(&path)?;
        }
        for (folder, paths) in git {
            self.git_folder(folder, &paths)?;
        }
        self.done.emptied.sort_by_key(|path| std::cmp::Reverse(path.iter().count()));
        Ok(())
    }

    fn box_changed(&self, path: &Path) -> Result<bool> {
        let (before, work) = (self.before.get(path), self.work.get(path));
        let (Some(before), Some(work)) = (before, work) else {
            return Ok(work.is_none_or(|work| work.what != What::Other));
        };
        Ok(match (&before.what, &work.what) {
            (What::File, What::File) => {
                let is_untouched = work.touched < self.copy.made_at
                    && (work.size, work.written) == (before.size, before.written);
                !is_untouched
                    && (work.runs() != before.runs()
                        || !same(&self.copy.before.join(path), &self.copy.work.join(path))?)
            }
            (before, work) => before != work,
        })
    }

    /// Whether the person changed what stood at a path since the copy.
    fn person_changed(&self, path: &Path) -> Result<bool> {
        let (before, now) = (self.before.get(path), self.now.get(path));
        let (Some(before), Some(now)) = (before, now) else { return Ok(before != now) };
        if before.what != now.what || now.what != What::File {
            return Ok(before.what != now.what);
        }
        if now.touched < self.copy.read_at && now.written == before.written {
            return Ok(false);
        }
        let (own, old) = (self.copy.project.join(path), self.copy.before.join(path));
        if self.copy.hidden.is_empty() || now.size > LARGEST_TEXT {
            return Ok(!same(&own, &old)?);
        }
        let own = contents(&own, LARGEST_TEXT)?.unwrap_or_default();
        let old = contents(&old, LARGEST_TEXT)?.unwrap_or_default();
        let is_old = |is_tracked| self.hiding.as_copied(path, &own, is_tracked) == old;
        Ok(!is_old(true) && !is_old(false))
    }

    /// Whether the box has nothing at a path that can come home.
    fn is_gone(&self, path: &Path) -> bool {
        self.work.get(path).is_none_or(|seen| seen.what == What::Other)
    }

    /// Whether the box put a link or a file where a folder was above this
    /// path.
    fn is_under_a_link(&self, path: &Path) -> bool {
        let is = |folder: &Path| {
            self.before.get(folder).is_some_and(|seen| seen.what == What::Folder)
                && self
                    .work
                    .get(folder)
                    .is_some_and(|seen| matches!(seen.what, What::File | What::Link(_)))
        };
        path.ancestors().skip(1).any(is)
    }

    /// Whether a path is in another checkout, which is no business of a box.
    fn is_elsewhere(&self, path: &Path) -> bool {
        path.ancestors().skip(1).any(|folder| {
            self.now.get(folder).is_some_and(|seen| seen.what == What::Folder)
                && tree::is_other_checkout(&self.copy.project.join(folder))
        }) && !path.starts_with(".git")
    }

    /// Whether a path is in a folder of the project that rv may not read.
    fn is_shut(&self, path: &Path) -> bool {
        self.shut.iter().any(|shut| path.starts_with(shut) && path != shut)
    }

    fn gone(&mut self, path: &Path) -> Result<()> {
        if path.starts_with(".git") {
            return Ok(());
        }
        let is_folder = self.before.get(path).is_some_and(|seen| seen.what == What::Folder);
        if is_folder {
            self.done.emptied.push(path.to_owned());
            return Ok(());
        }
        let Some(now) = self.now.get(path).cloned() else { return Ok(()) };
        let fate = if self.person_changed(path)? {
            Fate::Stays
        } else {
            self.removed.insert(path.to_owned());
            Fate::Lands
        };
        let lines = Lines { added: 0, removed: lines::count(&self.copy.before.join(path)) };
        let step = Step { path: path.to_owned(), act: Act::Remove, now: Some(now) };
        self.add(path, ChangeKind::Removed, fate, lines, vec![step]);
        Ok(())
    }

    /// Something new, or changed, in the box.
    fn came(&mut self, path: &Path) -> Result<()> {
        let Some(work) = self.work.get(path).cloned() else { return Ok(()) };
        let was = self.before.get(path).cloned();
        let is_checkout = work.what == What::Folder
            && tree::is_other_checkout(&self.copy.work.join(path))
            && !is_empty(&self.copy.work.join(path));
        if is_checkout {
            let fate = Fate::Held("it is another checkout");
            self.add(path, ChangeKind::Added, fate, Lines::default(), Vec::new());
            return Ok(());
        }
        if work.what == What::Folder {
            if was.is_some_and(|was| was.what != What::Folder) {
                self.gone(path)?;
            }
            // Git makes its own.
            let has_no_place = self.is_elsewhere(path) || self.is_shut(path);
            if !path.starts_with(".git") && !has_no_place && !self.now.contains_key(path) {
                let is_empty = children(&self.work, path).next().is_none();
                let (path, mode) = (self.place(path), work.mode & 0o755 | 0o700);
                self.done.folders.push(NewFolder { path, mode, is_empty });
            }
            return Ok(());
        }
        let was_a_folder = was.as_ref().is_some_and(|was| was.what == What::Folder);
        let (mut steps, mut is_both) = (Vec::new(), false);
        if was_a_folder {
            for (inside, now) in children(&self.now, path) {
                is_both |= self.person_changed(inside)?;
                if now.what != What::Folder {
                    let (path, now) = (inside.clone(), Some(now.clone()));
                    steps.push(Step { path, act: Act::Remove, now });
                }
            }
        }
        let now = self.now.get(path).filter(|now| now.what != What::Folder).cloned();
        let (act, holds_stand_in) = self.act(path, &work, now.as_ref())?;
        if now.as_ref().is_some_and(|now| self.is_already(path, &act, now, &work)) {
            return Ok(());
        }
        let is_replacing = now.is_some();
        let step = Step { path: path.to_owned(), act, now };
        let lines = lines::between(
            was.as_ref().filter(|was| was.what == What::File).map(|_| self.copy.before.join(path)),
            (work.what == What::File).then(|| self.copy.work.join(path)),
        );
        steps.push(step.clone());
        let kind = if was.is_some() { ChangeKind::Changed } else { ChangeKind::Added };
        is_both |= if was_a_folder {
            self.now.get(path).is_some_and(|now| now.what != What::Folder)
        } else {
            self.person_changed(path)?
        };
        if self.leads_out(path, &work) {
            self.add(path, kind, Fate::Held(LEADS_OUT), lines, steps);
            return Ok(());
        }
        if path.starts_with(".git") {
            return self.in_git(path, kind, lines, steps, is_both);
        }
        let place = self.place(path);
        let fate = if self.is_elsewhere(path) {
            Fate::Held("it belongs to another checkout")
        } else if self.is_shut(path) {
            Fate::Held(SHUT)
        } else if is_both || place != path || (holds_stand_in && is_replacing) {
            steps = vec![step];
            Fate::Beside(if place == path { self.beside(path) } else { place })
        } else {
            let runs = care::when(path, matches!(work.what, What::Link(_)), &self.runs);
            let runs = runs.or_else(|| {
                path.extension().filter(|end| end.eq_ignore_ascii_case("md"))?;
                let text = hide::boxed_text(&self.copy.work.join(path))?;
                care::brings_hooks(path, &text)
            });
            runs.map_or(Fate::Lands, Fate::Runs)
        };
        if was_a_folder && fate == Fate::Lands {
            self.done.emptied.extend(self.folders_at(path));
        }
        self.add(path, kind, fate, lines, steps);
        if let Some(change) = self.done.changes.last_mut() {
            change.holds_stand_in = holds_stand_in;
        }
        Ok(())
    }

    fn leads_out(&self, path: &Path, work: &Seen) -> bool {
        matches!(&work.what, What::Link(target) if !care::stays(path, target, &self.work))
    }

    fn folders_at(&self, path: &Path) -> Vec<PathBuf> {
        let inside = children(&self.now, path).filter(|(_, seen)| seen.what == What::Folder);
        inside.map(|(inside, _)| inside.clone()).chain([path.to_owned()]).collect()
    }

    /// A file of the project's own `.git`, besides the commits.
    fn in_git(
        &mut self,
        path: &Path,
        kind: ChangeKind,
        lines: Lines,
        steps: Vec<Step>,
        is_both: bool,
    ) -> Result<()> {
        let has_git = self.now.contains_key(Path::new(".git"));
        if path.starts_with(".git/lfs") || (path.starts_with(".git/info") && has_git) {
            self.done.quiet.extend(steps.into_iter().filter(|step| step.now.is_none()));
            return Ok(());
        }
        if path.starts_with(".git/info") {
            return Ok(());
        }
        let own = self.copy.project.join(".git");
        let is_folder = tree::look(&own)
            .map_err(Error::file("Reading", &own))?
            .is_none_or(|s| s.what == What::Folder);
        let mut moves = false;
        let runs = if path.starts_with(".git/hooks") {
            let Some(when) = care::hook(path) else { return Ok(()) };
            Some(when)
        } else {
            let own = self.now.contains_key(path).then(|| self.copy.project.join(path));
            let is_config = path.file_name().is_some_and(|name| name != "commondir");
            let is_plain =
                is_config && !settings::adds_risk(&self.copy.work.join(path), own.as_deref());
            if is_plain && !own.is_some_and(|own| own.exists()) {
                // A new repository's own settings. The commits bring those along.
                return Ok(());
            }
            let own = self.copy.project.join(path);
            moves = is_config && settings::moves_a_remote(&self.copy.work.join(path), &own);
            (!is_plain).then_some("when git runs")
        };
        let fate = match runs {
            _ if !is_folder => Fate::Held("the project's Git folder is elsewhere"),
            _ if is_both => Fate::Held("you changed it too"),
            _ if moves => Fate::Held("it gives a remote or a branch another address"),
            Some(when) => Fate::Runs(when),
            None => Fate::Lands,
        };
        self.add(path, kind, fate, lines, steps);
        Ok(())
    }

    /// A Git folder inside the project is one thing: half of it would be
    /// broken, and its settings and hooks run when Git does.
    fn git_folder(&mut self, folder: PathBuf, paths: &[PathBuf]) -> Result<()> {
        // What Git writes when somebody only looks.
        const NOISE: [&str; 6] =
            ["index", "FETCH_HEAD", "ORIG_HEAD", "COMMIT_EDITMSG", "gc.log", "commit-graph"];
        let is_noise = |path: &PathBuf| {
            path.file_name().is_some_and(|name| NOISE.iter().any(|noise| name == *noise))
                || path.strip_prefix(&folder).is_ok_and(|inside| inside.starts_with("logs"))
        };
        if self.before.contains_key(&folder) && paths.iter().all(is_noise) {
            return Ok(());
        }
        let is_gone = !self.work.contains_key(&folder);
        let (mut steps, mut is_both, mut leads_out) = (Vec::new(), false, false);
        for path in paths {
            is_both |= self.person_changed(path)?;
            let now = self.now.get(path).cloned();
            let act = match self.work.get(path) {
                Some(work) if work.what == What::Folder => Act::Folder,
                Some(work) => {
                    leads_out |= self.leads_out(path, work);
                    self.act(path, work, now.as_ref())?.0
                }
                None if now.as_ref().is_some_and(|now| now.what == What::Folder) => {
                    if is_gone {
                        self.done.emptied.push(path.clone());
                    }
                    continue;
                }
                None if now.is_none() => continue,
                None => Act::Remove,
            };
            steps.push(Step { path: path.clone(), act, now });
        }
        let is_new = !self.before.contains_key(&folder);
        let fate = if is_both {
            if is_gone { Fate::Stays } else { Fate::Held("you changed it too") }
        } else if is_gone {
            Fate::Lands
        } else if self.is_shut(&folder) {
            Fate::Held(SHUT)
        } else if leads_out {
            Fate::Held(LEADS_OUT)
        } else {
            Fate::Runs("when git runs there")
        };
        let kind = match (is_new, is_gone) {
            (true, _) => ChangeKind::Added,
            (_, true) => ChangeKind::Removed,
            _ => ChangeKind::Changed,
        };
        if !steps.is_empty() {
            self.add(&folder, kind, fate, Lines::default(), steps);
        }
        Ok(())
    }

    /// What to write for the box's file or link, and whether a stand-in is
    /// left in it.
    fn act(&self, path: &Path, work: &Seen, now: Option<&Seen>) -> Result<(Act, bool)> {
        if let What::Link(target) = &work.what {
            return Ok((Act::Link(target.clone()), false));
        }
        let own = now.filter(|now| now.what == What::File);
        let was = self.before.get(path).is_some_and(Seen::runs);
        let mode = match own {
            // The person's own, but for a file that the box made a program,
            // or no program any more.
            Some(own) if work.runs() == was => own.mode,
            Some(own) if work.runs() => own.mode | (own.mode & 0o444) >> 2,
            Some(own) => own.mode & 0o666,
            None => work.mode & 0o755,
        };
        let mode = mode | 0o600;
        let from = self.copy.work.join(path);
        if !self.hiding.is_in(&from).map_err(Error::file("Reading", &from))? {
            return Ok((Act::File { text: None, mode }, false));
        }
        let Some(boxed) = contents(&from, LARGEST_TEXT)? else {
            return Ok((Act::File { text: None, mode }, true));
        };
        let before = match self.before.get(path).map(|seen| &seen.what) {
            Some(What::File) => contents(&self.copy.before.join(path), LARGEST_TEXT)?,
            _ => None,
        };
        let text = self.hiding.at_home(path, &boxed, &before.unwrap_or_default());
        let is_left = self.hiding.is_in_text(&text);
        Ok((Act::File { text: Some(text), mode }, is_left))
    }

    /// Whether the project has this already: a landing that was cut short, or
    /// two hands that wrote the same.
    fn is_already(&self, path: &Path, act: &Act, now: &Seen, work: &Seen) -> bool {
        let own = self.copy.project.join(path);
        match act {
            Act::Link(target) => now.what == What::Link(target.clone()),
            Act::File { .. } if now.what != What::File || now.runs() != work.runs() => false,
            Act::File { text: Some(text), .. } => {
                contents(&own, LARGEST_TEXT).is_ok_and(|own| own.as_ref() == Some(text))
            }
            Act::File { .. } => same(&own, &self.copy.work.join(path)).unwrap_or(false),
            Act::Remove | Act::Folder => false,
        }
    }

    /// Where the box's version of a path can stand: there, or under another
    /// name when a file or a link of the person's is in the place of one of
    /// its folders.
    fn place(&mut self, path: &Path) -> PathBuf {
        let folders: Vec<&Path> =
            path.ancestors().skip(1).filter(|f| f.iter().next().is_some()).collect();
        for folder in folders.into_iter().rev() {
            let shifted = match self.shifted.get(folder) {
                Some(shifted) => shifted.clone(),
                None => {
                    let is_taken = self.now.get(folder).is_some_and(|n| n.what != What::Folder);
                    if !is_taken || self.removed.contains(folder) {
                        continue;
                    }
                    let name = self.beside(folder);
                    self.shifted.insert(folder.to_owned(), name.clone());
                    name
                }
            };
            return path.strip_prefix(folder).map_or(shifted.clone(), |rest| shifted.join(rest));
        }
        path.to_owned()
    }

    /// A free name next to a path.
    fn beside(&mut self, path: &Path) -> PathBuf {
        let names = (1..).map(|number| beside(path, number));
        let is_free = |name: &PathBuf| {
            !self.now.contains_key(name)
                && !self.work.contains_key(name)
                && !self.given.contains(name)
        };
        let name = names.into_iter().find(is_free).unwrap_or_default();
        self.given.insert(name.clone());
        name
    }

    fn add(&mut self, path: &Path, kind: ChangeKind, fate: Fate, lines: Lines, steps: Vec<Step>) {
        let path = path.to_owned();
        self.done.changes.push(Change { path, kind, fate, lines, holds_stand_in: false, steps });
    }
}

/// The name of the box's version next to the person's: `notes.md.from-box`.
pub(super) fn beside(path: &Path, number: usize) -> PathBuf {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let end = if number == 1 { ".from-box".to_owned() } else { format!(".from-box-{number}") };
    // No disk takes a longer one.
    let most = 255 - end.len();
    let length = (0..=most.min(name.len())).rev().find(|at| name.is_char_boundary(*at));
    let name = name.get(..length.unwrap_or(0)).unwrap_or("");
    path.with_file_name(format!("{name}{end}"))
}

/// Everything below a folder in a tree.
fn children<'a>(tree: &'a Tree, folder: &'a Path) -> impl Iterator<Item = (&'a PathBuf, &'a Seen)> {
    let after = (std::ops::Bound::Excluded(folder.to_owned()), std::ops::Bound::Unbounded);
    tree.range(after).take_while(move |(path, _)| path.starts_with(folder))
}

fn is_empty(folder: &Path) -> bool {
    folder.read_dir().is_ok_and(|mut names| names.all(|n| n.is_ok_and(|n| n.file_name() == ".git")))
}

/// Whether two files hold the same bytes.
fn same(one: &Path, other: &Path) -> Result<bool> {
    let compare = || {
        let (one, other) = (tree::open_file(one)?, tree::open_file(other)?);
        if one.metadata()?.len() != other.metadata()?.len() {
            return Ok(false);
        }
        let (mut one, mut other) = (BufReader::new(one), BufReader::new(other));
        loop {
            let (left, right) = (one.fill_buf()?, other.fill_buf()?);
            let length = left.len().min(right.len());
            if left.get(..length) != right.get(..length) {
                return Ok(false);
            }
            if length == 0 {
                return Ok(left.len() == right.len());
            }
            one.consume(length);
            other.consume(length);
        }
    };
    compare().map_err(|why: io::Error| Error::file("Reading", one)(why))
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::symlink;

    use super::*;

    #[test]
    fn a_file_that_became_a_pipe_or_a_link_is_not_read() {
        let folder = tempfile::tempdir().unwrap();
        let path = |name: &str| folder.path().join(name);
        std::fs::write(path("file"), "").unwrap();
        assert!(same(&path("file"), &path("file")).unwrap());
        let made = std::process::Command::new("mkfifo").arg(path("pipe")).status().unwrap();
        assert!(made.success());
        symlink(path("file"), path("link")).unwrap();
        for name in ["pipe", "link"] {
            assert!(same(&path("file"), &path(name)).is_err(), "{name}");
            assert!(same(&path(name), &path("file")).is_err(), "{name}");
            assert!(contents(&path(name), LARGEST_TEXT).is_err(), "{name}");
        }
        assert_eq!(hide::boxed_text(&path("pipe")), None);
        assert_eq!(settings::in_file(&path("pipe")), None);
        // A skill may be a link, and its hooks count then too.
        assert_eq!(hide::boxed_text(&path("link")).as_deref(), Some(""));
    }
}
