//! `rv held`: what boxes brought along and rv kept aside.

mod diff;

use std::path::Path;
use std::process::ExitCode;

use jiff::Timestamp;
use rv_box::home::{Stands, Waiting, waiting};
use rv_box::run;
use rv_core::{Paths, Result};
use rv_log::{Entry, Event, Log};
use rv_undo::Keeper;
use serde_json::json;

use super::boxed::THIS_COMPUTER;
use super::log;
use crate::look::{
    self, Key, List, Mark, Question, Row, Tone, agent, ago, beside, count, green, grey, pad, plain,
    red, short_id, typed,
};
use crate::person;
use diff::Line;

pub(super) const COMMAND: &str = "rv held";

/// The most of a file that this screen reads.
const LARGEST: u64 = 512 * 1024;

pub(super) fn show(json: bool, paths: &Paths) -> Result<ExitCode> {
    let all = waiting(&run::held(paths));
    if json {
        all.iter().for_each(|one| look::data(&log::escaped(&as_json(one))));
        return Ok(ExitCode::SUCCESS);
    }
    let right = if all.is_empty() { String::new() } else { count(all.len(), "file", "files") };
    look::header("held", &right);
    if all.is_empty() {
        look::result(Mark::Off, "Nothing is kept aside", "");
        look::detail(&format!(
            "When a box brings home a file that {THIS_COMPUTER} would run by itself, rv asks. \
             After a no it waits here."
        ));
        look::next("See what agents did", "rv log");
        return Ok(ExitCode::SUCCESS);
    }
    look::detail(&why(&all));
    look::blank();
    if person::is_here() {
        return open(all, paths);
    }
    for one in &all {
        look::say(&row(one, paths));
        look::say(&format!("    {}", grey(&look::place(&one.file, paths.home()))));
    }
    look::blank();
    look::detail("Only a person can let one in, in their own terminal.");
    look::next("Read them, and let one in", COMMAND);
    Ok(ExitCode::SUCCESS)
}

fn why(all: &[Waiting]) -> String {
    let (brought, them) = if all.len() == 1 {
        ("A box brought this home", "it")
    } else {
        ("Boxes brought these home", "them")
    };
    if all.iter().all(Waiting::can_come) {
        return format!("{brought}. {} would run {them} by itself, so rv kept {them} aside.", {
            look::sentence(THIS_COMPUTER)
        });
    }
    format!("{brought}, and rv kept {them} aside.")
}

pub(super) fn as_json(one: &Waiting) -> serde_json::Value {
    let stands = match one.stands() {
        Stands::Nothing => "nothing",
        Stands::Same => "the same",
        Stands::Other => "another",
        Stands::NoProject => "no project",
    };
    json!({
        "at": one.at,
        "host": one.host,
        "project": one.project.display().to_string(),
        "path": one.held.path.display().to_string(),
        "why": one.held.why,
        "can_come": one.can_come(),
        "in_project": stands,
        "file": one.file.display().to_string(),
    })
}

fn name(one: &Waiting) -> String {
    plain(&one.held.path.display().to_string())
}

/// `  ○ .husky/pre-commit   ~/shop · at every commit      Claude · 2h ago`
fn row(one: &Waiting, paths: &Paths) -> String {
    let when = one.held.runs.as_deref().unwrap_or(&one.held.why);
    let place = look::place(&one.project, paths.home());
    let left = format!(
        "  {} {}  {}",
        Mark::Off,
        pad(&name(one), 22),
        grey(&plain(&format!("{place} · {when}")))
    );
    let right = format!("{} · {}", agent(one.host), ago(one.at, Timestamp::now()));
    beside(&left, &grey(&right))
}

/// What to know about the one that is picked.
fn view(one: &Waiting, paths: &Paths) -> Vec<String> {
    let place = look::place(&one.project, paths.home());
    let warn = |text: String| look::bar_line(Tone::Amber, &text);
    let mut lines = Vec::new();
    match one.stands() {
        Stands::Nothing => {}
        Stands::Same => {
            lines.push(format!("  {}", grey(&format!("{place} has the same already."))))
        }
        Stands::Other => {
            lines.push(warn(format!("{place} has another {}. Enter compares them.", name(one))));
        }
        Stands::NoProject => lines.push(warn(format!("{place} isn't there any more."))),
    }
    if one.held.has_stand_in {
        lines.push(warn("It has a stand-in where a key would be.".to_owned()));
    }
    if !one.can_come() {
        let why = look::sentence(&plain(&one.held.why));
        let file = look::place(&one.file, paths.home());
        let text = format!("{why}, so rv can't let it in. It is in {file}.");
        lines.extend(look::wrapped(&text, 2).iter().map(|line| format!("  {}", grey(line))));
    }
    lines
}

const READ: Key = Key::Enter;
const LET_IN: Key = Key::Letter('l');
const DELETE: Key = Key::Letter('x');

/// The list stays open until the person leaves, or nothing is left.
fn open(mut all: Vec<Waiting>, paths: &Paths) -> Result<ExitCode> {
    let mut at = 0;
    while !all.is_empty() {
        let rows = all.iter().map(|one| {
            let foot =
                if one.can_come() { "" } else { "↑↓ move   ⏎ read it   x delete it   esc" };
            Row { foot: foot.to_owned(), ..Row::new(row(one, paths)) }
        });
        let foot = "↑↓ move   ⏎ read it   l let it in   x delete it   esc";
        let mut list = List::new(rows.collect(), foot);
        list.pick(at);
        let below = |at: usize| all.get(at).map(|one| view(one, paths)).unwrap_or_default();
        let (picked, mut key) = list.wait(&[READ, LET_IN, DELETE], &below);
        at = picked;
        if key == Key::Leave {
            list.leave();
            break;
        }
        list.clear();
        let Some(one) = all.get(at) else { break };
        if key == READ {
            key = look::apart(|| read(one, paths));
        }
        let is_gone = match key {
            LET_IN if one.can_come() => let_in(one, paths)?,
            DELETE => delete(one, paths)?,
            _ => false,
        };
        if is_gone {
            all = waiting(&run::held(paths));
        }
    }
    Ok(ExitCode::SUCCESS)
}

/// Whether it is in the project now.
fn let_in(one: &Waiting, paths: &Paths) -> Result<bool> {
    let place = look::place(&one.project, paths.home());
    let ask = format!("Let {} into {place}?", name(one));
    let note = match one.stands() {
        Stands::Other => "The one that is there goes. rv keeps a copy of it",
        _ => "",
    };
    let question = Question { note, ..Question::no(&ask) };
    if !person::agrees("let a file in that rv kept aside", &question)? {
        return Ok(false);
    }
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let _turn = run::turn(paths, "landing")?;
    let id = match one.let_in(&keeper, COMMAND) {
        Ok(id) => id,
        Err(why) => {
            look::result(Mark::Stopped, &look::plainly(&why, paths.home()), "");
            look::blank();
            return Ok(false);
        }
    };
    let entry = Entry {
        id: id.clone(),
        at: Timestamp::now(),
        host: Some(one.host),
        session: None,
        cwd: Some(one.project.clone()),
        in_box: None,
        event: Event::BroughtHome { files: 1, kept: Some(id.clone()), changed: Vec::new() },
    };
    let _ = Log::at(paths.log()).add(&entry);
    let back = format!("{} takes it back", typed(&format!("rv undo {}", short_id(&id))));
    look::success(&format!("{} is in {place}", name(one)), &back);
    look::blank();
    Ok(true)
}

/// Whether it is deleted now.
fn delete(one: &Waiting, paths: &Paths) -> Result<bool> {
    let ask = format!("Delete {}?", name(one));
    let question = Question { note: "It doesn't come back", ..Question::no(&ask) };
    if !person::agrees("delete a file that rv kept aside", &question)? {
        return Ok(false);
    }
    if let Err(why) = one.delete() {
        look::result(Mark::Stopped, &look::plainly(&why, paths.home()), "");
        look::blank();
        return Ok(false);
    }
    look::success(&format!("{} is deleted", name(one)), "");
    look::blank();
    Ok(true)
}

/// Shows what is in it, and beside it what is in the project. Gives the key
/// that ended it.
fn read(one: &Waiting, paths: &Paths) -> Key {
    let (says, rows) = contents(one);
    let head = look::place(&one.goes_to(), paths.home());
    look::say(&beside(&format!("  {}", look::bold(&plain(&head))), &grey(&says)));
    look::blank();
    let first = rows.iter().position(|(is_change, _)| *is_change).unwrap_or(0);
    let rows = rows.into_iter().map(|(_, text)| Row::new(format!("  {text}"))).collect();
    let (foot, keys): (_, &[Key]) = if one.can_come() {
        ("↑↓ move   l let it in   x delete it   esc back", &[LET_IN, DELETE])
    } else {
        ("↑↓ move   x delete it   esc back", &[DELETE])
    };
    let mut list = List::new(rows, foot);
    list.pick(first);
    list.wait(keys, &|_| Vec::new()).1
}

/// What there is to say about it, and its lines. Whether each is a change.
fn contents(one: &Waiting) -> (String, Vec<(bool, String)>) {
    let only = |says: &str, line: String| (says.to_owned(), vec![(false, line)]);
    let Ok(meta) = one.file.symlink_metadata() else {
        return only("", grey("It isn't there any more."));
    };
    if meta.is_symlink() {
        let to = std::fs::read_link(&one.file).unwrap_or_default();
        return only(
            "a link",
            format!("{} {}", grey("leads to"), plain(&to.display().to_string())),
        );
    }
    if meta.is_dir() {
        let names = names_in(&one.file);
        let rows = names.iter().map(|name| (false, name.clone())).collect();
        return (format!("a folder with {}", count(names.len(), "file", "files")), rows);
    }
    let Some(ours) = text(&one.file, meta.len()) else {
        let kilobytes = usize::try_from(meta.len().div_ceil(1024)).unwrap_or(usize::MAX);
        let size = format!("{} KB", count(kilobytes, "", "").trim());
        return only(&size, grey("rv can't show it here: it is large, or no text."));
    };
    let there = one.goes_to();
    let theirs = there.symlink_metadata().ok().filter(std::fs::Metadata::is_file);
    let Some(theirs) = theirs.and_then(|meta| text(&there, meta.len())) else {
        let lines = ours.lines().flat_map(|line| look::pieces(&letters(line), 4));
        let rows: Vec<_> = lines.map(|line| (false, line)).collect();
        return (format!("new · {}", count(ours.lines().count(), "line", "lines")), rows);
    };
    let (mut new, mut gone) = (0, 0);
    let mut rows = Vec::new();
    for line in diff::between(&theirs, &ours) {
        let (sign, text) = match line {
            Line::Both(text) => (' ', text),
            Line::New(text) => ('+', text),
            Line::Gone(text) => ('−', text),
        };
        new += usize::from(sign == '+');
        gone += usize::from(sign == '−');
        rows.extend(look::pieces(&letters(text), 6).into_iter().map(|piece| {
            let piece = format!("{sign} {piece}");
            match sign {
                '+' => (true, green(&piece)),
                '−' => (true, red(&piece)),
                _ => (false, piece),
            }
        }));
    }
    let says = if new + gone == 0 {
        "the same as yours".to_owned()
    } else {
        format!("next to yours · +{new} −{gone}")
    };
    (says, rows)
}

/// A line as it is, with its spaces, and nothing hidden in it.
fn letters(line: &str) -> String {
    // `plain` takes the spaces at the end away, and they mean nothing here.
    plain(&line.replace('\t', "    "))
}

fn text(file: &Path, size: u64) -> Option<String> {
    if size > LARGEST {
        return None;
    }
    let text = String::from_utf8(std::fs::read(file).ok()?).ok()?;
    (!text.contains('\0')).then_some(text)
}

/// The files in a folder, by name. A thousand are enough to see what it is.
fn names_in(folder: &Path) -> Vec<String> {
    let mut names = Vec::new();
    let mut folders = vec![folder.to_owned()];
    while let Some(next) = folders.pop().filter(|_| names.len() < 1_000) {
        for entry in next.read_dir().into_iter().flatten().flatten() {
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                folders.push(entry.path());
            } else if let Ok(name) = entry.path().strip_prefix(folder) {
                names.push(plain(&name.display().to_string()));
            }
        }
    }
    names.sort();
    names
}
