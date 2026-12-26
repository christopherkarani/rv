//! `rv undo`.

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::{Paths, Result};
use rv_log::{Entry, Event, Log, NotKept};
use rv_undo::{Changed, Copy, Keeper, KeptFile, KeptReference, Kind, PutBack, Since};
use serde_json::json;

use super::{boxed, log};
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

/// Puts one copy back. Without an id a person picks one from a list that
/// opens on the newest. For anybody else it is that of the newest command
/// from this folder. Typed again, it only says what is next: an agent that
/// tries twice would change files that nobody asked about.
pub(super) fn show(id: Option<&str>, list: bool, json: bool, paths: &Paths) -> Result<ExitCode> {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    if json {
        let copies = match id {
            Some(id) => vec![by_now(&keeper, keeper.find(id)?)],
            None => copies(&keeper)?,
        };
        for copy in copies.iter().filter(|copy| id.is_some() || copy.brings_back()) {
            look::data(&log::escaped(&as_json(copy, &keeper, paths)));
        }
        return Ok(ExitCode::SUCCESS);
    }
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
    let Some(copy) = waiting_here(&copies).next() else {
        return nothing_here(&copies, false, paths);
    };
    if let Some(lost) = Lost::newest(&copies, false, paths) {
        return Ok(lost.is_newer_than(copy, paths));
    }
    if was_undone_since(copy, &copies) {
        return Ok(next_would_be(&keeper, copy, paths));
    }
    put_back(&keeper, copy, paths)
}

/// Whether the last thing that happened here is an undo, and not a command.
fn was_undone_since(copy: &Copy, copies: &[Copy]) -> bool {
    let mut here = copies.iter().filter(|other| is_from_here(other));
    here.any(|other| other.put_back.is_some_and(|at| at > copy.at))
}

/// Nothing changes. What an undo of the next one would do, and its id.
fn next_would_be(keeper: &Keeper, copy: &Copy, paths: &Paths) -> ExitCode {
    look::result(Mark::Off, "Nothing was undone this time", "");
    let ran = ago(copy.at, Timestamp::now());
    let next = format!("The last undo is done already. Next would be: {}, {ran}", title(copy));
    look::detail(&next);
    view(copy, &keeper.changed_since(copy), false, paths).iter().for_each(|line| look::say(line));
    look::next("Undo that too", &format!("rv undo {}", short_id(&copy.id)));
    ExitCode::FAILURE
}

/// One copy for a script. Nothing changes.
fn as_json(copy: &Copy, keeper: &Keeper, paths: &Paths) -> serde_json::Value {
    let path = |path: &Path| path.display().to_string();
    let changed = || keeper.changed_since(copy).later.iter().map(|one| path(&one.path)).collect();
    // What was put back already has nothing left to warn about.
    let changed: Vec<String> = if copy.put_back.is_some() { Vec::new() } else { changed() };
    json!({
        "id": copy.id,
        "at": copy.at,
        "host": copy.host,
        "command": copy.command,
        "project": copy.project.as_deref().map(path),
        "holds": holds(copy, paths.home()),
        "files": files(copy),
        "new_files": copy.new_files(),
        "changed_since": changed,
        "missing": copy.missing,
        "undoes": copy.undoes,
        "put_back": copy.put_back,
    })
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

/// The newest thing, when it is an undo that still stands.
fn last_undo<'a>(mut copies: impl Iterator<Item = &'a Copy>) -> Option<&'a Copy> {
    copies.next().filter(|copy| copy.undoes.is_some() && copy.put_back.is_none())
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
    } else if let Some(last) = last_undo(copies.iter().filter(|copy| all || is_from_here(copy))) {
        look::detail("Every command that rv kept a copy for is undone.");
        look::next("Undo the last undo", &format!("rv undo {}", short_id(&last.id)));
    } else if let Some(other) = waiting(copies).next() {
        let from = other.project.as_deref().map(|p| look::place(p, paths.home()));
        let from = from.map(|from| format!(" from {from}")).unwrap_or_default();
        let ran = ago(other.at, Timestamp::now());
        look::detail(&format!("The newest copy is{from}: {}, {ran}", title(other)));
        look::next("Put that back", &format!("rv undo {}", short_id(&other.id)));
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
    // Looking at the disk for each moment once is enough: the arrows are quick.
    let seen: RefCell<HashMap<usize, Vec<String>>> = RefCell::default();
    let view = |at: usize| {
        let Some(copy) = offered.get(at) else { return Vec::new() };
        let mut seen = seen.borrow_mut();
        let lines = || view(copy, &keeper.changed_since(copy), all, paths);
        seen.entry(at).or_insert_with(lines).clone()
    };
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
    let ahead = format!("{when} {}", pad(who(copy), 8));
    let id = if has_id { format!("{}  ", short_id(&copy.id)) } else { String::new() };
    let title = title(copy);
    let left = format!("  {} {} {title}", mark(copy), grey(&format!("{id}{ahead}")));
    beside(&left, &grey(&how_much(copy)))
}

/// What would come back, and what would go.
fn view(copy: &Copy, since: &Since, all: bool, paths: &Paths) -> Vec<String> {
    let mut lines = Vec::new();
    let names = parts(copy, paths.home());
    let from = copy.project.as_deref().filter(|_| all);
    let from = from.map(|p| format!(", in {}", look::place(p, paths.home()))).unwrap_or_default();
    let is_gain = files(copy) > 0 || !copy.git.is_empty() || names_of_git(copy).next().is_some();
    if let Some(what) = takes(copy, paths.home()).filter(|_| !is_gain) {
        // `Takes away src/legacy again, 12 files`
        lines.push(format!("  {} {what}{}", grey("Takes away"), grey(&from)));
        lines.extend(newer(copy, &since.later, paths.home()).map(warning));
        return lines;
    }
    lines.push(format!("  {}", grey(&format!("Brings back{from}"))));
    if !names.is_empty() {
        let names: Vec<String> = few(names.into_iter().map(|part| part.name).collect());
        lines.push(beside(&format!("    {}", names.join(" · ")), ""));
    }
    let files = files(copy);
    let mut changes = Vec::new();
    if files > 0 {
        let come = match (files, is_all_there(copy)) {
            (1, true) => "file goes back to how it was",
            (_, true) => "files go back to how they were",
            (1, false) => "file comes back",
            (_, false) => "files come back",
        };
        changes.push(green(&format!("+ {} {come}", count(files, "", ""))));
    }
    let named = names_of_git(copy).count();
    if files == 0 && named > 0 {
        changes.push(green("+ its commits come back"));
    }
    match copy.new_files() {
        0 => {}
        1 => changes.push(red("− 1 new file goes")),
        new => changes.push(red(&format!("− {} new files go", count(new, "", "")))),
    }
    if changes.is_empty() && !copy.git.is_empty() {
        changes.push(green("+ the commit and the staged files as they were"));
    }
    if copy.new_files() == 0 && since.later.is_empty() {
        // Whether the command or a person wrote it, nobody can tell this soon.
        let is_safe = since.in_doubt.is_empty();
        let rest = if is_safe { "nothing else changes" } else { "what is there now is kept too" };
        changes.push(grey(rest));
    }
    lines.push(format!("    {}", changes.join("   ")));
    lines.extend(newer(copy, &since.later, paths.home()).map(warning));
    if !copy.missing.is_empty() {
        lines.push(beside(&format!("    {}", grey(&plain(&copy.missing.join(" ")))), ""));
    }
    lines
}

/// `14 files come back to dist/old`: what putting a copy back does.
pub(super) fn comes_back(copy: &Copy, home: &Path) -> String {
    let much = how_much(copy);
    if is_of_box(copy) {
        let goes = if much.starts_with("1 ") { "goes" } else { "go" };
        return format!("{much} {goes} back to before the box");
    }
    let come = |files: &str| if files.starts_with("1 ") { "comes" } else { "come" };
    let new = match copy.new_files() {
        0 => String::new(),
        1 => "1 new file goes".to_owned(),
        new => format!("{} new files go", count(new, "", "")),
    };
    let comes = match &*parts(copy, home) {
        [] if !new.is_empty() => return new,
        [] => "Git goes back to where it was".to_owned(),
        [Part { name, files: Some(files) }] => format!("{files} {} back to {name}", come(files)),
        [Part { name, files: None }] => format!("{name} comes back"),
        many => {
            let all = few(many.iter().map(Part::whole).collect());
            format!("{} come back", look::and(&all))
        }
    };
    if new.is_empty() { comes } else { format!("{comes}, and {new}") }
}

/// `a.txt was changed after Claude's command. That goes too, and rv keeps it.`
/// Who did it, nobody can tell from the file.
fn newer(copy: &Copy, changed: &[Changed], home: &Path) -> Option<String> {
    Some(format!("{} That goes too, and rv keeps it.", was_changed(copy, changed, home)?))
}

fn was_changed(copy: &Copy, changed: &[Changed], home: &Path) -> Option<String> {
    changed_after(copy, changed, home).map(|(says, what)| format!("{says} {what}."))
}

/// `a.txt was changed after` and `Claude's command`.
pub(super) fn changed_after(
    copy: &Copy,
    changed: &[Changed],
    home: &Path,
) -> Option<(String, String)> {
    if changed.is_empty() {
        return None;
    }
    let names = few(changed.iter().map(|one| name_of(&one.path, copy, home)).collect());
    let were = if changed.len() == 1 { "was" } else { "were" };
    let what = match copy.undoes {
        Some(_) => "the undo".to_owned(),
        None if is_of_box(copy) => "the box ended".to_owned(),
        None if is_yours(copy) => "your command".to_owned(),
        None => format!("{}'s command", agent(copy.host)),
    };
    Some((format!("{} {were} changed after", look::and(&names)), what))
}

fn warning(text: String) -> String {
    look::bar_line(Tone::Amber, &text)
}

/// `src/legacy again, 12 files`: what is there now and would not be.
pub(super) fn takes(copy: &Copy, home: &Path) -> Option<String> {
    let names = few(new_names(copy, home));
    if names.is_empty() {
        return None;
    }
    let again = if copy.undoes.is_some() { " again" } else { "" };
    let many = copy.new_files();
    let files = if many > names.len() {
        format!(", {}", count(many, "file", "files"))
    } else {
        String::new()
    };
    Some(format!("{}{again}{files}", look::and(&names)))
}

/// The outermost files and folders that were not there.
fn new_names(copy: &Copy, home: &Path) -> Vec<String> {
    let new = || copy.files.iter().filter(|f| f.kind == Kind::Nothing && f.of_git.is_none());
    let outer = new().filter(|file| {
        let is_above = |o: &KeptFile| o.was_at != file.was_at && file.was_at.starts_with(&o.was_at);
        !new().any(is_above)
    });
    outer.map(|file| name_of(&file.was_at, copy, home)).collect()
}

/// A path as it is in the project, or from the home folder.
fn name_of(path: &Path, copy: &Copy, home: &Path) -> String {
    let inside = copy.project.as_deref().and_then(|project| path.strip_prefix(project).ok());
    match inside.filter(|inside| !inside.as_os_str().is_empty()) {
        Some(inside) => plain(&inside.display().to_string()),
        None => look::place(path, home),
    }
}

/// Whether it holds what a box brought home.
pub(super) fn is_of_box(copy: &Copy) -> bool {
    copy.command == boxed::command(copy.host)
}

/// `12 files`, `a branch`: what fits at the end of a row.
pub(super) fn how_much(copy: &Copy) -> String {
    // The new files of a box came home with the others, and are counted there
    // too.
    let new = if is_of_box(copy) || copy.undoes.is_some() { copy.new_files() } else { 0 };
    let files = files(copy) + new;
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
    let files: u64 = own.map(KeptFile::in_it).sum();
    usize::try_from(files).unwrap_or(usize::MAX)
}

/// Whether the command only wrote to files, and none of them is gone.
fn is_all_there(copy: &Copy) -> bool {
    let mut own = copy.files.iter().filter(|f| f.of_git.is_none() && f.kind != Kind::Nothing);
    own.all(|file| file.kind == Kind::File && file.was_at.is_file())
}

pub(super) const fn mark(copy: &Copy) -> Mark {
    match copy.put_back {
        Some(_) => Mark::Done,
        None if copy.missing.is_empty() => Mark::Kept,
        None => Mark::Partly,
    }
}

/// A held file is let in by a person, also when an agent's box brought it.
pub(super) fn is_yours(copy: &Copy) -> bool {
    copy.command == super::held::COMMAND
}

fn who(copy: &Copy) -> &'static str {
    if is_yours(copy) { "You" } else { agent(copy.host) }
}

/// The command, on one line.
fn title(copy: &Copy) -> String {
    let command = plain(&copy.command);
    if copy.undoes.is_some() { format!("the undo of {command}") } else { command }
}

/// What is in a copy: `dist (3 files), notes.txt and the branch feature`.
pub(super) fn holds(copy: &Copy, home: &Path) -> String {
    let parts = parts(copy, home);
    let new = copy.new_files();
    let new = (new > 0).then(|| count(new, "new file", "new files"));
    if !parts.is_empty() {
        let mut all = few(parts.iter().map(Part::whole).collect());
        all.extend(new.filter(|_| is_of_box(copy)));
        return look::and(&all);
    }
    if let Some(new) = new {
        return new;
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
        let name = name_of(&file.was_at, copy, home);
        if file.kind != Kind::Folder {
            return Part { name, files: None };
        }
        let held = there.iter().filter(|other| other.was_at == file.was_at || is_in(other, file));
        let files: u64 = held.map(|file| file.in_it()).sum();
        let files = usize::try_from(files).unwrap_or(usize::MAX);
        Part { name, files: Some(count(files, "file", "files")) }
    });
    shown.chain(names_of_git(copy).map(|name| Part { name, files: None })).collect()
}

/// The names of the things in a copy, without how many files each has.
pub(super) fn names(copy: &Copy, home: &Path) -> Vec<String> {
    parts(copy, home).into_iter().map(|part| part.name).collect()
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
    let changed = was_changed(copy, &keeper.changed_since(copy).later, paths.home());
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
    let who = format!("{} ran it{}", who(copy), place.unwrap_or_default());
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
        if let Some(changed) = changed {
            look::detail(&format!("{changed} rv kept that too."));
        } else if person::is_here() {
            look::detail("What was there just now is kept too.");
        }
        look::next("Undo this undo", &format!("rv undo {}", short_id(replaced)));
    }
    // What was never kept is not back either.
    Ok(if whole { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}

/// `dist and the branch feature are back`, and how many files that is when
/// there is one folder. `None` when nothing changed.
pub(super) fn back(
    done: &PutBack,
    copy: &Copy,
    whole: bool,
    home: &Path,
) -> Option<(String, Option<String>)> {
    if !done.did_something() {
        return None;
    }
    let came = done.files + done.folders + done.references;
    let parts = parts(copy, home);
    if came == 0 {
        return Some(match done.removed {
            0 => ("Git is back where it was".to_owned(), None),
            removed => match &*new_names(copy, home) {
                [one] => {
                    let files = (removed > 1).then(|| count(removed, "file", "files"));
                    (format!("{one} is gone again"), files)
                }
                _ => (gone_again(removed), None),
            },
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
