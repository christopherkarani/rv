//! A job's page: the answer when there is one, and else, or after Enter, how
//! it went, in lines that a person would tell it in.

use super::SMALL;
use super::boxes::{self, Edge, FRAME, boxed};
use super::draw::heading;
use super::list::{Block, What};
use super::side::{self, at_most, once};
use super::state::{Act, Bound, Term};
use super::world::{Did, Job, Kind, Moment, Step, seconds, took};
use crate::look::{Line, Mark, Tone, clock, count, cut, day, pad, width};

/// The width of `You asked`.
const LABEL: usize = 10;
/// Words in longer lines are hard to read.
const READABLE: usize = 110;
/// A part of the story that took so long says how long.
const LONG: i64 = 20 * 60;
/// How many steps of a part are named.
const MOST: usize = 8;

pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let Some(job) = term.page.as_ref().and_then(|key| term.world.job(key)).cloned() else {
        return (Vec::new(), 0);
    };
    if job.has_answer() && !term.is_on_steps {
        return (super::answer::draw(term, &job, out), 0);
    }
    top(term, &job, out);
    let steps = Line::new().grey(&count(job.own().count(), "step", "steps"));
    let is_small = term.columns < SMALL;
    let mut blocks = Vec::new();
    if is_small {
        blocks.push(Block::plain(heading("How it went", steps.clone(), term.list_width(false))));
    }
    blocks.extend(story(term, &job, term.list_width(!is_small)));
    let title = (!is_small).then(|| (Line::new().bold("How it went"), steps));
    let below = term.list(&blocks, title, out);
    (keys(term, &job), below)
}

/// The job itself in a box: what was asked, and what came back.
fn top(term: &Term, job: &Job, out: &mut Vec<Line>) {
    let w = term.columns.saturating_sub(2);
    let is_small = term.columns < SMALL;
    let label = if is_small { 0 } else { LABEL };
    let room = w.saturating_sub(FRAME + label);
    let narrow = room.min(READABLE);
    let plain = |line: &String| Line::new().plain(line);
    let bold = |line: &String| Line::new().bold(line);
    let mut body = Vec::new();
    let mut put = |name: &str, lines: Vec<Line>| {
        for (at, line) in lines.into_iter().enumerate() {
            let name = if at == 0 { name } else { "" };
            let name = if is_small { String::new() } else { pad(name, label) };
            body.push(Line::new().grey(&name).then(line));
        }
    };
    let is_named = !job.more.is_empty();
    let (name, asked) = match (is_named, job.is_relayed) {
        (false, _) => ("It did", &job.ask),
        (true, false) => (job.asker(), &job.more),
        (true, true) => ("The job", &job.more),
    };
    put(name, at_most(asked, narrow, 3).iter().map(bold).collect());
    if job.waits.is_some() || job.is_open {
        let most = (term.rows / 4).max(4);
        put("It asks", at_most(&job.asks, room, most).iter().map(plain).collect());
    } else if job.works() {
        put("Now", vec![plain(&cut(&job.doing(), room))]);
    } else {
        let name = match (&*job.says, is_named) {
            ("", true) => "Its end",
            ("", false) => "",
            _ => "It says",
        };
        let outcome = job.outcome();
        // Enter came from the whole of it, and Esc goes back there.
        if !outcome.is_empty() {
            put(name, vec![plain(&cut(&outcome, room))]);
        }
    }
    match job.tests {
        Some((false, at)) => {
            let line = Line::new().mark(Mark::Partly);
            put("Tests", vec![line.plain(&format!(" the last run failed, {}", clock(at)))]);
        }
        Some((true, _)) => {
            put("Tests", vec![Line::new().mark(Mark::Done).plain(" the last run passed")]);
        }
        None => {}
    }

    let time = time(term, job, true);
    let right = if is_small { time } else { boxes::where_and(term, job, time) };
    let left = boxes::whose(term, job, w.saturating_sub(9 + right.width()));
    let note = if is_small { Line::new() } else { boxes::untouched(term, job) };
    let edge = if term.needs_person(job) { Edge::Needs } else { Edge::Calm };
    let size = (w, body.len() + 2);
    let lines = boxed((left, right), body, (boxes::counts(job, is_small), note), size, edge);
    out.push(Line::new());
    out.extend(lines.into_iter().map(|line| Line::new().plain(" ").then(line)));
}

/// `waits 4 min`, `done 12:55, after 5 h 31 min`
pub(super) fn time(term: &Term, job: &Job, is_long: bool) -> Line {
    let over = || {
        let Some(end) = job.ended else { return Line::new() };
        let when = match &*day(end, term.world.now) {
            "Today" => clock(end),
            "Yesterday" => format!("yesterday at {}", clock(end)),
            day => format!("on {day} at {}", clock(end)),
        };
        let how = if job.is_open || job.broke { "ended" } else { "done" };
        let after =
            if is_long { format!(", after {}", took(job.began, end)) } else { String::new() };
        Line::new().grey(&format!("{how} {when}{after}"))
    };
    boxes::time(term, job).unwrap_or_else(over)
}

fn story(term: &Term, job: &Job, w: usize) -> Vec<Block> {
    let mut blocks = Vec::new();
    for moment in &job.story {
        let what = What::Moment(job.key.clone(), moment.key.clone());
        let is_open = term.open.contains(&moment.key);
        let mut lines = vec![row(term, job, moment, w)];
        let has_steps = moment.steps.len() > 1;
        if is_open && !has_steps {
            lines.extend(under(term, &what, w));
        }
        let mut block = Block::new(moment.key.clone(), what, lines);
        block.is_first = matches!(moment.kind, Kind::Asks | Kind::Warn);
        blocks.push(block);
        if is_open && has_steps {
            blocks.extend(inside(term, job, moment, w));
        }
    }
    let has_landed = job.landing().is_some();
    if let Some(end) = job.ended.filter(|_| !has_landed && !job.is_open && !job.more.is_empty()) {
        let (says, is_good) = match (job.broke, &*job.says) {
            (true, _) => ("Stopped with an error", false),
            (_, "") => ("Ended without an answer", false),
            _ => ("Said it is done", term.doubt(job).is_none()),
        };
        let mark = if is_good { Mark::Done } else { Mark::Partly };
        let line = Line::new().grey(&clock(end)).plain("  ").mark(mark).plain(" ").plain(says);
        let (key, what) = (format!("end {}", job.key), What::End(job.key.clone()));
        let mut lines = vec![line];
        if term.open.contains(&key) {
            lines.extend(under(term, &what, w));
        }
        blocks.push(Block::new(key, what, lines));
    }
    blocks
}

/// What a wide window shows beside a line, in a small one below it.
pub(super) fn under(term: &Term, what: &What, w: usize) -> Vec<Line> {
    if term.is_wide() {
        return Vec::new();
    }
    let Some(side) = side::of(term, what, w.saturating_sub(11)) else { return Vec::new() };
    let first = side.verdict.plain("  ").then(side.when);
    let lines = std::iter::once(first).chain(side.lines);
    lines.map(|line| Line::new().plain("        ").frame("│").plain(" ").then(line)).collect()
}

/// `12:06    Ran the tests twice, both passed`
fn row(term: &Term, job: &Job, moment: &Moment, w: usize) -> Line {
    let steps: Vec<&Step> = job.steps_of(moment).collect();
    let is_stop = steps.iter().any(|step| step.is_stop());
    let backs: Vec<&Step> = steps.iter().copied().filter(|step| step.back.is_some()).collect();
    let can: Vec<&Step> = backs.iter().copied().filter(|step| step.can_come_back()).collect();
    let has_none = steps.iter().any(|step| step.no_copy.is_some());
    let mark = match boxes::sign(moment, &steps) {
        Some(mark) => mark,
        None if moment.now.is_some() && term.quiet_since(job).is_none() => Line::new().beat(),
        None => Line::new().plain(" "),
    };
    let line = Line::new();
    let until = if moment.now.is_some() { term.world.now } else { moment.to };
    let right = if is_stop {
        if term.columns < SMALL { line } else { line.red("stopped") }
    } else if !can.is_empty() {
        line.blue(&side::much(&can))
    } else if !backs.is_empty() {
        line.grey("put back")
    } else if has_none {
        line.tone(Tone::Amber, "no copy")
    } else if seconds(moment.at, until) >= LONG || moment.now.is_some() {
        line.grey(&took(moment.at, until))
    } else {
        line
    };
    let says = cut(&moment.says, w.saturating_sub(10 + right.width()));
    let is_quiet = moment.kind == Kind::Quiet
        && !(is_stop || !backs.is_empty() || has_none || moment.now.is_some());
    let since = term.since(&moment.key).filter(|since| since.as_millis() < 1500);
    let line = Line::new().grey(&clock(moment.at)).plain("  ").then(mark).plain(" ");
    let line =
        if is_quiet && since.is_none() { line.grey(&says) } else { line.new_since(since, &says) };
    line.beside(right, w)
}

/// The steps of a part, each once.
fn inside(term: &Term, job: &Job, moment: &Moment, w: usize) -> Vec<Block> {
    let all = once(job, moment);
    let edge = || Line::new().plain("        ").frame("│").plain(" ");
    let one = |(step, many): &(&Step, usize)| {
        let verb = match step.did {
            Did::Ran | Did::Home => "",
            Did::Read => "read ",
            Did::Wrote => "wrote ",
            Did::Removed => "removed ",
            Did::Called => "used ",
        };
        let room = w.saturating_sub(if *many > 1 { 16 } else { 11 } + width(verb));
        let right = match (many, step.failed) {
            (2.., _) => Line::new().grey(&format!("×{many}")),
            (_, Some(true)) => Line::new().grey("failed"),
            _ => Line::new(),
        };
        let line = edge().grey(verb).plain(&cut(step.brief(), room)).beside(right, w);
        let key = format!("{}/{}", moment.key, step.id);
        let what = What::Step(job.key.clone(), step.id.clone(), Some(moment.key.clone()));
        let mut lines = vec![line];
        if term.open.contains(&key) {
            lines.extend(under(term, &what, w));
        }
        Block::new(key, what, lines)
    };
    let mut blocks: Vec<Block> = all.iter().take(MOST).map(one).collect();
    if all.len() > MOST {
        let more = count(all.len() - MOST, "more", "more");
        blocks.push(Block::plain(edge().grey(&more)));
    }
    blocks
}

impl Term {
    /// Whether Enter shows more of this line of a page, in its place.
    pub(super) fn opens(&self, what: &What) -> bool {
        let steps = match what {
            What::Moment(job, key) => {
                let moment = self.world.job(job).and_then(|job| job.moment(key));
                moment.map_or(0, |moment| moment.steps.len())
            }
            _ => 1,
        };
        steps > 1 || !self.is_wide()
    }
}

fn keys(term: &Term, job: &Job) -> Vec<Bound> {
    let mut keys = vec![("↑↓", "move".to_owned(), Act::Arrows)];
    let mut one = None;
    if let Some((key, what)) = &term.me {
        let steps: Vec<&Step> = match what {
            What::Moment(_, key) => {
                job.moment(key).map(|moment| job.steps_of(moment).collect()).unwrap_or_default()
            }
            What::Step(_, step, _) => job.step(step).into_iter().collect(),
            What::Job(_) | What::End(_) => Vec::new(),
        };
        if term.opens(what) {
            let shows = if steps.len() > 1 { "show steps" } else { "show it" };
            let says = if term.open.contains(key) { "close" } else { shows };
            keys.push(("⏎", says.to_owned(), Act::Enter));
        }
        keys.extend(steps.first().and_then(|step| Term::copy_key(step)));
        let backs: Vec<&Step> = steps.into_iter().filter(|step| step.back.is_some()).collect();
        let can: Vec<&Step> = backs.iter().copied().filter(|step| step.can_come_back()).collect();
        one = Term::undo_key(job, if can.is_empty() { &backs } else { &can }, true);
    }
    keys.extend(one.or_else(|| Term::undo_key(job, &job.backs(), false)));
    keys.extend(term.close_key(job));
    keys.extend(its_jobs(term, job));
    let to = if job.has_answer() { "its answer" } else { "back" };
    keys.push(("esc", to.to_owned(), Act::Back));
    keys
}

/// The arrows to the other jobs of its session.
pub(super) fn its_jobs(term: &Term, job: &Job) -> Option<Bound> {
    let all = term.world.siblings(job);
    let at = all.iter().position(|one| one.key == job.key)? + 1;
    let says = || format!("its jobs, {at} of {}", all.len());
    (all.len() > 1).then(|| ("←→", says(), Act::Arrows))
}
