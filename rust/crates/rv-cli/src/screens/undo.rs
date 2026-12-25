//! `rv undo`.

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant};

use jiff::{SignedDuration, Timestamp};
use rv_core::{Paths, Result};
use rv_log::{Entry, Event, Log, NotKept};
use rv_undo::{Copy, Keeper, KeptFile, KeptReference, Kind, PutBack};

use super::log;
use crate::hook::project;
use crate::look::{
    self, Key, List, Mark, Row, Stage, Tone, agent, ago, beside, count, green, grey, pad, plain,
    red, sentence, short_id,
};
use crate::person;

/// How many copies a list shows. An older one still comes back by its id,
/// which `rv log` shows.
const MOST_LISTED: usize = 30;

/// Why more, or less, may be back than what the command deleted.
const IN_CASE: &str = "The command did not say what it deletes, so rv kept the project in case. \
                       What is gone elsewhere may have no copy.";

/// How long the spinner shows at least.
const LEAST: Duration = Duration::from_millis(450);

/// How long `rv undo` alone also undoes an undo.
const JUST_MADE: SignedDuration = SignedDuration::from_mins(10);

/// Puts one copy back. Without an id a person picks one from a list that
/// opens on the newest. For anybody else it is that of the newest command
/// from this folder; typed again, that of the one before. When there is none
/// left, an undo that just replaced something is undone.
pub(super) fn show(id: Option<&str>, list: bool, paths: &Paths) -> Result<ExitCode> {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    if let Some(id) = id {
        let copy = keeper.find(id)?;
        if !list {
            return put_back(&keeper, &copy, paths);
        }
        look::header("undo", "");
        print(&[&by_now(&keeper, copy)], paths);
        return Ok(ExitCode::SUCCESS);
    }
    let copies = copies(&keeper)?;
    if list || person::is_here() {
        return choose(&keeper, &copies, list, paths);
    }
    match waiting_here(&copies).next().or_else(|| last_undo(&copies)) {
        Some(copy) => match Lost::newest(&copies, false, paths) {
            Some(lost) => Ok(lost.is_newer_than(copy, paths)),
            None => put_back(&keeper, copy, paths),
        },
        None => nothing_here(&copies, false, paths),
    }
}

/// Every copy, newest first, with what it would bring back by now.
pub(super) fn copies(keeper: &Keeper) -> Result<Vec<Copy>> {
    Ok(keeper.list()?.into_iter().map(|copy| by_now(keeper, copy)).collect())
}

/// What was put back already, or takes files away again, stays as it was.
pub(super) fn by_now(keeper: &Keeper, copy: Copy) -> Copy {
    let is_waiting = copy.put_back.is_none() && copy.undoes.is_none();
    if is_waiting { keeper.now(copy) } else { copy }
}

/// Whether rv kept something in case, and nothing of it is gone.
pub(super) fn is_idle(copy: &Copy) -> bool {
    copy.put_back.is_none()
        && copy.undoes.is_none()
        && copy.missing.is_empty()
        && !copy.brings_back()
}

/// A command that deleted something, and there is no copy of it.
struct Lost {
    entry: Entry,
    why: NotKept,
}

impl Lost {
    /// The newest one from here, or from anywhere, when it ran after
    /// everything that has a copy. An undo since then has one too.
    fn newest(copies: &[Copy], all: bool, paths: &Paths) -> Option<Self> {
        let here = here();
        let is_here = |project: Option<&Path>| all || is_from(project, here.as_deref());
        let mut from_here = copies.iter().filter(|copy| is_here(copy.project.as_deref()));
        let since = from_here.find(|copy| !is_idle(copy)).map(|copy| copy.at);
        let entries = Log::at(paths.log()).entries().ok()?.take(log::MOST_READ);
        entries
            .map_while(rv_core::Result::ok)
            .take_while(|entry| since.is_none_or(|since| entry.at > since))
            .find_map(|entry| {
                let Event::Judged { not_kept: Some(why), .. } = entry.event else { return None };
                let from = entry.cwd.as_deref();
                let project = from.map(|from| project(from).unwrap_or_else(|| from.to_owned()));
                is_here(project.as_deref()).then_some(Self { entry, why })
            })
    }

    /// `rm -rf "$OUT", 2m ago`
    fn title(&self, paths: &Paths) -> String {
        let says = log::says(&self.entry.event, paths.home());
        format!("{says}, {}", ago(self.entry.at, Timestamp::now()))
    }

    /// The command stands above what can come back.
    fn show(&self, paths: &Paths) {
        let what = log::says(&self.entry.event, paths.home());
        let when = ago(self.entry.at, Timestamp::now());
        look::bar(Tone::Amber, &what, &when, log::no_copy(self.why));
        look::blank();
    }

    /// Nobody picked, and what would come back is not what the newest command
    /// deleted.
    fn is_newer_than(&self, copy: &Copy, paths: &Paths) -> ExitCode {
        look::result(Mark::Partly, "The newest command here has no copy", "");
        look::detail(&format!("{}. {}", self.title(paths), log::no_copy(self.why)));
        look::next("Undo the one before it", &format!("rv undo {}", short_id(&copy.id)));
        ExitCode::FAILURE
    }
}

/// Puts back what `rv log` shows.
pub(super) fn put_one_back(id: &str, paths: &Paths) -> Result<ExitCode> {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let copy = keeper.find(id)?;
    put_back(&keeper, &copy, paths)
}

/// The commands from this folder that were not undone yet, newest first.
fn waiting_here(copies: &[Copy]) -> impl Iterator<Item = &Copy> {
    waiting(copies).filter(|copy| is_from_here(copy))
}

/// The commands that took something away that is still in a copy.
pub(super) fn waiting(copies: &[Copy]) -> impl Iterator<Item = &Copy> {
    copies.iter().filter(|copy| copy.undoes.is_none() && is_waiting(copy))
}

pub(super) fn is_waiting(copy: &Copy) -> bool {
    copy.put_back.is_none() && copy.brings_back()
}

/// The undo that was just made here, when undoing it only brings something
/// back. One that would delete or write over what just came back needs its id:
/// whoever types `rv undo` twice wants no damage again.
fn last_undo(copies: &[Copy]) -> Option<&Copy> {
    let last = copies.first().filter(|copy| copy.undoes.is_some() && copy.put_back.is_none())?;
    let is_new =
        |file: &KeptFile| file.kind != Kind::Nothing && file.was_at.symlink_metadata().is_err();
    let only_brings = last.brings_back() && last.git.is_empty() && last.files.iter().all(is_new);
    let is_fresh = Timestamp::now().duration_since(last.at) < JUST_MADE;
    (only_brings && is_fresh && is_from_here(last)).then_some(last)
}

/// The folder this runs in. It may be what was deleted; the shell still knows
/// its name.
fn here() -> Option<PathBuf> {
    std::env::current_dir().ok().or_else(|| std::env::var_os("PWD").map(PathBuf::from))
}

fn is_from_here(copy: &Copy) -> bool {
    is_from(copy.project.as_deref(), here().as_deref())
}

fn is_from(project: Option<&Path>, here: Option<&Path>) -> bool {
    match (here, project) {
        (Some(here), Some(project)) => here.starts_with(project) || project.starts_with(here),
        _ => false,
    }
}

fn nothing_here(copies: &[Copy], all: bool, paths: &Paths) -> Result<ExitCode> {
    look::result(Mark::Off, "Nothing to undo here", "");
    if let Some(lost) = Lost::newest(copies, all, paths) {
        look::detail(&format!("The newest command here has no copy: {}", lost.title(paths)));
        look::next("Why", &format!("rv why {}", short_id(&lost.entry.id)));
    } else if let Some(copy) = copies
        .iter()
        .find(|copy| all || is_from_here(copy))
        .filter(|copy| copy.undoes.is_none() && copy.put_back.is_none() && !copy.missing.is_empty())
    {
        // A project too large for a copy in case: all that is in it is there
        // still, and the rest may be gone.
        let ran = ago(copy.at, Timestamp::now());
        look::detail(&format!(
            "The newest command here has only a part of its copy: {}, {ran}.",
            title(copy)
        ));
        copy.missing.iter().for_each(|sentence| look::point(&plain(sentence)));
        look::next("Why", &format!("rv why {}", short_id(&copy.id)));
    } else if let Some(other) = waiting(copies).next() {
        let from = other.project.as_deref().map(|p| look::place(p, paths.home()));
        let from = from.map(|from| format!(" from {from}")).unwrap_or_default();
        let ran = ago(other.at, Timestamp::now());
        look::detail(&format!("The newest copy is{from}: {}, {ran}", title(other)));
        look::next("Put that back", &format!("rv undo {}", short_id(&other.id)));
    } else if let Some(last) = copies.first().filter(|c| c.undoes.is_some()) {
        look::detail("Every command that rv kept a copy for is undone.");
        look::next("Undo the last undo", &format!("rv undo {}", short_id(&last.id)));
    } else {
        look::detail("rv keeps a copy when a command of an agent deletes or overwrites something.");
        look::next("See what agents did", "rv log");
    }
    Ok(ExitCode::SUCCESS)
}

/// Lets a person pick one, and shows what would come back before they do.
/// `all` is about every folder, and for a pipe a plain list.
fn choose(keeper: &Keeper, copies: &[Copy], all: bool, paths: &Paths) -> Result<ExitCode> {
    let here = here();
    let offers = |copy: &&Copy| {
        // An undo can be undone, also when that only takes files away again.
        let does_something = copy.brings_back() || copy.undoes.is_some();
        let is_here = || is_from(copy.project.as_deref(), here.as_deref());
        does_something && (all || (copy.put_back.is_none() && is_here()))
    };
    let is_open = person::is_here();
    let offered: Vec<&Copy> = copies
        .iter()
        .filter(offers)
        .filter(|copy| is_open && copy.put_back.is_none() || !is_open && copy.brings_back())
        .take(MOST_LISTED)
        .collect();
    let place = here.as_deref().map(|here| look::place(here, paths.home())).unwrap_or_default();
    look::header("undo", if all { "every folder" } else { &place });
    if offered.is_empty() {
        return nothing_here(copies, all, paths);
    }
    if let Some(lost) = Lost::newest(copies, all, paths) {
        lost.show(paths);
    }
    if !is_open {
        print(&offered, paths);
        match waiting(copies).next() {
            Some(newest) => {
                look::next("Put one back", &format!("rv undo {}", short_id(&newest.id)));
            }
            None => look::next("See what agents did", "rv log"),
        }
        return Ok(ExitCode::SUCCESS);
    }
    let rows = offered.iter().map(|copy| Row::new(row(copy, false))).collect();
    let mut list = List::new(rows, "↑↓ move   ⏎ put it back   esc");
    let view = |at: usize| offered.get(at).map(|copy| view(copy, all, paths)).unwrap_or_default();
    match list.wait(&[Key::Enter], &view) {
        (at, Key::Enter) => {
            list.clear();
            offered.get(at).map_or(Ok(ExitCode::SUCCESS), |copy| put_back(keeper, copy, paths))
        }
        _ => {
            list.leave();
            look::blank();
            look::detail("Nothing changed.");
            Ok(ExitCode::SUCCESS)
        }
    }
}

fn print(copies: &[&Copy], paths: &Paths) {
    for copy in copies {
        look::say(&row(copy, true));
        let mut under = holds(copy, paths.home());
        if let Some(at) = copy.put_back {
            under.push_str(&format!(" · put back {}", ago(at, Timestamp::now())));
        } else if !copy.missing.is_empty() {
            under.push_str(" · not everything");
        }
        look::say(&format!("{:WHAT$}{}", "", grey(&under)));
    }
}

/// Where the command stands in a row that starts with an id.
const WHAT: usize = 34;

/// `  ↶ 4m ago     Claude       rm -rf src/legacy                12 files`
fn row(copy: &Copy, has_id: bool) -> String {
    let when = pad(&ago(copy.at, Timestamp::now()), 10);
    let ahead = format!("{when} {}", pad(agent(copy.host), 8));
    let id = if has_id { format!("{}  ", short_id(&copy.id)) } else { String::new() };
    let title = title(copy);
    let left = format!("  {} {} {title}", mark(copy), grey(&format!("{id}{ahead}")));
    beside(&left, &grey(&how_much(copy)))
}

/// What would come back, and what would go.
fn view(copy: &Copy, all: bool, paths: &Paths) -> Vec<String> {
    let mut lines = Vec::new();
    let names = parts(copy, paths.home());
    let from = copy.project.as_deref().filter(|_| all);
    let from = from.map(|p| format!(", in {}", look::place(p, paths.home()))).unwrap_or_default();
    lines.push(format!("  {}", grey(&format!("Brings back{from}"))));
    if !names.is_empty() {
        let names: Vec<String> = few(names.into_iter().map(|part| part.name).collect());
        lines.push(beside(&format!("    {}", names.join(" · ")), ""));
    }
    let files = files(copy);
    let mut changes = Vec::new();
    if files > 0 {
        let come = if files == 1 { "file comes back" } else { "files come back" };
        changes.push(green(&format!("+ {} {come}", count(files, "", ""))));
    }
    let named = names_of_git(copy).count();
    if files == 0 && named > 0 {
        changes.push(green("+ its commits come back"));
    }
    match copy.new_files() {
        0 => {}
        1 => changes.push(red("− 1 new file goes again")),
        new => changes.push(red(&format!("− {} new files go again", count(new, "", "")))),
    }
    if changes.is_empty() && !copy.git.is_empty() {
        changes.push(green("+ the commit and the staged files as they were"));
    }
    if copy.new_files() == 0 {
        changes.push(grey("nothing else changes"));
    }
    lines.push(format!("    {}", changes.join("   ")));
    if !copy.missing.is_empty() {
        lines.push(beside(&format!("    {}", grey(&plain(&copy.missing.join(" ")))), ""));
    }
    lines
}

/// `12 files`, `a branch`: what fits at the end of a row.
pub(super) fn how_much(copy: &Copy) -> String {
    let files = files(copy);
    if files > 0 {
        return count(files, "file", "files");
    }
    let mut git = copy.references.iter().filter(|r| r.commit.is_some());
    if let Some(first) = git.next() {
        let is = |start: &str| first.name.starts_with(start);
        let more = git.count();
        return match more {
            0 if is("refs/heads/") => "a branch".to_owned(),
            0 if is("refs/tags/") => "a tag".to_owned(),
            0 => "a stash entry".to_owned(),
            more => count(more + 1, "name in Git", "names in Git"),
        };
    }
    match copy.new_files() {
        0 if !copy.git.is_empty() => "a commit".to_owned(),
        0 => "nothing".to_owned(),
        new => count(new, "new file", "new files"),
    }
}

/// How many files and links are in a copy.
fn files(copy: &Copy) -> usize {
    let own = copy.files.iter().filter(|f| f.of_git.is_none() && f.kind != Kind::Nothing);
    let files: u64 = own.map(|file| file.entries.saturating_sub(file.folders)).sum();
    usize::try_from(files).unwrap_or(usize::MAX)
}

pub(super) const fn mark(copy: &Copy) -> Mark {
    match copy.put_back {
        Some(_) => Mark::Done,
        None if copy.missing.is_empty() => Mark::Kept,
        None => Mark::Partly,
    }
}

/// The command, on one line.
fn title(copy: &Copy) -> String {
    let command = plain(&copy.command);
    if copy.undoes.is_some() { format!("the undo of {command}") } else { command }
}

/// What is in a copy: `dist (3 files), notes.txt and the branch feature`.
pub(super) fn holds(copy: &Copy, home: &Path) -> String {
    let parts = parts(copy, home);
    if !parts.is_empty() {
        return look::and(&few(parts.iter().map(Part::whole).collect()));
    }
    if copy.new_files() > 0 {
        return count(copy.new_files(), "new file", "new files");
    }
    if let Some(git) = copy.git.first() {
        let branch = git.branch.as_deref().and_then(|name| name.strip_prefix("refs/heads/"));
        return branch.map_or("the last commit".to_owned(), |b| format!("the branch {}", plain(b)));
    }
    "nothing could be kept".to_owned()
}

/// One thing in a copy.
#[derive(Debug, Clone)]
struct Part {
    /// `dist`, `the branch feature`
    name: String,
    /// How many files a folder held.
    files: Option<String>,
}

impl Part {
    /// `dist (3 files)`
    fn whole(&self) -> String {
        match &self.files {
            Some(files) => format!("{} ({files})", self.name),
            None => self.name.clone(),
        }
    }
}

/// Each thing in a copy by its name.
fn parts(copy: &Copy, home: &Path) -> Vec<Part> {
    let there: Vec<&KeptFile> = copy
        .files
        .iter()
        .filter(|f| f.of_git.is_none() && f.kind != Kind::Nothing && f.entries > 0)
        .collect();
    // An undo lists a folder and what it replaced in it one by one.
    let is_in = |file: &KeptFile, folder: &KeptFile| {
        let inside = file.was_at != folder.was_at && file.was_at.starts_with(&folder.was_at);
        inside && folder.kind == Kind::Folder
    };
    let own = there.iter().filter(|file| !there.iter().any(|folder| is_in(file, folder)));
    let shown = own.map(|file| {
        let inside = copy.project.as_deref().and_then(|p| file.was_at.strip_prefix(p).ok());
        let name = match inside.filter(|p| !p.as_os_str().is_empty()) {
            Some(inside) => plain(&inside.display().to_string()),
            None => look::place(&file.was_at, home),
        };
        if file.kind != Kind::Folder {
            return Part { name, files: None };
        }
        let held = there.iter().filter(|other| other.was_at == file.was_at || is_in(other, file));
        let files: u64 = held.map(|f| f.entries.saturating_sub(f.folders)).sum();
        let files = usize::try_from(files).unwrap_or(usize::MAX);
        Part { name, files: Some(count(files, "file", "files")) }
    });
    shown.chain(names_of_git(copy).map(|name| Part { name, files: None })).collect()
}

/// The branches, tags and stash entries in a copy.
fn names_of_git(copy: &Copy) -> impl Iterator<Item = String> {
    copy.references.iter().filter(|r| r.commit.is_some()).map(reference)
}

/// The first few, and how many more there are.
fn few(mut names: Vec<String>) -> Vec<String> {
    const MOST: usize = 4;
    if names.len() > MOST {
        let more = names.split_off(MOST - 1).len();
        names.push(count(more, "more", "more"));
    }
    names
}

fn reference(kept: &KeptReference) -> String {
    let named = |kind: &str, name: &str| format!("the {kind} {}", plain(name));
    if let Some(name) = kept.name.strip_prefix("refs/heads/") {
        named("branch", name)
    } else if let Some(name) = kept.name.strip_prefix("refs/tags/") {
        named("tag", name)
    } else if kept.name == "refs/stash" {
        let message = kept.message.as_deref().map(|m| format!(" “{}”", plain(m)));
        format!("a stash entry{}", message.unwrap_or_default())
    } else {
        plain(&kept.name)
    }
}

fn put_back(keeper: &Keeper, copy: &Copy, paths: &Paths) -> Result<ExitCode> {
    let kept = keeper.find(&copy.id)?;
    let in_case = kept.is_in_case();
    let copy = &by_now(keeper, kept);
    if in_case && is_idle(copy) {
        look::result(Mark::Off, "Nothing of this project is gone", "");
        look::detail(IN_CASE);
        return Ok(ExitCode::SUCCESS);
    }
    let stage = Stage::new();
    let step = stage.act("", "Putting it back");
    let began = Instant::now();
    let done = keeper.put_back(&copy.id);
    // Long enough to see that something happened.
    if let Some(rest) = LEAST.checked_sub(began.elapsed()).filter(|_| stage.is_live()) {
        std::thread::sleep(rest);
    }
    drop((step, stage));
    let done = done?;

    let whole = done.left.is_empty() && copy.missing.is_empty();
    let ran = ago(copy.at, Timestamp::now());
    match (back(&done, copy, whole, paths.home()), whole) {
        (Some((back, files)), true) => {
            let note = files.map(|files| format!("{files}, ")).unwrap_or_default();
            let from = if ran == "just now" { ran } else { format!("from {ran}") };
            look::success(&back, &format!("{note}{from}"));
        }
        (Some((back, _)), false) => {
            look::result(Mark::Partly, &format!("{back}, but not everything"), "");
        }
        (None, true) => look::result(Mark::Done, "Everything is already as it was", ""),
        (None, false) => look::result(Mark::Stopped, "Nothing was put back", ""),
    }
    let place = copy.project.as_deref().map(|p| format!(", in {}", look::place(p, paths.home())));
    let who = format!("{} ran it{}", agent(copy.host), place.unwrap_or_default());
    look::say(&beside(&format!("  {}", grey(&format!("Undid: {} · {who}", title(copy)))), ""));
    if done.removed > 0 && done.files + done.folders + done.references > 0 {
        look::detail(&format!("{}.", gone_again(done.removed)));
    }
    if in_case {
        look::detail(IN_CASE);
    }
    if done.git {
        look::detail("Git has its branch and its staged files as they were.");
    }
    for sentence in copy.missing.iter().chain(&done.left) {
        look::point(&plain(sentence));
    }
    if let Some(replaced) = &done.replaced {
        if person::is_here() {
            look::detail("What was there just now is kept too.");
        }
        look::next("Undo this undo", &format!("rv undo {}", short_id(replaced)));
    }
    // What was never kept is not back either.
    Ok(if whole { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}

/// `dist and the branch feature are back`, and how many files that is when
/// there is one folder. `None` when nothing changed.
fn back(done: &PutBack, copy: &Copy, whole: bool, home: &Path) -> Option<(String, Option<String>)> {
    if !done.did_something() {
        return None;
    }
    let came = done.files + done.folders + done.references;
    let parts = parts(copy, home);
    if came == 0 {
        return Some(match done.removed {
            0 => ("Git is back where it was".to_owned(), None),
            removed => (gone_again(removed), None),
        });
    }
    // Only some of it is back: its names would say too much.
    if !whole || parts.is_empty() {
        let counted = [
            (done.files, "file", "files"),
            (done.folders, "folder", "folders"),
            (done.references, "branch, tag or stash entry", "branches, tags or stash entries"),
        ];
        let counted = counted.iter().filter(|(number, ..)| *number > 0);
        let counted: Vec<String> = counted.map(|(n, one, many)| count(*n, one, many)).collect();
        let are = if came == 1 { "is" } else { "are" };
        return Some((format!("{} {are} back", look::and(&counted)), None));
    }
    // `the branch x` gets a capital, and the file `a.txt` keeps its name.
    let is_name = names_of_git(copy)
        .next()
        .is_some_and(|name| parts.first().is_some_and(|one| one.name == name));
    let capital = |text: String| if is_name { sentence(&text) } else { text };
    Some(match &*parts {
        [one] => (capital(format!("{} is back", one.name)), one.files.clone()),
        all => {
            let names = look::and(&few(all.iter().map(Part::whole).collect()));
            (capital(format!("{names} are back")), None)
        }
    })
}

fn gone_again(removed: usize) -> String {
    count(
        removed,
        "file that was not there is gone again",
        "files that were not there are gone again",
    )
}
