//! What a job came to: the agent's answer as it meant it, and what it still
//! asks. Beside it, or behind Enter in a smaller window, stand what was asked,
//! what rv saw itself and how it went.

use super::boxes::{self, Edge, FRAME, boxed};
use super::draw::wrap;
use super::markdown::{self, READABLE};
use super::side::{self, at_most, of_file, saw};
use super::state::{Act, Bound, Deed, Term};
use super::world::{Doubt, Job, Moment, Step, files};
use super::{BESIDE, SMALL, page};
use crate::look::{Line, Tone, clock, count, cut};

/// The column beside the answer is not wider than this.
const WIDEST: usize = 88;
/// The least lines of an answer that are in sight.
const LEAST: usize = 3;

pub(super) fn draw(term: &mut Term, job: &Job, out: &mut Vec<Line>) -> Vec<Bound> {
    let w = term.columns.saturating_sub(2);
    let h = term.rows.saturating_sub(out.len() + 3);
    let is_small = term.columns < SMALL;
    let has_two = term.is_wide();
    // The answer gets as much as its longest lines, and the rest is beside it.
    let beside = w.saturating_sub(1 + READABLE + 2 * FRAME).clamp(BESIDE, WIDEST);
    let own = if has_two { w.saturating_sub(beside + 1) } else { w };
    let inner = own.saturating_sub(FRAME);

    let mut body = if has_two { Vec::new() } else { asked(job, inner, is_small) };
    let mut asks = asks(job, inner, h, is_small);
    let lines = markdown::lines(job.findings(), inner);
    let high = h.saturating_sub(2 + body.len());
    let room = high.saturating_sub(asks.len()).max(LEAST);
    let most = lines.len().saturating_sub(room);
    let from = term.scroll.min(most);
    (term.scroll, term.most, term.room) = (from, most, room);
    let mut shown: Vec<Line> = lines.into_iter().skip(from).take(room).collect();
    if shown.is_empty() {
        // Nothing stands above the question.
        asks = asks.split_off(asks.len().min(1));
    }
    if most == 0 {
        shown.append(&mut asks);
    }
    shown.resize(high.saturating_sub(asks.len()).max(shown.len()), Line::new());
    body.extend(shown);
    body.append(&mut asks);

    let rest = most - from;
    let note = match (rest, most) {
        (0, 0) => Line::new(),
        (0, _) => Line::new().grey("the end"),
        _ if is_small => Line::new().grey(&format!("{rest} ↓")),
        _ => Line::new().grey(&format!("{} ↓", count(rest, "more line", "more lines"))),
    };
    let counts = match (has_two, is_small) {
        (true, _) => Line::new(),
        (_, true) if note.width() > 0 => boxes::counts(job, true).cut(own.saturating_sub(20)),
        _ => boxes::counts(job, term.columns < 100),
    };
    let time = page::time(term, job, own >= 70);
    let time = if is_small { time } else { boxes::where_and(term, job, time) };
    let whose = boxes::whose(term, job, own.saturating_sub(9 + time.width()));
    let edge = if term.needs_person(job) { Edge::Needs } else { Edge::Calm };
    let left = boxed((whose, time), body, (counts, note), (own, h), edge);
    let right = if has_two { column(job, (beside, h)) } else { Vec::new() };

    out.push(Line::new());
    let mut right = right.into_iter();
    for line in left {
        let line = Line::new().plain(" ").then(line);
        out.push(match right.next() {
            Some(right) => line.plain(" ").then(right),
            None => line,
        });
    }
    term.me = None;
    keys(term, job)
}

/// Above the answer, where there is no room beside it.
fn asked(job: &Job, w: usize, is_small: bool) -> Vec<Line> {
    let label = if is_small { String::new() } else { format!("{} ", job.asker()) };
    let taken = label.chars().count();
    let lines = at_most(&job.more, w.saturating_sub(taken), 2);
    let one = |(at, line): (usize, &String)| {
        let label = if at == 0 { label.clone() } else { " ".repeat(taken) };
        Line::new().grey(&label).bold(line)
    };
    let mut out: Vec<Line> = lines.iter().enumerate().map(one).collect();
    out.push(Line::new().frame(&"─".repeat(w)));
    out
}

/// The question that it ended with. It stays in sight while one reads.
fn asks(job: &Job, w: usize, h: usize, is_small: bool) -> Vec<Line> {
    if job.waits.is_none() && !job.is_open {
        return Vec::new();
    }
    let bar = || Line::new().bar(Tone::Amber).plain(" ");
    let lines = at_most(&job.asks, w.saturating_sub(2), (h / 2).max(LEAST));
    let how = match (job.waits, is_small) {
        (Some(_), _) => side::ITS_WINDOW,
        (None, true) => "Its window was closed.",
        (None, false) => side::WAS_CLOSED,
    };
    let mut out = vec![Line::new()];
    out.extend(lines.iter().map(|line| bar().bold(line)));
    out.push(bar().grey(how));
    out
}

/// What was asked, what rv saw and how it went, one below the other.
fn column(job: &Job, (w, h): (usize, usize)) -> Vec<Line> {
    let inner = w.saturating_sub(FRAME);
    let none = Line::new;
    let asked = at_most(&job.more, inner, 6);
    let asked: Vec<Line> = asked.iter().map(|line| none().plain(line)).collect();
    let high = asked.len() + 2;
    let title = (none().bold(job.asker()), none().grey(&clock(job.began)));
    let mut out = boxed(title, asked, Default::default(), (w, high), Edge::Calm);

    let mut facts = saw(job, inner);
    if !job.files.is_empty() {
        // The list says it better.
        let changed = format!("{} changed", files(job.files.len()));
        facts.retain(|fact| fact.text() != changed);
        if !facts.is_empty() {
            facts.push(none());
        }
        let most = if job.files.len() > 6 { 5 } else { 6 };
        facts.extend(job.files.iter().take(most).map(|file| of_file(file, inner)));
        if job.files.len() > most {
            let more = count(job.files.len() - most, "more file", "more files");
            facts.push(none().grey(&more));
        }
    }
    let high = (facts.len() + 2).min(h.saturating_sub(out.len()));
    if high > 2 {
        let title = (none().bold("rv saw"), none());
        out.extend(boxed(title, facts, Default::default(), (w, high), Edge::Calm));
    }

    let left = h.saturating_sub(out.len());
    if left > 3 {
        let steps = none().grey(&count(job.own().count(), "step", "steps"));
        let title = (none().bold("How it went"), steps);
        let (mut lines, before) = story(job, inner, left - 2);
        if lines.is_empty() {
            lines.push(none().grey("It only answered."));
        }
        let before = if before > 0 { none().grey(&format!("{before} before")) } else { none() };
        let notes = (before, none().grey("⏎ all steps"));
        out.extend(boxed(title, lines, notes, (w, left), Edge::Calm));
    }
    out
}

/// The newest lines of the story, and how many came before them.
fn story(job: &Job, w: usize, most: usize) -> (Vec<Line>, usize) {
    let room = w.saturating_sub(8);
    let all: Vec<(&Moment, Vec<String>)> =
        job.story.iter().map(|one| (one, wrap(&one.says, room))).collect();
    // Whole sentences, when there is room for all of them.
    let is_whole = all.iter().map(|(_, lines)| lines.len()).sum::<usize>() <= most;
    let before = all.len().saturating_sub(most);
    let one = |(moment, lines): (&Moment, Vec<String>)| {
        let steps: Vec<&Step> = job.steps_of(moment).collect();
        let sign = boxes::sign(moment, &steps);
        let is_quiet = sign.is_none();
        let sign = sign.unwrap_or_else(|| Line::new().grey("·"));
        let start = Line::new().grey(&clock(moment.at)).plain(" ").then(sign).plain(" ");
        let lines = if is_whole { lines } else { vec![cut(&moment.says, room)] };
        let one = move |(at, says): (usize, String)| {
            let line = if at == 0 { start.clone() } else { Line::new().plain("        ") };
            if is_quiet { line.grey(&says) } else { line.plain(&says) }
        };
        lines.into_iter().enumerate().map(one).collect::<Vec<_>>()
    };
    (all.into_iter().skip(before).flat_map(one).collect(), before)
}

fn keys(term: &Term, job: &Job) -> Vec<Bound> {
    let mut keys = Vec::new();
    if term.most > 0 {
        keys.push(("↑↓", "read on".to_owned(), Act::Arrows));
    }
    keys.push(("⏎", "its steps".to_owned(), Act::Steps));
    if term.doubt(job) == Some(Doubt::Unanswered) {
        keys.push(("x", "seen it".to_owned(), Act::Seen(job.key.clone())));
    }
    if !job.answer.is_empty() {
        let copies = Act::Do(Deed::CopyAnswer(job.answer.clone()));
        keys.push(("c", "copy it".to_owned(), copies));
    }
    keys.extend(Term::undo_key(job, &job.backs(), false));
    keys.extend(term.close_key(job));
    keys.extend(page::its_jobs(term, job));
    keys.push(("esc", "back".to_owned(), Act::Back));
    keys
}
