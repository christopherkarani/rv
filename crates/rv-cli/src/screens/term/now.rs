//! Now: a box for every agent. The ones that need the person come first, then
//! the ones at work, and below them what is done today.

use super::boxes::{self, FRAME, LEAST, SMALL_ONE};
use super::draw::heading;
use super::list::What;
use super::state::{Act, Bound, Deed, Tab, Term, View};
use super::world::{Job, seconds};
use super::{SMALL, draw::wrap};
use crate::look::{self, Line, Mark, clock, count, day};

/// A job whose last tests failed stays on top for so long.
const DAY: i64 = 24 * 60 * 60;
/// No box is higher.
const HIGHEST: usize = 15;
/// From here on the sentence has the news beside it.
const NEWS: usize = 100;

impl Term {
    pub(super) fn is_near(&self, job: &Job) -> bool {
        job.ended.is_none_or(|end| seconds(end, self.world.now) < DAY)
    }
}

/// The jobs in the order of their boxes, by their places in the world.
struct Jobs {
    needs: Vec<usize>,
    works: Vec<usize>,
    done: Vec<usize>,
}

impl Jobs {
    fn of(term: &Term) -> Self {
        let world = &term.world;
        let (mut needs, mut works, mut done) = (Vec::new(), Vec::new(), Vec::new());
        for (at, job) in world.jobs.iter().enumerate() {
            if term.needs_person(job) && term.is_near(job) {
                needs.push((job, at));
            } else if job.works() {
                works.push((job, at));
            } else if job.is_of_today(world.now) {
                done.push((job, at));
            }
        }
        // Who waits longest comes first, then the newest doubt.
        needs
            .sort_by_key(|(job, _)| (job.waits.is_none(), job.waits, std::cmp::Reverse(job.ended)));
        works.sort_by_key(|(job, _)| {
            (term.quiet_since(job).is_some(), std::cmp::Reverse(job.began))
        });
        done.sort_by_key(|(job, _)| std::cmp::Reverse(job.ended));
        let places = |all: Vec<(&Job, usize)>| all.into_iter().map(|(_, at)| at).collect();
        Self { needs: places(needs), works: places(works), done: places(done) }
    }
}

/// A row of boxes: its jobs, its first line, how many lines it has, and how
/// many lines above it belong to it.
struct Row {
    jobs: Vec<String>,
    y: usize,
    h: usize,
    lead: usize,
}

/// All that can be seen when the window is high enough.
#[derive(Default)]
struct Boxes {
    lines: Vec<Line>,
    rows: Vec<Row>,
}

impl Boxes {
    /// Puts boxes beside each other, so many in a row, below `lead` lines that
    /// belong to them.
    fn put(
        &mut self,
        jobs: &[&Job],
        per: usize,
        (w, h): (usize, usize),
        lead: usize,
        draw: impl Fn(&Job, usize) -> Vec<Line>,
    ) {
        let wide = (w + 1).saturating_sub(per) / per;
        // The last one takes what is left over.
        let last = w.saturating_sub((wide + 1) * (per - 1));
        let mut lead = lead;
        for some in jobs.chunks(per) {
            let drawn = some.iter().enumerate();
            let drawn: Vec<Vec<Line>> =
                drawn.map(|(at, job)| draw(job, if at + 1 == per { last } else { wide })).collect();
            let keys = some.iter().map(|job| job.key.clone()).collect();
            self.rows.push(Row { jobs: keys, y: self.lines.len(), h, lead });
            lead = 0;
            for number in 0..h {
                let mut line = Line::new();
                for (at, one) in drawn.iter().enumerate() {
                    let gap = if at > 0 { " " } else { "" };
                    line = line.plain(gap).then(one.get(number).cloned().unwrap_or_default());
                }
                self.lines.push(line);
            }
        }
    }
}

pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let jobs = Jobs::of(term);
    says(term, &jobs, out);
    let at = |places: &[usize]| -> Vec<&Job> {
        places.iter().filter_map(|at| term.world.jobs.get(*at)).collect()
    };
    let top = [at(&jobs.needs), at(&jobs.works)].concat();
    let done = at(&jobs.done);

    let all = || top.iter().chain(&done);
    let chosen = term.picked.get(&View::Now);
    let me = all().find(|job| Some(&job.key) == chosen).or_else(|| all().next());
    let me = me.map(|job| job.key.clone());
    let is_me = |job: &Job| Some(&job.key) == me.as_ref();

    let w = term.columns.saturating_sub(2);
    let is_small = term.columns < SMALL;
    let room = term.rows.saturating_sub(out.len() + 2);
    let mut boxes = Boxes::default();
    if let Some(needs) = &term.world.needs {
        boxes.lines.extend(boxes::notice(term, needs, w));
    }
    if top.is_empty() {
        boxes.lines.extend(boxes::new_job(term, w));
    } else {
        let per = match top.len() {
            _ if is_small => 1,
            1 => 1,
            3 if w >= 126 => 3,
            5.. => (w / 39).clamp(1, 3),
            _ => 2,
        };
        let below = if done.is_empty() { 0 } else { SMALL_ONE + 2 };
        let free = room.saturating_sub(boxes.lines.len() + below);
        let need = top.iter().map(|job| boxes::need(term, job)).max().unwrap_or(0);
        let h = need.min(HIGHEST).min(free / top.len().div_ceil(per)).max(LEAST);
        let is_alone = top.len() == 1;
        boxes.put(&top, per, (w, h), 0, |job, w| {
            boxes::live(term, job, (w, h), is_me(job), is_alone)
        });
    }
    if !done.is_empty() {
        let many = Line::new().grey(&count(done.len(), "job", "jobs"));
        boxes.lines.extend([Line::new(), heading("Done today", many, w)]);
        let per = if is_small { 1 } else { (w / (39 + FRAME)).max(2) };
        boxes.put(&done, per, (w, SMALL_ONE), 2, |job, w| boxes::over(term, job, w, is_me(job)));
    }

    let from = term.from.get(&View::Now).copied().unwrap_or(0);
    let from = scrolled(&boxes, me.as_ref(), from, room);
    let end = from + room;
    // Only whole boxes.
    let cut = boxes.rows.iter().find(|row| row.y + row.h > end);
    let cut = cut.map_or(end, |row| row.y - row.lead);
    let shown = boxes.lines.iter().take(cut.max(from)).skip(from);
    out.extend(shown.map(|line| Line::new().plain(" ").then(line.clone())));
    let below = boxes.rows.iter().filter(|row| row.y + row.h > end);
    let below = below.map(|row| row.jobs.len()).sum();

    term.from.insert(View::Now, from);
    term.grid = boxes.rows.into_iter().map(|row| row.jobs).collect();
    term.keys_of_lines = term.grid.concat();
    term.me = me.map(|key| (key.clone(), What::Job(key)));
    (keys(term), below)
}

/// How many lines are above the window, so that the picked box is in it.
fn scrolled(boxes: &Boxes, me: Option<&String>, from: usize, room: usize) -> usize {
    let is_mine = |row: &&Row| me.is_some_and(|me| row.jobs.contains(me));
    let Some(at) = boxes.rows.iter().position(|row| is_mine(&row)) else { return 0 };
    let Some(row) = boxes.rows.get(at).filter(|_| at > 0) else { return 0 };
    let mut from = from;
    if row.y < from {
        from = row.y - row.lead;
    }
    if row.y + row.h > from + room {
        // It begins with a whole box, too.
        let least = row.y + row.h - room;
        let begins = boxes.rows.iter().map(|row| row.y - row.lead).find(|y| *y >= least);
        from = begins.unwrap_or(least).min(row.y);
    }
    from
}

fn keys(term: &Term) -> Vec<Bound> {
    let arrows = if term.columns < SMALL { "↑↓" } else { "↑↓←→" };
    let mut keys = vec![(arrows, "move".to_owned(), Act::Arrows)];
    let picked = term.me.as_ref().and_then(|(_, what)| term.world.job(what.job()));
    if let Some(job) = picked {
        keys.push(("⏎", "open".to_owned(), Act::Enter));
        keys.extend(Term::undo_key(job, &job.backs(), false));
        if term.doubt(job).is_some() {
            keys.push(("x", "seen it".to_owned(), Act::Seen(job.key.clone())));
        }
        if let Some(open) = job.open_box.as_ref().filter(|_| job.works()) {
            let shows = Act::Do(Deed::Browser(open.clone()));
            keys.push(("b", "its browser".to_owned(), shows));
        }
        keys.extend(term.close_key(job));
    }
    keys.push(("n", "new job".to_owned(), Act::New));
    keys.push(("⇥", "log".to_owned(), Act::Go(Tab::Log)));
    keys.push(("?", "keys".to_owned(), Act::Help));
    keys
}

/// The sentence on top, and beside it what came since the person looked.
fn says(term: &Term, jobs: &Jobs, out: &mut Vec<Line>) {
    let world = &term.world;
    let of = |at: &usize| world.jobs.get(*at);
    let waiting: Vec<&Job> =
        jobs.needs.iter().filter_map(of).filter(|job| job.waits.is_some()).collect();
    let first = match (&world.needs, &*waiting) {
        (Some(needs), _) => format!("{} needs you.", needs.who),
        (None, [one]) => format!("{} waits for you.", one.who),
        (None, [_, _, ..]) => format!("{} agents wait for you.", look::number(waiting.len())),
        (None, []) => match jobs.needs.len() {
            0 => "Nothing needs you.".to_owned(),
            1 => "One job needs a look.".to_owned(),
            many => format!("{} jobs need a look.", look::number(many)),
        },
    };
    let quiet = jobs.works.iter().filter_map(of).filter(|job| term.quiet_since(job).is_some());
    let quiet = quiet.count();
    let agents = |many: usize, what: &str| match many {
        1 => format!("One agent is {what}."),
        many => format!("{} agents are {what}.", look::number(many)),
    };
    let rest = match jobs.works.len() - quiet {
        0 if quiet == 0 => "Nothing is running.".to_owned(),
        0 => agents(quiet, "quiet"),
        many if term.columns < SMALL => format!("{} working.", look::number(many)),
        many => agents(many, "working"),
    };
    let is_calm = jobs.needs.is_empty() && world.needs.is_none();
    let mark = if is_calm { Mark::Done } else { Mark::Partly };
    let top = Line::new().plain(" ").mark(mark).plain(" ").bold(&first).plain(" ").plain(&rest);
    let news = if term.columns < NEWS { Line::new() } else { Line::new().grey(&since(term)) };
    out.extend([Line::new(), top.beside(news, term.columns.saturating_sub(1))]);
    if let Some(deaf) = &world.deaf {
        let lines = wrap(deaf, term.columns.saturating_sub(4));
        out.extend(lines.iter().map(|line| Line::new().plain("   ").grey(line)));
    }
    out.push(Line::new());
}

/// `Since 08:40: 4 jobs done, 1 stopped`
fn since(term: &Term) -> String {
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
    match when {
        Some(when) if done + stops == 0 => format!("Nothing new since {when}"),
        None if done + stops == 0 => "Nothing is done yet today".to_owned(),
        when => {
            let when = when.map_or_else(|| "Today".to_owned(), |when| format!("Since {when}"));
            format!("{when}: {} done, {stops} stopped", count(done, "job", "jobs"))
        }
    }
}
