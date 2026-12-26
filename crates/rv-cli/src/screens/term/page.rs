//! A job's page: the answer first, what rv saw itself, and then how it went,
//! in lines that a person would tell it in.

use super::SMALL;
use super::draw::{heading, wrap};
use super::list::{Block, What};
use super::now::mark;
use super::side::{self, at_most, once, saw};
use super::state::{Act, Bound, Term};
use super::world::{Did, Job, Kind, Moment, Step, files, seconds, took};
use crate::look::{Line, Mark, Tone, clock, count, cut, day, pad, width};

/// The width of `It says` and `rv saw`.
const LABEL: usize = 11;
/// A part of the story that took so long says how long.
const LONG: i64 = 20 * 60;
/// How many steps of a part are named.
const MOST: usize = 8;

pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let Some(job) = term.page.as_ref().and_then(|key| term.world.job(key)).cloned() else {
        return (Vec::new(), 0);
    };
    top(term, &job, out);
    let blocks = story(term, &job);
    let below = term.list(&blocks, out);
    (keys(term, &job), below)
}

fn top(term: &Term, job: &Job, out: &mut Vec<Line>) {
    let w = term.columns.saturating_sub(2);
    let is_small = term.columns < SMALL;
    out.push(Line::new());
    let line = Line::new().plain(" ").then(mark(term, job)).plain(" ");
    out.push(line.bold(&cut(&job.ask, w.saturating_sub(3))));
    let now = term.world.now;
    let state = match (job.waits, job.ended) {
        (Some(waits), _) => format!("Waits for you since {}.", clock(waits)),
        (None, None) => format!("Working for {}, {}.", took(job.began, now), job.doing()),
        (None, Some(_)) if job.is_undone() => "Its files went back again.".to_owned(),
        (None, Some(end)) => {
            let when = match &*day(end, now) {
                "Today" => format!("at {}", clock(end)),
                "Yesterday" => format!("yesterday at {}", clock(end)),
                day => format!("on {day} at {}", clock(end)),
            };
            let how = match (job.broke, &*job.says) {
                (true, _) => "Stopped with an error",
                (_, "") => "Ended",
                _ => "Done",
            };
            format!("{how} {when}, after {}.", took(job.began, end))
        }
    };
    let whose = format!("{} {}", job.who, job.place);
    let place = match (job.in_box, job.open_box.is_some()) {
        (true, true) if !is_small => format!("in a box, your {} is as it was", term.computer),
        (true, _) => "in a box".to_owned(),
        (false, _) if is_small => String::new(),
        (false, _) => format!("right on your {}", term.computer),
    };
    if is_small {
        let place = if place.is_empty() { place } else { format!(", {place}") };
        out.extend(
            wrap(&state, w.saturating_sub(3))
                .iter()
                .map(|line| Line::new().plain("   ").plain(line)),
        );
        out.push(Line::new().plain("   ").grey(&format!("{whose}{place}")));
    } else {
        let line = Line::new().plain("   ").plain(&state).plain(" ");
        out.push(line.grey(&format!("{whose}, {place}")));
    }
    out.push(Line::new());

    let label = if is_small { 0 } else { LABEL };
    let room = w.saturating_sub(3 + label);
    let mut put = |name: &str, lines: Vec<Line>| {
        for (at, line) in lines.into_iter().enumerate() {
            let name = if at == 0 { name } else { "" };
            let name = if is_small { String::new() } else { pad(name, label) };
            out.push(Line::new().plain("   ").grey(&name).then(line));
        }
    };
    // The whole of a long answer is beside `Said it is done`.
    let most = (term.rows / 4).max(4);
    if job.waits.is_some() {
        let lines = at_most(&job.asks, room, most);
        put("It asks", lines.iter().map(|line| Line::new().bold(line)).collect());
    } else if !job.works() && !job.says.is_empty() {
        let room = if term.is_wide() { room.min(100) } else { room };
        let lines = at_most(&job.says, room, most);
        put("It says", lines.iter().map(|line| Line::new().plain(line)).collect());
    }
    put("rv saw", facts(job, room));
    out.push(Line::new());
}

/// What rv saw, one beside the other.
fn facts(job: &Job, w: usize) -> Vec<Line> {
    let mut facts = saw(job, w);
    // The stops are counted here: they stand in the story.
    facts.retain(|fact| !fact.text().starts_with('✕'));
    let stops = job.stops().count();
    if stops > 0 {
        facts.push(Line::new().mark(Mark::Stopped).plain(&format!(" {stops} stopped")));
    }
    if !job.files.is_empty() {
        facts.retain(|fact| !fact.text().ends_with(" changed"));
        let sum =
            job.files.iter().fold((0, 0), |all, one| (all.0 + one.added, all.1 + one.removed));
        let line = Line::new().plain(&files(job.files.len()));
        facts.push(if sum == (0, 0) {
            line
        } else {
            let line = line.plain(" ").green(&format!("+{}", sum.0));
            line.plain(" ").red(&format!("−{}", sum.1))
        });
    }
    let mut lines: Vec<Line> = Vec::new();
    for fact in facts {
        match lines.last_mut() {
            Some(last) if last.width() + 3 + fact.width() <= w => {
                *last = std::mem::take(last).plain("   ").then(fact);
            }
            _ => lines.push(fact),
        }
    }
    lines
}

fn story(term: &Term, job: &Job) -> Vec<Block> {
    let w = term.list_width();
    let steps = count(job.own().count(), "step", "steps");
    let mut blocks = vec![Block::plain(heading("How it went", Line::new().grey(&steps), w))];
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
    if let Some(end) = job.ended.filter(|_| !has_landed && !job.more.is_empty()) {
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
    let lines = side::of(term, what, w.saturating_sub(11)).into_iter();
    lines.map(|line| Line::new().plain("        ").frame("│").plain(" ").then(line)).collect()
}

/// `12:06    Ran the tests twice, both passed`
fn row(term: &Term, job: &Job, moment: &Moment, w: usize) -> Line {
    let steps: Vec<&Step> = job.steps_of(moment).collect();
    let is_stop = steps.iter().any(|step| step.is_stop());
    let backs: Vec<&Step> = steps.iter().copied().filter(|step| step.back.is_some()).collect();
    let can: Vec<&Step> = backs.iter().copied().filter(|step| step.can_come_back()).collect();
    let has_none = steps.iter().any(|step| step.no_copy.is_some());
    let line = Line::new();
    let mark = match moment.kind {
        _ if is_stop => line.mark(Mark::Stopped),
        _ if !can.is_empty() => line.mark(Mark::Kept),
        _ if !backs.is_empty() => line.grey_mark(Mark::Kept),
        _ if has_none => line.mark(Mark::Partly),
        Kind::Warn | Kind::Asks => line.mark(Mark::Partly),
        Kind::Good => line.mark(Mark::Done),
        _ if moment.now.is_some() => line.beat(),
        Kind::Quiet | Kind::Home => line.plain(" "),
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
    let all = term.world.siblings(job);
    if all.len() > 1 {
        let at = all.iter().position(|one| one.key == job.key).unwrap_or(0) + 1;
        keys.push(("←→", format!("its jobs, {at} of {}", all.len()), Act::Arrows));
    }
    keys.push(("esc", "back".to_owned(), Act::Back));
    keys
}
