//! The landing: everything that can fail is done before anything changes.

use std::collections::HashSet;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Error, Host, Result, new_id};
use rv_undo::{Budget, Copy, Keeper, Loss};
use serde::{Deserialize, Serialize};

use super::commits::{Commits, Plan};
use super::compare::{Act, Compared, Step, beside};
use super::place::{Place, Ready};
use super::{Change, ChangeKind, Fate, Homecoming, Lines, held};
use crate::ProjectCopy;
use crate::copy;
use crate::tree::{self, Take, What};

/// What a landing needs besides the work.
#[derive(Debug, Clone, Copy)]
pub struct Landing<'a> {
    /// Keeps what is replaced.
    pub keeper: &'a Keeper,
    /// Whose work it is.
    pub host: Host,
    /// The command that made the box: `rv claude`.
    pub command: &'a str,
    /// Where files wait that did not come home. Each landing gets a folder
    /// of its own in it.
    pub held: &'a Path,
}

/// What came home.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Landed {
    /// The id of the copy that `rv undo` puts back.
    pub kept: Option<String>,
    /// How many files the box changed, made or removed here.
    pub files: usize,
    /// Their lines.
    pub lines: Lines,
    /// How many commits.
    pub commits: usize,
    /// What both sides changed, and the name the box's version got.
    pub beside: Vec<(PathBuf, PathBuf)>,
    /// Branches that both sides moved, and the name the box's got.
    pub branches: Vec<(String, String)>,
    /// What the box removed and the person changed. It is still there.
    pub stayed: Vec<PathBuf>,
    /// What did not come home.
    pub held: Vec<Held>,
    /// Where that is.
    pub held_in: Option<PathBuf>,
    /// Files that came with a stand-in where a key would be. Those that stand
    /// in [`Self::beside`] too did not replace the person's own for that.
    pub stand_ins: Vec<PathBuf>,
}

/// One thing that did not come home, and why.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Held {
    /// Its path in the project.
    pub path: PathBuf,
    /// "would run on this computer at every commit".
    pub why: String,
    /// When this computer would run it: "at every commit". Only such a file
    /// can still be let in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runs: Option<String>,
    /// It has a stand-in where a key would be.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_stand_in: bool,
}

impl Landed {
    /// Whether the project is as it was.
    #[must_use]
    pub const fn is_nothing(&self) -> bool {
        self.files + self.commits == 0 && self.beside.is_empty() && self.branches.is_empty()
    }
}

/// A step whose new contents are written.
struct Staged<'a> {
    step: &'a Step,
    to: PathBuf,
    ready: Option<Ready>,
    /// For what both sides changed.
    of: Option<&'a Path>,
}

impl Homecoming {
    /// Brings everything home that may come. What does not is saved in
    /// [`Landing::held`]. When something fails, the project is put back as
    /// it was.
    ///
    /// # Errors
    ///
    /// When a file cannot be kept or written. The copy still has all the
    /// work.
    pub fn land(self, copy: &ProjectCopy, landing: &Landing<'_>) -> Result<Landed> {
        let id = new_id(Timestamp::now());
        let held = landing.held.join(&id);
        let landed = self.land_as(&id, &held, copy, landing);
        let _ = match &landed {
            // Without the note the files are still where the screen says.
            Ok(landed) => held::note(landed, landing.host, &copy.project).is_ok(),
            Err(_) => std::fs::remove_dir_all(&held).is_ok(),
        };
        // The copy goes away next, so all of it must be on the disk.
        rustix::fs::sync();
        landed
    }

    fn land_as(
        self,
        id: &str,
        held: &Path,
        copy: &ProjectCopy,
        landing: &Landing<'_>,
    ) -> Result<Landed> {
        Place::clear(&copy.project);
        let mut landed = Landed::default();
        for change in &self.changes {
            landed.tell(copy, change, held)?;
        }
        let is_new = !copy.project.join(".git").exists();
        let mut commits = self.commits.as_ref();
        if let Some(found) = commits.filter(|_| !is_new)
            && let Err(why) = found.fetch(&copy.project)
        {
            landed.hold_commits(found, &why, held)?;
            commits = None;
        }
        let is_landing = |change: &&Change| matches!(change.fate, Fate::Lands | Fate::Beside(_));
        let files = &self.files;
        if commits.is_none()
            && !self.changes.iter().any(|change| is_landing(&change))
            && files.quiet.is_empty()
            && files.folders.is_empty()
            && files.emptied.is_empty()
        {
            return Ok(landed);
        }

        let open = Error::file("Writing", &copy.project);
        let mut place = Place::open(&copy.project, id).map_err(open)?;
        let mut staged = Vec::new();
        for change in self.changes.iter().filter(is_landing) {
            stage(copy, &mut place, change, &mut staged)?;
        }
        for step in &files.quiet {
            staged.push(ready(copy, &mut place, step, step.path.clone(), None)?);
        }
        let mut losses = losses(copy, &staged, files);
        let mut plan = Plan::default();
        if let Some(found) = commits {
            plan = found.plan(copy)?;
            losses.splice(0..0, plan.losses(&copy.project)).for_each(drop);
            let repository = place.stage().join(REPOSITORY);
            if is_new && let Err(why) = found.make_repository(copy, &plan, &repository) {
                landed.hold_commits(found, &why, held)?;
                commits = None;
            } else if is_new {
                losses.push(new_repository(copy, &repository)?);
            }
        }

        let keeper = landing.keeper.clone().started_in(&copy.project);
        let (host, command, budget) = (landing.host, landing.command, Budget::unlimited());
        let kept = keeper.keep(id, host, command, &losses.into(), budget)?;
        check(copy, &staged, kept.as_ref())?;
        landed.kept = kept.map(|kept| kept.id);
        let done = match commits {
            Some(_) if is_new => put_repository(copy, &place)
                .and_then(|()| put(copy, &place, &staged, files, &mut landed)),
            Some(commits) => put(copy, &place, &staged, files, &mut landed)
                .and_then(|()| commits.land(&copy.project, &plan)),
            None => put(copy, &place, &staged, files, &mut landed),
        };
        drop(place);
        if let Err(why) = done {
            let is_back = landed
                .kept
                .is_none_or(|id| keeper.put_back(&id).is_ok_and(|back| back.left.is_empty()));
            let then = if is_back {
                "Your project is as it was."
            } else {
                "rv undo takes back what came home."
            };
            return Err(Error::NotHere(format!("{why}. {then}")));
        }
        landed.commits = commits.map_or(0, |commits| commits.count);
        landed.branches = plan.beside;
        Ok(landed)
    }
}

impl Landed {
    /// Counts a change, and saves it when it did not come home.
    fn tell(&mut self, copy: &ProjectCopy, change: &Change, held: &Path) -> Result<()> {
        let mut runs = None;
        let why = match &change.fate {
            // Git's settings are no file of the project.
            Fate::Lands if change.path.starts_with(".git") => return Ok(()),
            Fate::Lands => {
                self.files += 1;
                self.lines.added += change.lines.added;
                self.lines.removed += change.lines.removed;
                if change.holds_stand_in {
                    self.stand_ins.push(change.path.clone());
                }
                return Ok(());
            }
            Fate::Beside(_) => {
                if change.holds_stand_in {
                    self.stand_ins.push(change.path.clone());
                }
                return Ok(());
            }
            Fate::Stays => {
                self.stayed.push(change.path.clone());
                return Ok(());
            }
            Fate::Runs(when) => {
                runs = Some((*when).to_owned());
                format!("would run on this computer {when}")
            }
            Fate::Held(why) => (*why).to_owned(),
        };
        if change.kind != ChangeKind::Removed {
            let to = held_as(&held.join(&change.path));
            save(&copy.work.join(&change.path), &to)?;
            // With the project's own keys, as it would have come home.
            if let [Step { act: Act::File { text: Some(text), mode }, .. }] = &*change.steps {
                let own = std::fs::Permissions::from_mode(*mode);
                std::fs::set_permissions(&to, own)
                    .and_then(|()| std::fs::write(&to, text))
                    .map_err(Error::file("Writing", &to))?;
            }
            self.held_in = Some(held.to_owned());
        }
        let (path, has_stand_in) = (change.path.clone(), change.holds_stand_in);
        self.held.push(Held { path, why, runs, has_stand_in });
        Ok(())
    }

    /// Git refused the commits. They stay in a repository of their own, from
    /// which the person can take them.
    fn hold_commits(&mut self, commits: &Commits, why: &Error, held: &Path) -> Result<()> {
        let path = PathBuf::from("commits.git");
        save(&commits.inbox, &held.join(&path))?;
        self.held_in = Some(held.to_owned());
        let why = format!("the commits did not come home: {why}");
        self.held.push(Held { path, why, runs: None, has_stand_in: false });
        Ok(())
    }
}

fn stage<'a>(
    copy: &ProjectCopy,
    place: &mut Place,
    change: &'a Change,
    staged: &mut Vec<Staged<'a>>,
) -> Result<()> {
    for step in &change.steps {
        let (to, of) = match &change.fate {
            Fate::Beside(name) => (name.clone(), Some(&*change.path)),
            _ => (step.path.clone(), None),
        };
        staged.push(ready(copy, place, step, to, of)?);
    }
    Ok(())
}

fn ready<'a>(
    copy: &ProjectCopy,
    place: &mut Place,
    step: &'a Step,
    to: PathBuf,
    of: Option<&'a Path>,
) -> Result<Staged<'a>> {
    let from = copy.work.join(&step.path);
    let ready = match &step.act {
        Act::File { text, mode } => Some(place.file(&from, text.as_deref(), *mode)),
        Act::Link(target) => Some(place.link(target)),
        Act::Folder | Act::Remove => None,
    };
    let ready = ready.transpose().map_err(Error::file("Copying", &from))?;
    Ok(Staged { step, to, ready, of })
}

/// Where a new repository is made ready.
const REPOSITORY: &str = "repository";

/// The keeper notes the folders on the way to a new file. An empty folder is
/// named by a file that never comes.
pub(super) fn in_folder(path: &Path) -> PathBuf {
    path.join(".rv-none")
}

fn losses(copy: &ProjectCopy, staged: &[Staged<'_>], files: &Compared) -> Vec<Loss> {
    let gone = replaced(copy, staged);
    let new_file = |one: &Staged<'_>| {
        let path = copy.project.join(&one.to);
        match one.step.act {
            Act::Folder => Some(in_folder(&path)),
            _ => (one.ready.is_some() && !gone.contains(&path)).then_some(path),
        }
    };
    let empty = files.folders.iter().filter(|folder| folder.is_empty);
    let empty = empty.map(|folder| in_folder(&copy.project.join(&folder.path)));
    let new: Vec<PathBuf> = staged.iter().filter_map(new_file).chain(empty).collect();
    let mut losses = Vec::new();
    if !gone.is_empty() {
        losses.push(Loss::Exactly(gone));
    }
    if !new.is_empty() {
        losses.push(Loss::New(new));
    }
    losses
}

/// Every name in a repository that is about to be the project's.
fn new_repository(copy: &ProjectCopy, ready: &Path) -> Result<Loss> {
    let names = tree::read(&ready.join(".git"), |_, _, _| Take::All)?;
    let git = copy.project.join(".git");
    let paths = names.iter().map(|(path, seen)| match seen.what {
        What::Folder => in_folder(&git.join(path)),
        _ => git.join(path),
    });
    Ok(Loss::New(paths.collect()))
}

fn put_repository(copy: &ProjectCopy, place: &Place) -> Result<()> {
    let git = Place::made(&format!("{REPOSITORY}/.git"));
    let is_put = place.put(&git, Path::new(".git"), None).and_then(|is_put| {
        if is_put { Ok(()) } else { Err(std::io::ErrorKind::AlreadyExists.into()) }
    });
    is_put.map_err(Error::file("Making", &copy.project.join(".git")))
}

/// What the landing takes away: files, links, and folders that become a file.
fn replaced(copy: &ProjectCopy, staged: &[Staged<'_>]) -> Vec<PathBuf> {
    let own = staged.iter().filter(|one| one.of.is_none() && one.step.act != Act::Folder);
    let own = own.map(|one| (copy.project.join(&one.to), one));
    let is_folder = |path: &Path| path.symlink_metadata().is_ok_and(|meta| meta.is_dir());
    let mut gone: Vec<PathBuf> = Vec::new();
    let mut paths: Vec<PathBuf> = own
        .filter(|(path, one)| one.step.now.is_some() || is_folder(path))
        .map(|(p, _)| p)
        .collect();
    paths.sort();
    for path in paths {
        if !gone.last().is_some_and(|last| path.starts_with(last)) {
            gone.push(path);
        }
    }
    gone
}

/// Nothing is replaced that was not kept.
fn check(copy: &ProjectCopy, staged: &[Staged<'_>], kept: Option<&Copy>) -> Result<()> {
    let kept: HashSet<&Path> = kept
        .iter()
        .flat_map(|copy| copy.files.iter().filter(|file| file.kind != rv_undo::Kind::Nothing))
        .map(|file| &*file.was_at)
        .collect();
    let lost = replaced(copy, staged).into_iter().find(|path| !kept.contains(&**path));
    lost.map_or(Ok(()), |path| {
        let path = path.display();
        Err(Error::NotHere(format!("rv could not keep a copy of {path}, so nothing came home.")))
    })
}

/// Takes away first, then puts in place.
fn put(
    copy: &ProjectCopy,
    place: &Place,
    staged: &[Staged<'_>],
    files: &Compared,
    landed: &mut Landed,
) -> Result<()> {
    let failed = |path: &Path| {
        let path = copy.project.join(path);
        move |why| Error::file("Writing", &path)(why)
    };
    for one in staged.iter().filter(|one| one.step.act == Act::Remove) {
        let Some(now) = &one.step.now else { continue };
        if !place.remove(&one.to, now).map_err(failed(&one.to))? {
            landed.stayed.push(one.to.clone());
        }
    }
    for folder in &files.emptied {
        place.remove_folder(folder).map_err(failed(folder))?;
    }
    let made: Vec<_> = files.folders.iter().filter(|folder| !place.has(&folder.path)).collect();
    for folder in made.iter().filter(|folder| folder.is_empty) {
        place.make_folder(&folder.path).map_err(failed(&folder.path))?;
    }
    for one in staged {
        let Some(ready) = &one.ready else {
            if one.step.act == Act::Folder {
                place.make_folder(&one.to).map_err(failed(&one.to))?;
            }
            continue;
        };
        let was = one.step.now.as_ref().filter(|_| one.of.is_none());
        let mut to = one.to.clone();
        // The person was quicker: what stands there is not what rv looked at.
        let mut number = 1;
        while !place.put(ready, &to, was.filter(|_| to == one.to)).map_err(failed(&to))? {
            to = beside(&first_taken(place, &one.to), number);
            number += 1;
            if number > 100 {
                return Err(failed(&one.to)(std::io::ErrorKind::AlreadyExists.into()));
            }
        }
        match one.of {
            Some(of) => landed.beside.push((of.to_owned(), to)),
            None if to != one.to => landed.beside.push((one.to.clone(), to)),
            None => {}
        }
    }
    for folder in made.iter().rev().filter(|folder| place.has(&folder.path)) {
        place.set_mode(&folder.path, folder.mode).map_err(failed(&folder.path))?;
    }
    Ok(())
}

/// The path itself, or the one next to a file that stands where one of its
/// folders should.
fn first_taken(place: &Place, path: &Path) -> PathBuf {
    let is_taken = |folder: &&Path| place.has(folder) && !place.is_folder(folder);
    let taken = path.ancestors().skip(1).filter(|f| f.iter().next().is_some()).filter(is_taken);
    taken.last().map_or_else(|| path.to_owned(), Path::to_owned)
}

/// The name of a repository that waits. It is none until a person lets it in:
/// Git would run its hooks as soon as somebody looks at it.
pub(super) const GIT_FROM_BOX: &str = ".git-from-box";

/// Where a path of the project waits, below the folder of its landing.
pub(super) fn held_as(path: &Path) -> PathBuf {
    let is_git = path.file_name().is_some_and(|name| tree::folded(Path::new(name)) == ".git");
    // Of the project's own, only a file or two are here.
    if is_git { path.with_file_name(GIT_FROM_BOX) } else { path.to_owned() }
}

/// Copies a file, a link or a folder to where the person can look at it. rv's
/// own folder is closed to agents.
fn save(from: &Path, to: &Path) -> Result<()> {
    let make = || {
        let seen = tree::look(from)?.ok_or(std::io::ErrorKind::NotFound)?;
        if let Some(folder) = to.parent() {
            copy::private_folder(folder)?;
        }
        match seen.what {
            What::Link(target) => std::os::unix::fs::symlink(target, to),
            What::File => rv_undo::copy_file(from, to),
            What::Folder => copy::private_folder(to),
            What::Other => Ok(()),
        }
    };
    make().map_err(Error::file("Copying", from))?;
    if from.is_dir() && !from.is_symlink() {
        for entry in from.read_dir().map_err(Error::file("Reading", from))? {
            let name = entry.map_err(Error::file("Reading", from))?.file_name();
            save(&from.join(&name), &held_as(&to.join(&name)))?;
        }
    }
    Ok(())
}
