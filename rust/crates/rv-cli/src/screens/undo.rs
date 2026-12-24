//! `rv undo`.

use std::io::IsTerminal as _;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use jiff::{SignedDuration, Timestamp};
use rv_core::{Error, Paths, Result};
use rv_undo::{Copy, Keeper, KeptFile, KeptReference, Kind, PutBack};

use crate::look::{self, Item, Mark, agent, ago, count, plain, sentence, short_id};

/// How many copies a list shows. An older one still comes back by its id,
/// which `rv log` shows.
const MOST_LISTED: usize = 30;

/// How long `rv undo` alone also undoes an undo.
const JUST_MADE: SignedDuration = SignedDuration::from_mins(10);

/// Lists what can be put back, or puts one copy back. Without an id, that of
/// the newest command from this folder; typed again, that of the one before.
/// When there is none left, an undo that just replaced something is undone.
pub(super) fn show(id: Option<&str>, list: bool, paths: &Paths) -> Result<ExitCode> {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    if let Some(id) = id {
        let copy = keeper.find(id)?;
        look::header("undo");
        return if list { print(&[&copy], paths) } else { put_back(&keeper, &copy, paths) };
    }
    let copies = keeper.list()?;
    look::header("undo");
    if list {
        return choose(&keeper, &copies, paths);
    }
    match newest_here(&copies).or_else(|| last_undo(&copies)) {
        Some(copy) => put_back(&keeper, copy, paths),
        None => nothing_here(&copies, paths),
    }
}

/// The newest command from this folder that was not undone yet.
pub(super) fn newest_here(copies: &[Copy]) -> Option<&Copy> {
    let here = here();
    waiting(copies).find(|copy| is_from(copy, here.as_deref()))
}

/// The commands that took something away that is still in a copy.
fn waiting(copies: &[Copy]) -> impl Iterator<Item = &Copy> {
    copies.iter().filter(|c| c.undoes.is_none() && c.put_back.is_none() && c.brings_back())
}

/// The undo that was just made here, when undoing it only brings something
/// back. One that would delete what just came back needs its id.
fn last_undo(copies: &[Copy]) -> Option<&Copy> {
    let last = copies.first().filter(|copy| copy.undoes.is_some() && copy.put_back.is_none())?;
    let only_brings = last.brings_back() && last.files.iter().all(|f| f.kind != Kind::Nothing);
    let is_fresh = Timestamp::now().duration_since(last.at) < JUST_MADE;
    (only_brings && is_fresh && is_from(last, here().as_deref())).then_some(last)
}

/// The folder this runs in. It may be what was deleted; the shell still knows
/// its name.
fn here() -> Option<PathBuf> {
    std::env::current_dir().ok().or_else(|| std::env::var_os("PWD").map(PathBuf::from))
}

fn is_from(copy: &Copy, here: Option<&Path>) -> bool {
    match (here, copy.project.as_deref()) {
        (Some(here), Some(project)) => here.starts_with(project) || project.starts_with(here),
        _ => false,
    }
}

fn nothing_here(copies: &[Copy], paths: &Paths) -> Result<ExitCode> {
    look::result(Mark::Off, "Nothing to undo here");
    if let Some(other) = waiting(copies).next() {
        let from = other.project.as_deref().map(|p| look::place(p, paths.home()));
        let from = from.map(|from| format!(" from {from}")).unwrap_or_default();
        let ran = ago(other.at, Timestamp::now());
        look::detail(&format!("The newest copy is{from}: {}, {ran}", title(other)));
        look::next("Put that back:", &format!("rv undo {}", short_id(&other.id)));
    } else if let Some(last) = copies.first().filter(|c| c.undoes.is_some()) {
        look::detail("Every command that rv kept a copy for is undone.");
        look::next("Undo the last undo:", &format!("rv undo {}", short_id(&last.id)));
    } else {
        look::detail("rv keeps a copy when a command of an agent deletes or overwrites something.");
        look::next("What agents did:", "rv log");
    }
    Ok(ExitCode::SUCCESS)
}

/// Lets a person pick one. Without a terminal, a plain list.
fn choose(keeper: &Keeper, copies: &[Copy], paths: &Paths) -> Result<ExitCode> {
    let offered: Vec<&Copy> = copies.iter().filter(|copy| copy.brings_back()).collect();
    if offered.is_empty() {
        return nothing_here(copies, paths);
    }
    let offered = offered.get(..MOST_LISTED).unwrap_or(&offered);
    if !(std::io::stdin().is_terminal()
        && std::io::stdout().is_terminal()
        && std::io::stderr().is_terminal())
    {
        print(offered, paths)?;
        match waiting(copies).next() {
            Some(newest) => {
                look::next("Put one back:", &format!("rv undo {}", short_id(&newest.id)));
            }
            None => look::next("What agents did:", "rv log"),
        }
        return Ok(ExitCode::SUCCESS);
    }
    let now = Timestamp::now();
    let mut select = cliclack::select("Which one should come back?").max_rows(10);
    for (at, copy) in offered.iter().enumerate() {
        let hint = [ago(copy.at, now), agent(copy.host).to_owned(), under(copy, paths, now)];
        select = select.item(at, look::fit(&title(copy), 30), hint.join(" · "));
    }
    match select.interact() {
        Ok(at) => offered.get(at).map_or(Ok(ExitCode::SUCCESS), |c| put_back(keeper, c, paths)),
        // Esc. Nothing changed, and the list says so.
        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => Ok(ExitCode::SUCCESS),
        Err(e) => Err(Error::NotHere(format!("This terminal can't show a list: {e}."))),
    }
}

fn print(copies: &[&Copy], paths: &Paths) -> Result<ExitCode> {
    let now = Timestamp::now();
    let item = |copy: &&Copy| Item {
        mark: mark(copy),
        id: short_id(&copy.id).to_owned(),
        when: ago(copy.at, now),
        who: agent(copy.host),
        text: title(copy),
        under: Some(under(copy, paths, now)),
        quiet: copy.put_back.is_some(),
    };
    look::list(&copies.iter().map(item).collect::<Vec<_>>());
    Ok(ExitCode::SUCCESS)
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
    if copy.undoes.is_some() { format!("rv undo of: {command}") } else { command }
}

fn under(copy: &Copy, paths: &Paths, now: Timestamp) -> String {
    let holds = holds(copy, paths.home());
    match copy.put_back {
        Some(at) => format!("{holds} · put back {}", ago(at, now)),
        None if copy.missing.is_empty() => holds,
        None => format!("{holds} · not everything"),
    }
}

/// What is in a copy: `dist (3 files), notes.txt and the branch feature`.
pub(super) fn holds(copy: &Copy, home: &Path) -> String {
    let parts = parts(copy, home);
    if !parts.is_empty() {
        return shortened(parts);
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

/// Each thing in a copy by its name.
fn parts(copy: &Copy, home: &Path) -> Vec<String> {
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
            return name;
        }
        let held = there.iter().filter(|other| other.was_at == file.was_at || is_in(other, file));
        let files: u64 = held.map(|f| f.entries.saturating_sub(f.folders)).sum();
        let files = usize::try_from(files).unwrap_or(usize::MAX);
        format!("{name} ({})", count(files, "file", "files"))
    });
    shown.chain(names(copy)).collect()
}

/// The branches, tags and stash entries in a copy.
fn names(copy: &Copy) -> impl Iterator<Item = String> {
    copy.references.iter().filter(|r| r.commit.is_some()).map(reference)
}

fn shortened(mut parts: Vec<String>) -> String {
    const MOST: usize = 3;
    if parts.len() > MOST {
        let more = parts.split_off(MOST - 1).len();
        parts.push(count(more, "more", "more"));
    }
    look::and(&parts)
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
    look::point(&look::fit(&title(copy), 2));
    let place = copy.project.as_deref().map(|p| format!(", in {}", look::place(p, paths.home())));
    let ran = ago(copy.at, Timestamp::now());
    look::detail(&format!("{}, {ran}{}", agent(copy.host), place.unwrap_or_default()));
    anstream::println!();

    let done = keeper.put_back(&copy.id)?;
    let whole = done.left.is_empty() && copy.missing.is_empty();
    let back = back(&done, copy, whole, paths.home());
    match (&back, whole) {
        (Some(back), true) => look::done(back),
        (Some(back), false) => look::result(Mark::Partly, &format!("{back}, but not everything")),
        (None, true) => look::done("Everything is already as it was"),
        (None, false) => look::stopped("Nothing was put back"),
    }
    if done.removed > 0 && done.files + done.folders + done.references > 0 {
        look::detail(&format!("{}.", gone_again(done.removed)));
    }
    if done.git {
        look::detail("Git has its branch and its staged files as they were.");
    }
    for sentence in copy.missing.iter().chain(&done.left) {
        look::point(&plain(sentence));
    }
    if let Some(replaced) = &done.replaced {
        look::next("Undo this undo:", &format!("rv undo {}", short_id(replaced)));
    }
    // What was never kept is not back either.
    Ok(if whole { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}

/// `dist (3 files) and the branch feature are back`. `None` when nothing
/// changed.
fn back(done: &PutBack, copy: &Copy, whole: bool, home: &Path) -> Option<String> {
    if !done.did_something() {
        return None;
    }
    let mut parts = parts(copy, home);
    let several = if whole && !parts.is_empty() && done.files + done.folders + done.references > 0 {
        parts.len() > 1
    } else {
        // Only some of it is back, so its names would say too much.
        parts.clear();
        for (number, one, many) in [
            (done.files, "file", "files"),
            (done.folders, "folder", "folders"),
            (done.references, "branch, tag or stash entry", "branches, tags or stash entries"),
        ] {
            if number > 0 {
                parts.push(count(number, one, many));
            }
        }
        done.files + done.folders + done.references > 1
    };
    // `the branch x` gets a capital, and the file `a.txt` keeps its name.
    let is_name = names(copy).next().is_some_and(|name| parts.first() == Some(&name));
    Some(if !parts.is_empty() {
        let parts = shortened(parts);
        let parts = if is_name { sentence(&parts) } else { parts };
        format!("{parts} {} back", if several { "are" } else { "is" })
    } else if done.removed > 0 {
        gone_again(done.removed)
    } else {
        "Git is back where it was".to_owned()
    })
}

fn gone_again(removed: usize) -> String {
    count(
        removed,
        "file that was not there is gone again",
        "files that were not there are gone again",
    )
}
