//! A box: who it is about and for how long in its upper edge, what counts in
//! its lower one.

use super::draw::lines_of;
use super::side::at_most;
use super::state::Term;
use super::world::{Doubt, Job, Kind, Moment, Step, files, much_of, took};
use super::{SMALL, brief, side};
use crate::look::{Line, Mark, Tone, clock, count, cut};

/// The edges and the spaces beside them.
pub(super) const FRAME: usize = 4;
/// The lowest box of an agent at work that says something.
pub(super) const LEAST: usize = 6;
/// A box of a job that is over.
pub(super) const SMALL_ONE: usize = 4;
/// In a narrower box the place is only `box`.
const NARROW: usize = 46;

/// What the colour of an edge says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Edge {
    Calm,
    Picked,
    /// It needs the person.
    Needs,
    /// rv stopped something in it just now.
    Stopped,
}

impl Edge {
    fn draw(self, line: Line, text: &str) -> Line {
        match self {
            Self::Calm => line.frame(text),
            Self::Picked => line.plain(text),
            Self::Needs => line.tone(Tone::Amber, text),
            Self::Stopped => line.red(text),
        }
    }

    /// `╭─ left ───── right ─╮`
    fn line(self, (left, right): (Line, Line), corners: [&str; 2], w: usize) -> Line {
        let taken = |line: &Line| if line.width() > 0 { line.width() + 2 } else { 0 };
        let rest = w.saturating_sub(FRAME + taken(&left) + taken(&right)).max(1);
        let put = |line: Line, text: Line| match text.width() {
            0 => line,
            _ => line.plain(" ").then(text).plain(" "),
        };
        let line = put(self.draw(Line::new(), &format!("{}─", corners[0])), left);
        let line = put(self.draw(line, &"─".repeat(rest)), right);
        self.draw(line, &format!("─{}", corners[1]))
    }
}

/// So many lines, each exactly as wide. What does not fit is cut off.
pub(super) fn boxed(
    (left, right): (Line, Line),
    body: Vec<Line>,
    (counts, note): (Line, Line),
    (w, h): (usize, usize),
    edge: Edge,
) -> Vec<Line> {
    let left = left.cut(w.saturating_sub(9 + right.width()));
    let note = if counts.width() + note.width() + 10 > w && counts.width() > 0 {
        Line::new()
    } else {
        note
    };
    let counts = counts.cut(w.saturating_sub(7));
    let mut out = vec![edge.line((left, right), ["╭", "╮"], w)];
    let mut body = body.into_iter();
    for _ in 0..h.saturating_sub(2) {
        let line = edge.draw(Line::new(), "│").plain(" ");
        let line = line.then(body.next().unwrap_or_default().fit(w.saturating_sub(FRAME)));
        out.push(edge.draw(line.plain(" "), "│"));
    }
    out.push(edge.line((counts, note), ["╰", "╯"], w));
    out
}

/// The one sign of a job, the same on every screen.
pub(super) fn mark(term: &Term, job: &Job) -> Line {
    let line = Line::new();
    if term.needs_person(job) {
        line.mark(Mark::Partly)
    } else if term.quiet_since(job).is_some() {
        line.mark(Mark::Off)
    } else if job.works() {
        line.beat()
    } else if job.is_undone() {
        line.grey_mark(Mark::Kept)
    } else {
        line.mark(Mark::Done)
    }
}

/// `● Claude ~/shop`, in so much room.
pub(super) fn whose(term: &Term, job: &Job, room: usize) -> Line {
    let line = mark(term, job).plain(" ").bold(&job.who).plain(" ");
    let room = room.saturating_sub(line.width());
    line.plain(&brief::tail(&job.place, room))
}

/// `in a box`, `on your Mac`
pub(super) fn place(term: &Term, job: &Job) -> String {
    if job.in_box { "in a box".to_owned() } else { format!("on your {}", term.computer) }
}

/// `on your Mac · done 12:55`
pub(super) fn where_and(term: &Term, job: &Job, time: Line) -> Line {
    Line::new().grey(&format!("{} ·", place(term, job))).plain(" ").then(time)
}

/// `your Mac is as it was`, while that is so.
pub(super) fn untouched(term: &Term, job: &Job) -> Line {
    if job.open_box.is_some() && job.works() {
        Line::new().grey(&format!("your {} is as it was", term.computer))
    } else {
        Line::new()
    }
}

/// `waits 4 min`, `quiet for 2 h`, or for how long it works.
pub(super) fn time(term: &Term, job: &Job) -> Option<Line> {
    let now = term.world.now;
    if let Some(waits) = job.waits {
        return Some(Line::new().tone(Tone::Amber, &format!("waits {}", took(waits, now))));
    }
    if let Some(since) = term.quiet_since(job) {
        return Some(Line::new().grey(&format!("quiet for {}", took(since, now))));
    }
    job.works().then(|| Line::new().grey(&took(job.began, now)))
}

/// What a job did, for the lower edge of its box.
pub(super) fn counts(job: &Job, is_short: bool) -> Line {
    let line = Line::new;
    let mut parts = Vec::new();
    if !job.files.is_empty() {
        let says = line().plain(&files(job.files.len()));
        let sum =
            job.files.iter().fold((0, 0), |all, one| (all.0 + one.added, all.1 + one.removed));
        let lines = if is_short { line() } else { lines_of(sum.0, sum.1) };
        parts.push(if lines.width() > 0 { says.plain(" ").then(lines) } else { says });
    }
    if job.commits > 0 {
        parts.push(line().plain(&count(job.commits, "commit", "commits")));
    }
    if let Some(first) = job.keys.first().filter(|_| !is_short) {
        let says = if job.keys.len() > 1 {
            count(job.keys.len(), "key", "keys")
        } else {
            format!("{first} key")
        };
        parts.push(line().head(Tone::Grey).grey(&format!(" {says}")));
    }
    let stops = job.stops().count();
    if stops > 0 {
        let says = if is_short { "" } else { " stopped" };
        parts.push(line().mark(Mark::Stopped).red(&format!(" {stops}{says}")));
    }
    if job.can_come_back() {
        let backs = job.backs();
        let says = if is_short {
            super::world::files_in(&backs).to_string()
        } else {
            format!("{} can come back", super::world::files_in(&backs))
        };
        parts.push(line().mark(Mark::Kept).blue(&format!(" {says}")));
    }
    let mut out = line();
    for (at, part) in parts.into_iter().enumerate() {
        out = match (at, is_short) {
            (0, _) => part,
            (_, true) => out.plain("  ").then(part),
            (_, false) => out.plain(" ").frame("·").plain(" ").then(part),
        };
    }
    out
}

/// How high a job's box wants to be: all of its story, and a line to come.
pub(super) fn need(term: &Term, job: &Job) -> usize {
    let asks = if term.needs_person(job) { 3 } else { 0 };
    let beside = if term.is_wide() { job.files.len() + 6 } else { 0 };
    (5 + job.story.len() + asks).max(beside).max(8)
}

/// An agent at work, or one that needs the person. Alone in a wide window it
/// has what it changed beside what it does.
pub(super) fn live(
    term: &Term,
    job: &Job,
    (w, h): (usize, usize),
    is_picked: bool,
    is_alone: bool,
) -> Vec<Line> {
    let (inner, rows) = (w.saturating_sub(FRAME), h.saturating_sub(2));
    let edge = if term.was_just_stopped(job) {
        Edge::Stopped
    } else if is_picked {
        Edge::Picked
    } else if term.needs_person(job) {
        Edge::Needs
    } else {
        Edge::Calm
    };
    let time = time(term, job).or_else(|| Some(Line::new().grey(&clock(job.ended?))));
    let right = match (w < NARROW, job.in_box) {
        (true, true) => Line::new().grey("box ·").plain(" "),
        (true, false) => Line::new(),
        (false, _) => where_and(term, job, Line::new()),
    };
    let right = right.then(time.unwrap_or_default());
    let top = (whose(term, job, w.saturating_sub(9 + right.width())), right);

    let has_two = is_alone && term.is_wide();
    let left = if has_two { inner * 62 / 100 } else { inner };
    let asked = at_most(&job.ask, left, if rows > 5 { 2 } else { 1 });
    let mut body: Vec<Line> = asked.iter().map(|line| Line::new().bold(line)).collect();
    if rows > 4 {
        body.push(Line::new());
    }
    needs(term, job, left, rows, &mut body);
    body.extend(steps(term, job, left, rows.saturating_sub(body.len())));
    if has_two {
        let mut changed = beside(term, job, inner.saturating_sub(left + 3), rows).into_iter();
        body.resize(rows, Line::new());
        for line in &mut body {
            let own = std::mem::take(line).fit(left).plain(" ").frame("│").plain(" ");
            *line = own.then(changed.next().unwrap_or_default());
        }
    }
    let note = if !has_two && w >= 62 { untouched(term, job) } else { Line::new() };
    boxed(top, body, (counts(job, w < 58), note), (w, h), edge)
}

/// What the person has to know of it, behind a bar.
fn needs(term: &Term, job: &Job, w: usize, rows: usize, body: &mut Vec<Line>) {
    let (says, how) = match (job.waits, term.doubt(job)) {
        (Some(_), _) => (&*job.asks, side::ITS_WINDOW),
        (None, Some(Doubt::Unanswered)) => (&*job.asks, side::WAS_CLOSED),
        (None, Some(Doubt::TestsFailed)) => {
            ("It says it is done, but its last tests failed.", "Enter shows them, x puts it away.")
        }
        (None, Some(Doubt::Broke)) => {
            ("It stopped with an error.", "Enter shows it, x puts it away.")
        }
        (None, None) => return,
    };
    let bar = || Line::new().bar(Tone::Amber).plain(" ");
    let says = at_most(says, w.saturating_sub(2), 3);
    body.extend(says.iter().map(|line| bar().plain(line)));
    let least = if job.waits.is_some() || job.is_open { 1 } else { 2 };
    if rows.saturating_sub(body.len()) > least {
        body.push(bar().grey(how));
    }
    if rows.saturating_sub(body.len()) > 2 {
        body.push(Line::new());
    }
}

/// The newest lines of its story, so many at most.
fn steps(term: &Term, job: &Job, w: usize, most: usize) -> Vec<Line> {
    let told: Vec<&Moment> = job.story.iter().filter(|one| one.kind != Kind::Asks).collect();
    let is_at_work = job.works() && job.waits.is_none() && term.quiet_since(job).is_none();
    let newest = told.iter().skip(told.len().saturating_sub(most));
    let one = |moment: &&Moment| {
        let is_now = moment.now.is_some() && is_at_work;
        let steps: Vec<&Step> = job.steps_of(moment).collect();
        let mark = match sign(moment, &steps) {
            Some(mark) => mark,
            None if is_now => Line::new().beat(),
            None => Line::new().grey("·"),
        };
        let says = cut(&moment.says, w.saturating_sub(10));
        let since = term.since(&moment.key).filter(|since| since.as_millis() < 1500);
        let line = mark.plain(" ");
        let is_stop = steps.iter().any(|step| step.is_stop());
        let line = if since.is_some() || is_now || is_stop {
            line.new_since(since, &says)
        } else {
            line.grey(&says)
        };
        let when = if is_now { took(moment.at, term.world.now) } else { clock(moment.at) };
        line.beside(Line::new().grey(&when), w)
    };
    newest.map(one).collect()
}

/// What stands before a line of a story, when it is more than a step.
pub(super) fn sign(moment: &Moment, steps: &[&Step]) -> Option<Line> {
    let has = |is: fn(&Step) -> bool| steps.iter().any(|step| is(step));
    let line = Line::new();
    Some(match moment.kind {
        _ if has(Step::is_stop) => line.mark(Mark::Stopped),
        _ if has(Step::can_come_back) => line.mark(Mark::Kept),
        _ if has(|step| step.back.is_some()) => line.grey_mark(Mark::Kept),
        _ if has(|step| step.no_copy.is_some()) => line.mark(Mark::Partly),
        Kind::Warn | Kind::Asks => line.mark(Mark::Partly),
        Kind::Good => line.mark(Mark::Done),
        Kind::Quiet | Kind::Home => return None,
    })
}

/// What it changed, for the right side of a wide box.
fn beside(term: &Term, job: &Job, w: usize, rows: usize) -> Vec<Line> {
    let is_inside = job.open_box.is_some();
    if job.files.is_empty() {
        let knows = is_inside || job.left_all_as_it_was();
        let says = if knows { "Nothing changed yet" } else { "No change that rv knows of" };
        let mut out = vec![Line::new().grey(says)];
        if is_inside {
            out.extend([Line::new(), as_it_was(term)]);
        }
        return out;
    }
    let says = if is_inside { "Changed, in its box only" } else { "Changed" };
    let mut out = vec![Line::new().grey(says)];
    let room = rows.saturating_sub(1 + if is_inside { 2 } else { 0 });
    let most = if job.files.len() > room { room.saturating_sub(1) } else { room };
    out.extend(job.files.iter().take(most).map(|file| side::of_file(file, w)));
    if job.files.len() > most {
        out.push(Line::new().grey(&count(job.files.len() - most, "more", "more")));
    }
    if is_inside {
        out.extend([Line::new(), as_it_was(term)]);
    }
    out
}

fn as_it_was(term: &Term) -> Line {
    Line::new().grey(&format!("Your {} is as it was.", term.computer))
}

/// A job that is over: what the person asked, and what came of it.
pub(super) fn over(term: &Term, job: &Job, w: usize, is_picked: bool) -> Vec<Line> {
    let inner = w.saturating_sub(FRAME);
    let name = cut(&job.ask, inner);
    let name = match term.just_ended(job) {
        Some(since) => Line::new().shimmer(since, &name),
        None => Line::new().bold(&name),
    };
    let says = if job.is_undone() { "put back, as it was before" } else { &*job.outcome() };
    let ended = job.ended.map(clock).unwrap_or_default();
    // The newest job of a box that is still open says so.
    let right = if term.world.is_newest_of_box(job) {
        Line::new().grey(&format!("box open · {ended}"))
    } else {
        Line::new().grey(&ended)
    };
    let left = mark(term, job).plain(&format!(" {} ", job.who));
    let room = w.saturating_sub(9 + right.width() + left.width());
    let top = (left.grey(&brief::tail(&job.place, room)), right);
    let body = vec![name, Line::new().grey(&cut(says, inner))];
    let edge = if is_picked { Edge::Picked } else { Edge::Calm };
    boxed(top, body, (Line::new(), counts(job, true)), (w, SMALL_ONE), edge)
}

/// Where an agent starts, while none is at work.
pub(super) fn new_job(term: &Term, w: usize) -> Vec<Line> {
    let until = format!("Your {} stays as it is until you say so.", term.computer);
    let body = vec![
        Line::new().plain("An agent in a box, on a copy of your project."),
        Line::new().grey(&until),
    ];
    let top = (Line::new().bold("n").plain(" New job"), Line::new());
    boxed(top, body, Default::default(), (w, SMALL_ONE), Edge::Calm)
}

/// The agent that the person has to do something for.
pub(super) fn notice(term: &Term, needs: &super::world::Needs, w: usize) -> Vec<Line> {
    let inner = w.saturating_sub(FRAME);
    let is_small = term.columns < SMALL;
    let short = format!("Type {} in {}, say yes to rv.", needs.types, needs.who);
    let is_yes = needs.types.starts_with('/');
    let todo = if is_small && is_yes { &short } else { &needs.todo };
    let mut body: Vec<Line> = super::draw::wrap(todo, inner)
        .iter()
        .map(|line| match line.split_once(&needs.types) {
            Some((before, after)) if !needs.types.is_empty() => {
                Line::new().plain(before).blue(&needs.types).plain(after)
            }
            _ => Line::new().plain(line),
        })
        .collect();
    // What it is for, where it fits in the same line.
    if let [only] = &mut *body
        && only.width() + 1 + crate::look::width(&needs.until) <= inner
    {
        *only = std::mem::take(only).plain(" ").grey(&needs.until);
    }
    let says = if is_small { "" } else { "rv does not see it yet" };
    let top = (Line::new().mark(Mark::Partly).plain(" ").bold(&needs.who), Line::new().grey(says));
    let h = body.len() + 2;
    boxed(top, body, Default::default(), (w, h), Edge::Needs)
}

/// `310 files can come back`
pub(super) fn can_come_back(backs: &[&Step]) -> String {
    format!("{} can come back", much_of(backs))
}
