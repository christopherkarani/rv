//! Now: whether something needs the person, who works, and what came of the
//! rest of today.

use super::draw::{files_of, heading, side_by_side};
use super::state::{Act, Bound, Tab, Term};
use super::world::{Did, Run, files};
use super::{SMALL, SUMMARY, page};
use crate::look::{self, Line, Mark, Tone, clock, cut, pad, width};

/// How long the edge of a card stays red after a stop, in seconds.
const RED_FOR: u64 = 6;
/// How long the news of a landing shows.
const NEWS_FOR: u64 = 9;

pub(super) fn draw(term: &Term, out: &mut Vec<Line>) -> Vec<Bound> {
    let world = &term.world;
    let (working, done) = (world.working(), world.done());
    let (w, rows) = (term.columns.saturating_sub(2), term.rows);
    says(term, working.len(), out);

    let keep = if working.is_empty() {
        done.len()
    } else {
        done.len().min(if rows < 30 && working.len() > 2 { 1 } else { 4 })
    };
    let below = if done.is_empty() { 0 } else { keep + 2 };
    let room = rows.saturating_sub(out.len() + 2 + below);
    let at = term.at();
    if !working.is_empty() {
        cards(term, &working, at, room, w, out);
    }

    let has_side = working.is_empty() && term.is_wide();
    let lw = if has_side { w.saturating_sub(SUMMARY + 3) } else { w };
    let top = out.len();
    if !done.is_empty() {
        if !working.is_empty() {
            out.push(Line::new());
        }
        out.push(Line::new().plain(" ").then(heading("Earlier today", Line::new(), lw)));
        let room = rows.saturating_sub(out.len() + 2);
        // The picked one is in sight, however many there are.
        let picked = at.checked_sub(working.len());
        let from = picked.map_or(0, |at| (at + 1).saturating_sub(keep.min(room)));
        for (number, run) in done.iter().enumerate().skip(from).take(keep.min(room)) {
            let line = Line::new().plain(" ").then(finished(term, run, lw));
            out.push(if picked == Some(number) { line.picked(lw + 2) } else { line });
        }
    }
    if let Some(run) = done.get(at).filter(|_| has_side) {
        let side = page::summary(term, run, SUMMARY);
        out.resize(rows.saturating_sub(2), Line::new());
        for (number, line) in out.iter_mut().enumerate().skip(top) {
            *line = side_by_side(line.clone(), side.get(number - top).cloned(), lw + 1);
        }
    }
    let mut keys =
        vec![("↑↓", "move".to_owned(), Act::Arrows), ("⏎", "open".to_owned(), Act::Open)];
    keys.extend(term.undo_key());
    keys.push(("n", "new agent".to_owned(), Act::New));
    keys.push(("⇥", "log".to_owned(), Act::Go(Tab::Log)));
    keys.push(("?", "keys".to_owned(), Act::Help));
    keys
}

/// The sentence on top, and what to do when something needs the person.
fn says(term: &Term, working: usize, out: &mut Vec<Line>) {
    let is_small = term.columns < SMALL;
    out.push(Line::new());
    let Some(needs) = &term.world.needs else {
        let line = Line::new().plain(" ").bold(&match working {
            0 => "Nothing is running.".to_owned(),
            1 => "One agent is working.".to_owned(),
            many => format!("{} agents are working.", look::number(many)),
        });
        out.extend([line.plain(" Nothing needs you."), Line::new()]);
        return;
    };
    let mut line = Line::new().plain(" ").mark(Mark::Partly).plain(" ");
    line = line.bold(&format!("{} needs you.", needs.who));
    if working > 0 {
        let what = match working {
            _ if is_small => "",
            1 => "agent is ",
            _ => "agents are ",
        };
        line = line.plain(" ").grey(&format!("{} {what}working.", look::number(working)));
    }
    out.extend([line, Line::new()]);
    let bar = || Line::new().plain("  ").bar(Tone::Amber).plain(" ");
    let w = term.columns.saturating_sub(4);
    for line in super::draw::wrap(&needs.todo, w) {
        out.push(match line.split_once(&needs.types) {
            Some((before, after)) if !needs.types.is_empty() => {
                bar().plain(before).blue(&needs.types).plain(after)
            }
            _ => bar().plain(&line),
        });
    }
    out.extend(super::draw::wrap(&needs.until, w).iter().map(|line| bar().grey(line)));
    out.push(Line::new());
    if let Some((run, step)) = term.world.last_stop() {
        let who = if is_small { String::new() } else { format!("{} · ", run.who) };
        let line = Line::new().plain(" ").grey("Last stop").plain("  ").mark(Mark::Stopped);
        let right = Line::new().grey(&format!("{who}{}", term.world.age(step.at)));
        out.push(line.plain(" ").plain(step.brief()).beside(right, term.columns.saturating_sub(1)));
        out.push(Line::new());
    }
}

/// A card for each agent that works. In a small window two lines for each.
fn cards(term: &Term, working: &[&Run], at: usize, room: usize, w: usize, out: &mut Vec<Line>) {
    let beside = if term.is_wide() && working.len() > 1 { 2 } else { 1 };
    let lines = working.len().div_ceil(beside);
    let most = working.iter().map(|run| run.steps.len()).max().unwrap_or(0) + 3;
    let height = most.clamp(8, 18).min(room / lines);
    if height >= 5 {
        let wide = if beside == 2 { (w - 1) / 2 } else { w };
        for (row, pair) in working.chunks(beside).enumerate() {
            let cards: Vec<Vec<Line>> = pair
                .iter()
                .enumerate()
                .map(|(column, run)| {
                    let wide = if column == 1 { w - 1 - wide } else { wide };
                    card(term, run, wide, height, at == row * beside + column)
                })
                .collect();
            for number in 0..height {
                let parts = cards.iter().filter_map(|card| card.get(number).cloned());
                let line = parts.fold(Line::new(), |line, part| line.plain(" ").then(part));
                out.push(line);
            }
        }
        return;
    }
    // The picked one is in sight, however many there are.
    let fit = (room / 2).max(1);
    let from = if at < working.len() { (at + 1).saturating_sub(fit) } else { 0 };
    for (number, run) in working.iter().enumerate().skip(from).take(fit) {
        let facts = if run.in_box { files_of(run) } else { format!("on your {}", term.computer) };
        let line =
            Line::new().beat().plain(" ").bold(&pad(&run.who, 9)).plain(&pad(&run.place, 10));
        let is_in = if run.in_box && term.columns >= SMALL { "in a box · " } else { "" };
        let right = Line::new().grey(&format!("{is_in}{}", term.world.took(run)));
        let head = Line::new().plain(" ").then(line.grey(&facts).beside(right, w));
        let last =
            run.steps.last().map(|step| term.step_line(step, 1, w.saturating_sub(2), false, false));
        let last = Line::new().plain("   ").then(last.unwrap_or_default());
        for line in [head, last] {
            out.push(if number == at { line.picked(term.columns) } else { line });
        }
    }
}

fn card(term: &Term, run: &Run, w: usize, height: usize, is_picked: bool) -> Vec<Line> {
    let last = run.steps.last().filter(|step| step.is_stop()).and_then(|step| term.since(step));
    let tone = last.filter(|since| since.as_secs() < RED_FOR).map(|_| Tone::Red);
    let edge = |line: Line, text: &str| line.edge(tone, is_picked, text);
    let inner = w.saturating_sub(4);
    let right = format!("{}{}", if run.in_box { "in a box · " } else { "" }, term.world.took(run));
    let place = cut(&run.place, w.saturating_sub(width(&run.who) + width(&right) + 13).max(4));
    let taken = 3 + width(&run.who) + 2 + width(&place) + 1 + width(&right) + 2 + 1 + 2;
    let line = edge(Line::new(), "╭─").plain(" ").beat().plain(" ").bold(&run.who).plain(" ");
    let line = edge(line.plain(&place).plain(" "), &"─".repeat(w.saturating_sub(taken).max(1)));
    let mut card = vec![edge(line.plain(" ").grey(&right).plain(" "), "─╮")];

    let facts = if run.in_box {
        let lent = match &*run.keys {
            [one] if w > 50 => format!(" · {one} key lent"),
            [_, _, ..] if w > 50 => format!(" · {} keys lent", run.keys.len()),
            _ => String::new(),
        };
        format!("{}{lent}", files_of(run))
    } else {
        format!("right on your {}, no box", term.computer)
    };
    let mut body = vec![Line::new().grey(&cut(&facts, inner))];
    let turns = run.in_turn();
    let from = turns.len().saturating_sub(height.saturating_sub(3));
    let newest = turns.len().saturating_sub(1);
    for (number, steps) in turns.iter().enumerate().skip(from) {
        let Some(step) = steps.last() else { continue };
        body.push(term.step_line(step, steps.len(), inner, false, number < newest));
    }
    body.resize(height.saturating_sub(2), Line::new());
    for line in body {
        let line = edge(Line::new(), "│").plain(" ").then(line.fit(inner)).plain(" ");
        card.push(edge(line, "│"));
    }
    card.push(edge(Line::new(), &format!("╰{}╯", "─".repeat(w.saturating_sub(2)))));
    card
}

/// `11:30  Claude   ~/shop    8 files came home · 1 stopped   ↶ can come back`
fn finished(term: &Term, run: &Run, w: usize) -> Line {
    let is_small = term.columns < SMALL;
    let has_back = run.steps.iter().any(|step| step.can_come_back());
    let stops = run.stops().count();
    let when = run.ended.map(clock).unwrap_or_default();
    let line = Line::new().grey(&when);
    let line = if is_small {
        line.plain(" ").plain(&pad(&run.who, 7)).plain(&pad(&run.place, 8))
    } else {
        line.plain("  ").plain(&pad(&run.who, 9)).plain(&pad(&run.place, 10))
    };
    let line = match run.landing() {
        Some(step) if step.is_undone() => line.grey("put back, as it was before"),
        Some(step) => match term.since(step).filter(|since| since.as_secs() < NEWS_FOR) {
            Some(since) => line.mark(Mark::Done).plain(" ").shimmer(since, &step.what),
            None => line.plain(&step.what),
        },
        None if run.in_box => line.grey("changed nothing"),
        None => line.grey(&look::count(run.quiet().count(), "command", "commands")),
    };
    if is_small {
        let mut right = Line::new();
        if stops > 0 {
            right = right.mark(Mark::Stopped).plain(if has_back { " " } else { "" });
        }
        return line.beside(if has_back { right.mark(Mark::Kept) } else { right }, w);
    }
    let line = match stops {
        0 => line,
        many => line.grey(" · ").red(&format!("{many} stopped")),
    };
    let right = Line::new().mark(Mark::Kept).blue(" can come back");
    line.beside(if has_back { right } else { Line::new() }, w)
}

/// `3 files came home`
pub(super) fn came_home(number: usize) -> (Did, String) {
    (Did::Home, format!("{} came home", files(number)))
}
