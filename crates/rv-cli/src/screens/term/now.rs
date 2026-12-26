//! Now: who needs the person, what is being worked on, and what is done
//! today.

use super::SMALL;
use super::draw::heading;
use super::list::{Block, What};
use super::state::{Act, Bound, Tab, Term};
use super::world::{Doubt, Job, files, files_in, seconds, took};
use crate::look::{self, Line, Mark, Tone, clock, count, cut, day, pad, width};

/// A job whose last tests failed stays on top for so long.
const DAY: i64 = 24 * 60 * 60;

impl Term {
    pub(super) fn is_near(&self, job: &Job) -> bool {
        job.ended.is_none_or(|end| seconds(end, self.world.now) < DAY)
    }
}

pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let world = &term.world;
    let mut needs: Vec<&Job> = Vec::new();
    let (mut working, mut done): (Vec<&Job>, Vec<&Job>) = (Vec::new(), Vec::new());
    for job in &world.jobs {
        if term.needs_person(job) && term.is_near(job) {
            needs.push(job);
        } else if job.works() {
            working.push(job);
        } else if job.is_of_today(world.now) {
            done.push(job);
        }
    }
    // Who waits longest comes first, then the newest doubt.
    needs.sort_by_key(|job| (job.waits.is_none(), job.waits, std::cmp::Reverse(job.ended)));
    working.sort_by_key(|job| std::cmp::Reverse(job.began));
    done.sort_by_key(|job| std::cmp::Reverse(job.ended));
    says(term, &needs, working.len(), out);

    let w = term.list_width();
    let mut blocks: Vec<Block> = Vec::new();
    for (title, jobs) in [("Needs you", &needs), ("Working", &working), ("Done today", &done)] {
        if jobs.is_empty() {
            continue;
        }
        if !blocks.is_empty() {
            blocks.push(Block::plain(Line::new()));
        }
        blocks.push(Block::plain(heading(title, Line::new(), w)));
        blocks.extend(
            jobs.iter().map(|job| {
                Block::new(job.key.clone(), What::Job(job.key.clone()), row(term, job, w))
            }),
        );
    }
    if blocks.is_empty() {
        let says = "Nothing yet today. rv shows each job here as soon as you give an agent one.";
        let lines = super::draw::wrap(says, w).into_iter();
        blocks.extend(lines.map(|line| Block::plain(Line::new().grey(&line))));
    }
    let below = term.list(&blocks, out);
    (keys(term), below)
}

fn keys(term: &Term) -> Vec<Bound> {
    let mut keys = vec![("↑↓", "move".to_owned(), Act::Arrows)];
    let picked = term.me.as_ref().and_then(|(_, what)| term.world.job(what.job()));
    if let Some(job) = picked {
        keys.push(("⏎", "open".to_owned(), Act::Enter));
        keys.extend(Term::undo_key(job, &job.backs(), false));
        if term.doubt(job).is_some() {
            keys.push(("x", "seen it".to_owned(), Act::Seen(job.key.clone())));
        }
        if let Some(open) = job.open_box.as_ref().filter(|_| job.works()) {
            let shows = Act::Do(super::state::Deed::Browser(open.clone()));
            keys.push(("b", "its browser".to_owned(), shows));
        }
    }
    keys.push(("n", "new job".to_owned(), Act::New));
    keys.push(("⇥", "log".to_owned(), Act::Go(Tab::Log)));
    keys.push(("?", "keys".to_owned(), Act::Help));
    keys
}

/// The sentence on top, and what came of the time since the person looked.
fn says(term: &Term, needs: &[&Job], working: usize, out: &mut Vec<Line>) {
    let world = &term.world;
    let is_small = term.columns < SMALL;
    let waiting: Vec<&&Job> = needs.iter().filter(|job| job.waits.is_some()).collect();
    let first = match (&world.needs, &*waiting) {
        (Some(needs), _) => format!("{} needs you.", needs.who),
        (None, [one]) => format!("{} waits for you.", one.who),
        (None, [_, _, ..]) => format!("{} agents wait for you.", look::number(waiting.len())),
        (None, []) => match needs.len() {
            0 => "Nothing needs you.".to_owned(),
            1 => "One job needs a look.".to_owned(),
            many => format!("{} jobs need a look.", look::number(many)),
        },
    };
    let rest = match working {
        0 => "Nothing is running.".to_owned(),
        many if is_small => format!("{} working.", look::number(many)),
        1 => "One agent is working.".to_owned(),
        many => format!("{} agents are working.", look::number(many)),
    };
    let is_calm = needs.is_empty() && world.needs.is_none();
    let mark = if is_calm { Mark::Done } else { Mark::Partly };
    let top = Line::new().plain(" ").mark(mark).plain(" ").bold(&first).plain(" ").plain(&rest);
    out.extend([Line::new(), top, Line::new().plain("   ").grey(&since(term, is_small))]);
    let w = term.columns.saturating_sub(4);
    if let Some(deaf) = &world.deaf {
        let lines = super::draw::wrap(deaf, w);
        out.extend(lines.iter().map(|line| Line::new().plain("   ").grey(line)));
    }
    out.push(Line::new());
    let Some(needs) = &world.needs else { return };
    let bar = || Line::new().plain(" ").bar(Tone::Amber).plain(" ");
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
}

/// `Since you last looked at 08:40, 4 jobs are done and rv stopped 1 command.`
fn since(term: &Term, is_small: bool) -> String {
    let world = &term.world;
    let is_new = |at| match term.looked {
        Some(looked) => at > looked,
        None => day(at, world.now) == "Today",
    };
    let done = world.jobs.iter().filter(|job| job.ended.is_some_and(is_new)).count();
    let stops = world.jobs.iter().flat_map(Job::stops).filter(|step| is_new(step.at)).count();
    let when = term.looked.map(|looked| match &*day(looked, world.now) {
        "Today" => clock(looked),
        "Yesterday" => format!("{} yesterday", clock(looked)),
        day => format!("{} on {day}", clock(looked)),
    });
    let jobs = format!("{} done", count(done, "job is", "jobs are"));
    let stopped = format!("rv stopped {}", count(stops, "command", "commands"));
    match when {
        Some(when) if done + stops == 0 => format!("Nothing new since you last looked at {when}."),
        None if done + stops == 0 => "Nothing is done yet today.".to_owned(),
        Some(when) if is_small => format!("Since {when}: {done} done, {stops} stopped."),
        None if is_small => format!("Today: {done} done, {stops} stopped."),
        Some(when) => format!("Since you last looked at {when}, {jobs} and {stopped}."),
        None => format!("Today {jobs} and {stopped}."),
    }
}

/// How wide the names of the agents and of their folders are.
pub(super) fn columns(term: &Term) -> (usize, usize) {
    let widest = |of: fn(&Job) -> &str| {
        term.world.jobs.iter().map(|job| width(of(job)) + 1).max().unwrap_or(0)
    };
    (widest(|job| &job.who).clamp(10, 12), widest(|job| &job.place).clamp(8, 16))
}

/// `Claude    ~/shop  `
pub(super) fn whose(term: &Term, job: &Job) -> (String, String) {
    let (who, place) = columns(term);
    (pad(&job.who, who), pad(&super::brief::tail(&job.place, place - 1), place))
}

pub(super) fn mark(term: &Term, job: &Job) -> Line {
    if term.needs_person(job) {
        Line::new().mark(Mark::Partly)
    } else if job.works() {
        Line::new().beat()
    } else {
        Line::new().mark(Mark::Done)
    }
}

/// A job in two lines: what the person asked, and where it stands.
fn row(term: &Term, job: &Job, w: usize) -> Vec<Line> {
    let now = term.world.now;
    let is_small = term.columns < SMALL;
    let when = match (job.waits, job.ended) {
        (Some(waits), _) => Line::new().tone(Tone::Amber, &format!("waits {}", took(waits, now))),
        (None, None) => Line::new().grey(&took(job.began, now)),
        (None, Some(end)) => Line::new().grey(&clock(end)),
    };
    let right = if is_small {
        when
    } else {
        let (who, place) = whose(term, job);
        let gap = 13_usize.saturating_sub(when.width());
        Line::new().grey(&who).grey(&place).plain(&" ".repeat(gap)).then(when)
    };
    let name = cut(&job.ask, w.saturating_sub(4 + right.width()));
    let line = mark(term, job).plain("  ");
    let line = match term.just_ended(job) {
        Some(since) => line.shimmer(since, &name),
        None => line.bold(&name),
    };
    let first = line.beside(right, w);

    let (stops, can) = (job.stops().count(), job.can_come_back());
    let mut bits = Line::new();
    if stops > 0 {
        bits = bits.mark(Mark::Stopped).red(&format!(" {stops}"));
    }
    if can || job.backs().iter().any(|_| !job.is_undone()) {
        let gap = if stops > 0 { "  " } else { "" };
        bits = bits.plain(gap);
        bits = if can {
            bits.mark(Mark::Kept).blue(&format!(" {}", files_in(&job.backs())))
        } else {
            bits.grey("put back")
        };
    }
    let lead = if is_small { format!("{} · ", job.who) } else { String::new() };
    let taken = 3 + width(&lead) + bits.width() + usize::from(bits.width() > 0);
    let room = w.saturating_sub(taken);
    let line = Line::new().plain("   ").grey(&lead);
    let line = match (job.waits, term.doubt(job)) {
        (Some(_), _) => line.plain(&cut(&job.asks, room)),
        (None, Some(Doubt::TestsFailed)) => {
            line.plain(&cut("Says it is done, but its last tests failed.", room))
        }
        (None, Some(Doubt::Broke)) => line.plain(&cut("It stopped with an error.", room)),
        (None, None) => line.grey(&cut(&stands(job), room)),
    };
    vec![first, line.beside(bits, w)]
}

/// Where a job stands, when nobody has to look at it.
fn stands(job: &Job) -> String {
    if job.works() {
        let mut says = job.doing();
        match job.files.len() {
            0 if job.left_all_as_it_was() => says.push_str(" · nothing changed yet"),
            0 => {}
            many => says.push_str(&format!(" · {} changed", files(many))),
        }
        if job.commits > 0 {
            says.push_str(&format!(" · {}", count(job.commits, "commit", "commits")));
        }
        return says;
    }
    match (job.is_undone(), &*job.says, job.files.len()) {
        (true, ..) => "put back, as it was before".to_owned(),
        (_, "", 0) if job.more.is_empty() => count(job.own().count(), "step", "steps"),
        (_, "", many) if job.more.is_empty() => format!("{} changed", files(many)),
        (_, "", _) => "It ended without an answer.".to_owned(),
        (_, says, _) => says.to_owned(),
    }
}
