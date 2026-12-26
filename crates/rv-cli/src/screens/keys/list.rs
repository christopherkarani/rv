//! `rv keys`: the list. It stays open until the person leaves it.

use std::process::ExitCode;

use rv_core::Result;
use rv_keys::index::{self, Kept};

use super::env::{self, InFile};
use super::uses::{self, Used};
use super::{Called, Desk, add, copy, folders, held_in, page, places, remove, swap};
use crate::look::{self, Key as Press, List, Mark, Row, Tone, grey, pad, paint};
use crate::person;

/// A line of the list.
enum Item {
    /// It works here.
    Here(Kept, Used),
    /// It stands in a file of this folder, and rv has none by its name here.
    File(InFile),
    /// It works in other projects.
    Elsewhere(Kept, Used),
}

/// Shows the list, or first the page of one key.
pub(super) fn show(desk: &Desk<'_>, mut open: Option<Kept>) -> Result<ExitCode> {
    if !person::is_here() {
        match open {
            Some(kept) => {
                let used = uses::of(std::slice::from_ref(&kept), desk.paths).pop();
                page::print(desk, &kept, &used.unwrap_or_default(), false);
            }
            None => print(desk)?,
        }
        return Ok(ExitCode::SUCCESS);
    }
    let desk =
        &Desk { here: desk.here.clone(), project: desk.project.clone(), stays: true, ..*desk };
    loop {
        if let Some(kept) = open.take() {
            let used = uses::of(&desk.keys()?, desk.paths);
            let at = desk.keys()?.iter().position(|one| one.key == kept.key);
            let used = at.and_then(|at| used.get(at).cloned()).unwrap_or_default();
            if let Press::Letter(letter) = page::open(desk, &kept, &used) {
                act(desk, &kept, letter)?;
                look::blank();
            }
        }
        let items = items(desk)?;
        if items.is_empty() {
            nothing(desk);
            return Ok(ExitCode::SUCCESS);
        }
        header(desk, &items);
        let mut list = List::new(rows(desk, &items, true), FOOT);
        let below = |at| items.get(at).map(|item| below(desk, item)).unwrap_or_default();
        let keys = [Press::Enter, Press::Letter('a'), Press::Letter('s'), Press::Letter('x')];
        let (at, press) = loop {
            let (at, press) = list.wait(&keys, &below);
            match (items.get(at), press) {
                // The page comes and goes, and the list is as it was.
                (Some(Item::Here(kept, used)), Press::Enter) => {
                    match page::open(desk, kept, used) {
                        Press::Leave => {}
                        press => break (at, press),
                    }
                }
                // There is nothing to swap or remove yet.
                (Some(Item::File(_)), Press::Letter('s' | 'x')) => {}
                _ => break (at, press),
            }
        };
        if press == Press::Leave {
            list.leave();
            look::next("Start an agent with them", "rv claude");
            return Ok(ExitCode::SUCCESS);
        }
        list.clear();
        match (items.get(at), press) {
            (_, Press::Letter('a')) => add::add(desk, None, None)?,
            (Some(Item::File(one)), _) => env::add(desk, &one.path, Some(&one.name))?,
            (Some(Item::Elsewhere(kept, _)), Press::Enter) => {
                add::add(desk, Some(&kept.key.name), None)?;
            }
            (Some(Item::Here(kept, _) | Item::Elsewhere(kept, _)), Press::Letter(letter)) => {
                act(desk, kept, letter)?;
            }
            _ => {}
        }
        look::blank();
    }
}

const FOOT: &str = "↑↓ move   ⏎ open   a add   s swap   x remove   esc";

fn act(desk: &Desk<'_>, kept: &Kept, letter: char) -> Result<()> {
    match letter {
        's' => swap::swap(desk, kept),
        'c' => copy::copy(desk, kept),
        'x' => remove::remove(desk, kept),
        _ => Ok(()),
    }
}

/// For a program: once, and without how the keys end.
fn print(desk: &Desk<'_>) -> Result<()> {
    let items = items(desk)?;
    if items.is_empty() {
        nothing(desk);
        return Ok(());
    }
    header(desk, &items);
    for row in rows(desk, &items, false) {
        if !row.top.is_empty() {
            look::detail(&row.top);
        }
        look::say(&row.text);
    }
    look::next("Use them", "rv run <program>");
    Ok(())
}

fn nothing(desk: &Desk<'_>) {
    look::header("keys", "");
    look::result(Mark::Off, "No keys yet", "");
    look::detail("An agent can use a key that rv keeps, and never sees it.");
    // Also where the list ends because the last one was removed.
    Desk { stays: false, here: desk.here.clone(), project: desk.project.clone(), ..*desk }
        .next("Add one", "rv keys add");
}

fn header(desk: &Desk<'_>, items: &[Item]) {
    let kept = items.iter().filter(|item| !matches!(item, Item::File(_))).count();
    let turned = |item: &Item| matches!(item, Item::Here(_, used) if used.is_turned_away());
    let tone = match kept {
        0 => Tone::Bold,
        _ if items.iter().any(turned) => Tone::Amber,
        _ => Tone::Green,
    };
    let right = match kept {
        0 => "none in rv yet".to_owned(),
        kept => format!("{} · {}", look::count(kept, "key", "keys"), held_in(desk.paths)),
    };
    look::Header::new("keys", &right).tone(tone).print();
}

fn items(desk: &Desk<'_>) -> Result<Vec<Item>> {
    let all = desk.keys()?;
    let used = uses::of(&all, desk.paths);
    let serving = index::serving(all.clone(), &desk.here);
    let is_here = |kept: &Kept| serving.iter().any(|one| one.key == kept.key);
    let (here, elsewhere): (Vec<_>, Vec<_>) =
        all.into_iter().zip(used).partition(|(kept, _)| is_here(kept));
    let files = env::in_folder(&desk.here).into_iter();
    let files = files.filter(|one| !here.iter().any(|(kept, _)| kept.key.name == one.name));
    let mut items: Vec<Item> = Vec::new();
    let files: Vec<Item> = files.map(Item::File).collect();
    items.extend(here.into_iter().map(|(kept, used)| Item::Here(kept, used)));
    items.extend(files);
    items.extend(elsewhere.into_iter().map(|(kept, used)| Item::Elsewhere(kept, used)));
    Ok(items)
}

/// `  ● Stripe    STRIPE_SECRET_KEY    mnop      claude · 2m ago`
fn rows(desk: &Desk<'_>, items: &[Item], is_theirs: bool) -> Vec<Row> {
    const WIDEST: usize = 24;
    let named: Vec<(String, &str)> = items
        .iter()
        .map(|item| match item {
            Item::Here(kept, _) | Item::Elsewhere(kept, _) => {
                (Called::of(&kept.key).name, kept.key.name.as_str())
            }
            Item::File(one) => (one.called(), one.name.as_str()),
        })
        .collect();
    let widest = |all: &mut dyn Iterator<Item = usize>, least: usize| {
        all.max().unwrap_or(0).clamp(least, WIDEST) + 2
    };
    let first = widest(&mut named.iter().map(|(name, _)| look::width(name)), 8);
    let second = widest(&mut named.iter().map(|(_, variable)| look::width(variable)), 18);
    let mut before = None;
    let rows = items.iter().zip(&named).map(|(item, (name, variable))| {
        let (group, mark, end, last) = match item {
            Item::Here(kept, used) => {
                let mark = if used.is_turned_away() { Mark::Partly } else { Mark::On };
                (format!("In {}", desk.place()), mark, kept.looks.ending.clone(), last_call(used))
            }
            Item::File(one) => {
                let group = format!("In {}, not in rv yet", one.file());
                (group, Mark::Off, one.ending(), grey(&format!("line {}", one.line)))
            }
            Item::Elsewhere(kept, used) => {
                ("Other projects".to_owned(), Mark::Off, kept.looks.ending.clone(), last_call(used))
            }
        };
        let end = end.filter(|_| is_theirs).map(|end| look::plain(&end)).unwrap_or_default();
        let end = if is_theirs { pad(&end, 10) } else { String::new() };
        let mut text = format!("  {mark} {}{}", pad(name, first), grey(&pad(variable, second)));
        text = format!("{text}{}{last}", grey(&end));
        let mut top = if before.as_ref() == Some(&group) { String::new() } else { group.clone() };
        if before.is_none() {
            let ends = if is_theirs { pad("ends in", 10) } else { String::new() };
            top = format!("{}{ends}last call", pad(&top, first + second + 2));
        }
        before = Some(group);
        let foot = match item {
            Item::Here(..) => "",
            Item::File(_) => "↑↓ move   ⏎ move it into rv   a add   esc",
            Item::Elsewhere(..) => "↑↓ move   ⏎ use it here too   a add   s swap   x remove   esc",
        };
        Row { top, foot: foot.to_owned(), ..Row::new(text) }
    });
    rows.collect()
}

fn last_call(used: &Used) -> String {
    let Some((host, at)) = used.last else { return grey("not used yet") };
    if used.is_turned_away() {
        let ago = look::ago(at, jiff::Timestamp::now());
        return format!("{} {}", paint(Tone::Amber, "turned away"), grey(&format!("· {ago}")));
    }
    grey(&page::who_and_when(host, at))
}

/// More about the row that the person is on.
fn below(desk: &Desk<'_>, item: &Item) -> Vec<String> {
    let line = match item {
        Item::Here(kept, used) if used.is_turned_away() => {
            let called = Called::of(&kept.key).name;
            let why = format!("{called} answered 401: the key is too old, or was deleted.");
            format!("{}  {}", paint(Tone::Amber, &why), grey("s swaps it"))
        }
        Item::Here(kept, _) => {
            let mut more = vec![folders(kept, desk.paths)];
            more.extend(desk.servers(kept));
            format!("{}  {}", places(&kept.key.sites), grey(&format!("·  {}", more.join("  ·  "))))
        }
        Item::File(_) => grey("In plain text in this folder. ⏎ moves it into rv"),
        Item::Elsewhere(kept, _) => {
            grey(&format!("Works in {}. ⏎ to use it here too", folders(kept, desk.paths)))
        }
    };
    vec![format!("  {line}")]
}
