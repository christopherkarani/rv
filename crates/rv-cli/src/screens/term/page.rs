//! An agent's page: its steps in order, and beside them what changed so far
//! or, on a step, what there is to know about that one.

use std::collections::HashMap;

use super::draw::{lines_of, side_by_side, wrap};
use super::state::{Act, Bound, Deed, Term};
use super::world::{Did, Run, Step};
use super::{SMALL, SUMMARY, details};
use crate::look::{Line, Mark, clock, count, cut, pad};

pub(super) fn draw(term: &Term, key: &str, out: &mut Vec<Line>) -> Vec<Bound> {
    let Some(run) = term.world.run(key) else { return Vec::new() };
    let (columns, rows) = (term.columns, term.rows);
    let (w, is_wide, is_small) = (columns.saturating_sub(2), term.is_wide(), columns < SMALL);
    let shown = run.shown(term.world.now);
    let picked = term.step.as_ref().and_then(|id| shown.iter().position(|step| step.id == *id));
    let step = picked.and_then(|at| shown.get(at).copied());
    out.extend([Line::new(), says(term, run), Line::new()]);

    let side = match step {
        _ if !is_wide => Vec::new(),
        Some(step) => details::beside(term, run, step, SUMMARY, true),
        None => summary(term, run, SUMMARY),
    };
    if !is_wide {
        facts(term, run, w, out);
    }
    let lw = if is_wide { w.saturating_sub(SUMMARY + 3) } else { w };
    let room = rows.saturating_sub(out.len() + 2);
    // Each line, and the step it is of.
    let mut lines: Vec<(Option<usize>, Line)> = Vec::new();
    let hidden = run.steps.len() - shown.len();
    if hidden > 0 {
        let says = format!("{} ran, reading and testing", count(hidden, "command", "commands"));
        lines.push((None, Line::new().plain(&" ".repeat(9)).grey(&says)));
    }
    for (at, step) in shown.iter().enumerate() {
        lines.push((Some(at), term.step_line(step, lw, !is_small, false)));
        if term.open.as_ref() == Some(&step.id) && !is_wide {
            let before = if is_small { 2 } else { 16 };
            let inner = w.saturating_sub(if is_small { 4 } else { 17 });
            let more = details::opened(term, run, step, inner);
            let before = Line::new().plain(&" ".repeat(before));
            lines.extend(more.into_iter().map(|line| (None, before.clone().then(line))));
        }
    }
    let mut from = lines.len().saturating_sub(room);
    if let Some(at) = lines.iter().position(|(of, _)| of.is_some() && *of == picked) {
        from = from.min(at.saturating_sub(2));
        if term.open.is_none() {
            from = from.max((at + 2).saturating_sub(room));
        }
    }
    let many = if is_wide { room } else { room.min(lines.len().saturating_sub(from)) };
    for number in 0..many {
        let (of, line) = lines.get(from + number).cloned().unwrap_or_default();
        let is_picked = of.is_some() && of == picked;
        let line = Line::new().plain(" ").then(line);
        let line = if is_picked { line.picked(columns) } else { line };
        out.push(if is_wide {
            side_by_side(line, side.get(number).cloned(), lw + 1)
        } else {
            line
        });
    }
    keys(term, run, step)
}

fn keys(term: &Term, run: &Run, step: Option<&Step>) -> Vec<Bound> {
    let mut keys = vec![("↑↓", "move".to_owned(), Act::Arrows)];
    if let Some(step) = step.filter(|_| !term.is_wide()) {
        let is_open = term.open.as_ref() == Some(&step.id);
        let says = if is_open { "close" } else { "more" };
        keys.push(("⏎", says.to_owned(), Act::Fold(step.id.clone())));
    }
    keys.extend(Term::copy_key(step));
    keys.extend(term.undo_key());
    if run.works() && run.in_box {
        keys.push(("b", "its browser".to_owned(), Act::Do(Deed::Browser(run.key.clone()))));
    }
    if !run.works() {
        keys.push(("n", "new agent here".to_owned(), Act::New));
    }
    keys.push(("esc", "back".to_owned(), Act::Back));
    keys
}

fn says(term: &Term, run: &Run) -> Line {
    let is_small = term.columns < SMALL;
    let line = Line::new().plain(" ");
    let who = &run.who;
    if run.works() && run.in_box {
        let line = line.bold(&format!("{who} works in a box."));
        return if is_small {
            line.plain(&format!(" Your {} is as it was.", term.computer))
        } else {
            line.plain(&format!(" Nothing on your {} has changed yet.", term.computer))
        };
    }
    if run.works() {
        let line = line.bold(&format!("{who} works right on your {}.", term.computer));
        return if is_small { line } else { line.plain(" ").grey("rv checks every command.") };
    }
    let is_done = format!("{who} is done.");
    match run.landing() {
        Some(step) if step.is_undone() => line.bold(&is_done).plain(" Its files went back again."),
        Some(step) => {
            line.mark(Mark::Done).plain(" ").bold(&is_done).plain(&format!(" {}.", step.what))
        }
        None if run.in_box => line.bold(&is_done).plain(" ").grey("It changed nothing."),
        None => {
            let ran = count(run.quiet().count(), "command", "commands");
            line.bold(&is_done).plain(" ").grey(&format!("{ran} ran."))
        }
    }
}

/// Above the steps where there is no room beside them.
fn facts(term: &Term, run: &Run, w: usize, out: &mut Vec<Line>) {
    let mut fact = |label: &str, line: Line| {
        out.push(Line::new().plain(" ").grey(&pad(label, 9)).then(line));
    };
    let names: Vec<&str> = run.files.iter().map(|file| file.path.as_str()).collect();
    let names = if names.is_empty() { "nothing yet".to_owned() } else { names.join(" · ") };
    fact("Changed", Line::new().plain(&cut(&names, w.saturating_sub(10))));
    if let Some(key) = key_of(run) {
        fact("Key", Line::new().plain(&key));
    }
    let stops = run.stops().count();
    if stops > 0 {
        fact("Stopped", Line::new().red(&count(stops, "command", "commands")));
    }
    let _ = term;
    out.push(Line::new());
}

/// `Stripe, at api.stripe.com`
fn key_of(run: &Run) -> Option<String> {
    if !run.in_box {
        return None;
    }
    let used = run.used().map(|step| step.what.replace(" key at ", ", at "));
    let lent = || {
        let names = run.keys.join(", ");
        (!names.is_empty()).then(|| format!("{names}, not used yet"))
    };
    used.or_else(lent)
}

/// A run in a few lines: what it changed, which key it had, what was stopped.
pub(super) fn summary(term: &Term, run: &Run, w: usize) -> Vec<Line> {
    const MOST: usize = 8;
    let mut out = Vec::new();
    let label = |text: &str| Line::new().grey(text);
    if !run.files.is_empty() || run.works() || run.in_box {
        out.push(label(if run.works() { "Changed so far" } else { "Changed" }));
        let many = if run.files.len() > MOST { MOST - 1 } else { MOST };
        for file in run.files.iter().take(many) {
            let name = Line::new().plain(&cut(&file.path, w.saturating_sub(10)));
            out.push(name.beside(lines_of(file.added, file.removed), w));
        }
        match run.files.len() {
            0 => out.push(Line::new().plain("nothing")),
            all if all > many => out.push(label(&format!("{} more", all - many))),
            _ => {}
        }
    }
    let hidden = run.steps.len() > run.shown(term.world.now).len();
    if hidden {
        if !out.is_empty() {
            out.push(Line::new());
        }
        out.push(label("Quiet steps"));
        for (did, what, times) in quiet(run).into_iter().take(5) {
            let what = if times > 1 { format!("{what} ×{times}") } else { what };
            let line = Line::new().grey(&pad(did.verb(), 6));
            out.push(line.plain(&cut(&what, w.saturating_sub(6))));
        }
    }
    let mut stops = run.stops().peekable();
    if stops.peek().is_some() {
        out.extend([Line::new(), label("Stopped")]);
    }
    for step in stops {
        let what = cut(&step.what, w.saturating_sub(2));
        out.push(Line::new().mark(Mark::Stopped).plain(" ").plain(&what));
        let harm = step.stop.as_ref().map(|stop| stop.harm.as_str()).unwrap_or_default();
        let harm = wrap(harm, w.saturating_sub(2)).into_iter().filter(|line| !line.is_empty());
        out.extend(harm.map(|line| Line::new().plain("  ").grey(&line)));
    }
    let is_back = |step: &&Step| step.can_come_back() && step.did != Did::Home;
    let mut back = run.steps.iter().filter(is_back).peekable();
    if back.peek().is_some() {
        out.extend([Line::new(), label("Can come back")]);
    }
    for step in back {
        let what = cut(&step.whole(), w.saturating_sub(14));
        let line = Line::new().mark(Mark::Kept).plain(" ").plain(&what);
        out.push(line.beside(Line::new().grey(step.much()), w));
    }
    if let Some(key) = key_of(run) {
        out.extend([Line::new(), label("Key"), Line::new().plain(&cut(&key, w))]);
        out.push(label("the box only holds a stand-in"));
    }
    if run.works() && run.in_box {
        out.push(Line::new());
        out.push(label("When it ends the files come home,"));
        out.push(label("and one u takes them back."));
    }
    out
}

/// The quiet steps, each kind once: the files it wrote most, then what it ran
/// most, and at the end how much it read.
fn quiet(run: &Run) -> Vec<(Did, String, usize)> {
    let mut counts: Vec<(Did, String, usize)> = Vec::new();
    let mut places: HashMap<(Did, &str), usize> = HashMap::new();
    for step in run.quiet() {
        let at = *places.entry((step.did, &step.what)).or_insert_with(|| {
            counts.push((step.did, step.what.clone(), 0));
            counts.len() - 1
        });
        if let Some((.., times)) = counts.get_mut(at) {
            *times += 1;
        }
    }
    counts.sort_by_key(|(.., times)| std::cmp::Reverse(*times));
    short(counts)
}

/// The same in few lines: two files that it wrote and the number of the
/// others, what it ran, and how many files it read.
pub(super) fn short(counts: Vec<(Did, String, usize)>) -> Vec<(Did, String, usize)> {
    let of = |did: Did| counts.iter().filter(move |(one, ..)| *one == did).cloned();
    let mut all: Vec<(Did, String, usize)> = of(Did::Wrote).take(2).collect();
    let more = of(Did::Wrote).skip(2).count();
    if more > 0 {
        let files = count(more, "more file", "more files");
        all.push((Did::Wrote, files, 1));
    }
    all.extend(of(Did::Ran));
    all.extend(of(Did::Called));
    let read: Vec<(Did, String, usize)> = of(Did::Read).collect();
    match &*read {
        [] => {}
        [one] => all.push(one.clone()),
        many => all.push((Did::Read, count(many.len(), "file", "files"), 1)),
    }
    all
}

/// `14:35`
pub(super) fn hour(step: &Step) -> String {
    clock(step.at)
}
