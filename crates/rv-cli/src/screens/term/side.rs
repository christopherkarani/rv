//! What there is to know about one line of a list: in a box beside it in a
//! wide window, and under it in a small one.

use super::boxes::{Edge, FRAME, boxed, can_come_back};
use super::draw::{lines_of, wrap};
use super::list::What;
use super::state::Term;
use super::world::{
    Changed, Did, Job, Kind, Moment, Step, files, files_in, much_of, seconds, took,
};
use super::{brief, markdown, story};
use crate::look::{Line, Mark, Tone, clock, count, cut, plain};

const ONLY_THE_BOX_KNOWS: &str = "rv in the box stopped it, and only the box knows why.";
pub(super) const WAS_CLOSED: &str = "Its window was closed before you answered.";
pub(super) const ITS_WINDOW: &str = "Answer in its own window.";

/// So much of an answer stands beside the log.
const BEGINNING: usize = 9;

/// What it is about, when that was, and all there is to say.
pub(super) struct Side {
    pub(super) verdict: Line,
    pub(super) when: Line,
    pub(super) lines: Vec<Line>,
}

impl Side {
    fn new(verdict: Line, when: &str) -> Self {
        Self { verdict, when: grey(when), lines: Vec::new() }
    }
}

/// The same in a box, for a wide window.
pub(super) fn beside(term: &Term, what: &What, (w, h): (usize, usize)) -> Vec<Line> {
    let Some(side) = of(term, what, w.saturating_sub(FRAME)) else {
        return boxed(Default::default(), Vec::new(), Default::default(), (w, h), Edge::Calm);
    };
    let (mut lines, room) = (side.lines, h.saturating_sub(2));
    if lines.len() > room {
        lines.truncate(room.saturating_sub(1));
        lines.push(grey("…"));
    }
    boxed((side.verdict, side.when), lines, Default::default(), (w, h), Edge::Calm)
}

pub(super) fn of(term: &Term, what: &What, w: usize) -> Option<Side> {
    let job = term.world.job(what.job())?;
    Some(match what {
        What::Job(_) => of_job(term, job, w),
        What::Step(_, step, _) => of_step(term, job.step(step)?, w),
        What::Moment(_, key) => of_moment(term, job, job.moment(key)?, w),
        What::End(_) => {
            let mut side = Side::new(Line::new().bold("Done"), &job.ended.map(clock)?);
            side.lines = if job.answer.is_empty() {
                texts(&job.outcome(), w)
            } else {
                markdown::lines(&job.answer, w)
            };
            // All of it is on the page that Esc leads to.
            let most = term.rows.saturating_sub(15).max(1);
            if side.lines.len() > most {
                side.lines.truncate(most);
                side.lines.push(grey("…"));
            }
            side
        }
    })
}

fn grey(text: &str) -> Line {
    Line::new().grey(text)
}

fn texts(text: &str, w: usize) -> Vec<Line> {
    wrap(text, w).iter().map(|line| Line::new().plain(line)).collect()
}

/// The text in so many lines at most.
pub(super) fn at_most(text: &str, w: usize, most: usize) -> Vec<String> {
    let mut lines = wrap(text, w);
    if lines.len() > most {
        lines.truncate(most);
        if let Some(last) = lines.last_mut() {
            *last = cut(&format!("{last} …"), w);
        }
    }
    lines
}

fn plains(lines: &[String]) -> impl Iterator<Item = Line> {
    lines.iter().map(|line| Line::new().plain(line))
}

/// An empty line, unless there is one.
fn gap(out: &mut Vec<Line>) {
    if out.last().is_some_and(|last| last.width() > 0) {
        out.push(Line::new());
    }
}

/// All that the person asked, what came back, and what rv saw itself.
fn of_job(term: &Term, job: &Job, w: usize) -> Side {
    let line = Line::new();
    let verdict = if job.waits.is_some() {
        line.pill(Some(Tone::Amber), "WAITS FOR YOU")
    } else if term.doubt(job).is_some() {
        line.pill(Some(Tone::Amber), "LOOK AT THIS")
    } else if term.quiet_since(job).is_some() {
        line.bold("Quiet")
    } else if job.works() {
        line.bold("Working")
    } else if job.is_undone() {
        line.bold("Put back")
    } else if job.says.is_empty() && !job.more.is_empty() {
        line.bold("Over")
    } else {
        line.pill(Some(Tone::Green), "DONE")
    };
    let when = match job.ended {
        None => format!("since {}", clock(job.began)),
        Some(end) => took(job.began, end),
    };
    let mut side = Side::new(verdict, &when);
    let out = &mut side.lines;
    let (label, asked) =
        if job.more.is_empty() { ("It did", &job.ask) } else { (job.asker(), &job.more) };
    out.push(grey(label));
    out.extend(plains(&at_most(asked, w, 4)));
    gap(out);
    if job.waits.is_some() {
        out.push(grey("It asks"));
        out.extend(at_most(&job.asks, w, 8).iter().map(|line| Line::new().bold(line)));
        out.push(grey(ITS_WINDOW));
    } else if job.works() {
        out.push(grey("Now"));
        out.extend(plains(&at_most(&job.doing(), w, 3)));
    } else {
        if job.answer.is_empty() {
            let outcome = job.outcome();
            if !outcome.is_empty() {
                out.extend(plains(&at_most(&outcome, w, 5)));
            }
        } else {
            out.push(grey("It says"));
            let mut lines = markdown::lines(&job.answer, w);
            if lines.len() > BEGINNING {
                let more = lines.len() - (BEGINNING - 1);
                lines.truncate(BEGINNING - 1);
                lines.push(grey(&format!("⏎ {}", count(more, "more line", "more lines"))));
            }
            out.extend(lines);
        }
    }
    gap(out);
    out.push(grey("rv saw"));
    out.extend(saw(job, w));
    if !job.files.is_empty() {
        gap(out);
        let is_inside = job.open_box.is_some();
        out.push(grey(if is_inside { "Changed, in its box only" } else { "Changed" }));
        let most = if job.files.len() > 6 { 5 } else { 6 };
        out.extend(job.files.iter().take(most).map(|file| of_file(file, w)));
        if job.files.len() > most {
            out.push(grey(&count(job.files.len() - most, "more", "more")));
        }
    }
    side
}

pub(super) fn of_file(file: &Changed, w: usize) -> Line {
    let numbers = lines_of(file.added, file.removed);
    let room = w.saturating_sub((numbers.width() + 1).max(10));
    Line::new().plain(&cut(&brief::tail(&file.path, room), room)).beside(numbers, w)
}

/// The facts that rv knows by itself, whatever the agent says.
pub(super) fn saw(job: &Job, w: usize) -> Vec<Line> {
    let mut out = Vec::new();
    let marked = |mark: Mark, text: &str| Line::new().mark(mark).plain(" ").plain(text);
    match job.tests {
        Some((false, at)) => {
            out.push(marked(Mark::Partly, &format!("the last tests failed, {}", clock(at))));
        }
        Some((true, _)) => out.push(marked(Mark::Done, "the last tests passed")),
        None => {}
    }
    let mut lasts = Vec::new();
    if job.commits > 0 {
        lasts.push(count(job.commits, "commit", "commits"));
    }
    if job.pushes > 0 {
        lasts.push(count(job.pushes, "push", "pushes"));
    }
    if !lasts.is_empty() {
        out.push(marked(Mark::Done, &lasts.join(", ")));
    }
    let mut stops: Vec<&str> = job.stops().map(Step::part).collect();
    stops.dedup();
    let most = if stops.len() > 4 { 3 } else { 4 };
    out.extend(
        stops
            .iter()
            .take(most)
            .map(|stop| marked(Mark::Stopped, &cut(&plain(stop), w.saturating_sub(6)))),
    );
    if stops.len() > most {
        out.push(marked(Mark::Stopped, &count(stops.len() - most, "more", "more")));
    }
    let backs = job.backs();
    if !backs.is_empty() {
        out.push(if job.can_come_back() {
            marked(Mark::Kept, &can_come_back(&backs))
        } else {
            Line::new().grey_mark(Mark::Kept).grey(&format!(" {} put back", much_of(&backs)))
        });
    }
    if let [first, rest @ ..] = &*job.keys {
        let keys = if rest.is_empty() {
            format!("{first} key")
        } else {
            format!("{} keys", crate::look::and(&job.keys))
        };
        let from = if job.in_box { ", used from its box" } else { ", used" };
        let says = cut(&format!("{keys}{from}"), w.saturating_sub(2));
        out.push(Line::new().head(Tone::Grey).plain(" ").grey(&says));
    }
    if out.is_empty() {
        out.push(Line::new().plain(&match job.files.len() {
            0 if job.left_all_as_it_was() => "nothing changed".to_owned(),
            0 => count(job.own().count(), "step", "steps"),
            many => format!("{} changed", files(many)),
        }));
    }
    out
}

/// One step: all of it, and why.
fn of_step(term: &Term, step: &Step, w: usize) -> Side {
    const MOST: usize = 12;
    let line = Line::new();
    if step.did == Did::Home {
        let verdict = if step.is_undone() {
            line.bold("Put back")
        } else {
            line.pill(Some(Tone::Green), "CAME HOME")
        };
        let mut side = Side::new(verdict, &clock(step.at));
        side.lines.extend(step.changes.iter().map(|file| of_file(file, w)));
        side.lines.extend(changed_since(term, step, w));
        return side;
    }
    let verdict = match step.did {
        _ if step.is_stop() => line.pill(Some(Tone::Red), "STOPPED"),
        _ if step.is_undone() => line.bold("Put back"),
        _ if step.failed == Some(true) => line.bold("It failed"),
        Did::Ran | Did::Home => line.bold("It ran"),
        Did::Read => line.bold("Read"),
        Did::Wrote => line.bold("Wrote"),
        Did::Removed => line.bold("Removed"),
        Did::Called => line.bold("Used"),
    };
    let mut side = Side::new(verdict, &clock(step.at));
    let out = &mut side.lines;
    let all = at_most(&step.what, w, MOST);
    if let Some(stop) = &step.stop {
        out.extend(at_most(step.part(), w, MOST).iter().map(|line| Line::new().bold(line)));
        out.push(Line::new());
        let harm = if stop.harm.is_empty() { ONLY_THE_BOX_KNOWS } else { &stop.harm };
        out.extend(barred(Tone::Red, harm, w));
        if !stop.safer.is_empty() {
            out.extend([Line::new(), grey("Safer")]);
            out.extend(wrap(&stop.safer, w).iter().map(|line| Line::new().blue(line)));
            if !stop.note.is_empty() {
                out.extend(wrap(&stop.note, w).iter().map(|line| grey(line)));
            }
        }
        if step.part() != step.what {
            out.extend([Line::new(), grey("The whole command")]);
            out.extend(all.iter().map(|line| grey(line)));
        }
        return side;
    }
    if let Some(back) = &step.back {
        let line = Line::new();
        out.push(if back.undone {
            line.grey_mark(Mark::Kept).grey(&format!(" {} put back", back.much))
        } else {
            line.mark(Mark::Kept).blue(&format!(" {} can come back", back.much))
        });
        out.extend(texts(&back.thing(), w));
        out.extend(changed_since(term, step, w));
        if !back.missing.is_empty() {
            out.extend(barred(Tone::Amber, &back.missing, w));
        }
    } else if let Some(why) = step.no_copy {
        out.extend(barred(Tone::Amber, why, w));
    }
    if step.back.is_some() || step.no_copy.is_some() {
        let whole = if step.did == Did::Ran { "The whole command" } else { "The file" };
        out.extend([Line::new(), grey(whole)]);
        out.extend(all.iter().map(|line| grey(line)));
    } else if step.changes.is_empty() {
        out.extend(plains(&all));
    } else {
        out.extend(step.changes.iter().map(|file| of_file(file, w)));
    }
    side
}

/// `▌ Deletes your home folder.`
pub(super) fn barred(tone: Tone, text: &str, w: usize) -> Vec<Line> {
    let lines = wrap(text, w.saturating_sub(2));
    lines.iter().map(|line| Line::new().bar(tone).plain(" ").plain(line)).collect()
}

/// `▌ src/api.ts was changed after this.`
fn changed_since(term: &Term, step: &Step, w: usize) -> Vec<Line> {
    let since = step.back.as_ref().and_then(|back| term.world.since.get(&back.copy));
    let says = since.map(|since| format!("{} this.", since.says));
    says.map(|says| barred(Tone::Amber, &says, w)).unwrap_or_default()
}

/// The steps of a part of the story, the same ones once, with how many times.
pub(super) fn once<'a>(job: &'a Job, moment: &'a Moment) -> Vec<(&'a Step, usize)> {
    let mut all: Vec<(&Step, usize)> = Vec::new();
    for step in job.steps_of(moment) {
        match all.iter_mut().find(|(one, _)| one.is_like(step)) {
            Some((one, many)) => (*one, *many) = (step, *many + 1),
            None => all.push((step, 1)),
        }
    }
    all
}

fn of_moment(term: &Term, job: &Job, moment: &Moment, w: usize) -> Side {
    if let [one] = &*moment.steps
        && let Some(step) = job.steps.get(*one)
        && (step.is_stop()
            || step.back.is_some()
            || step.no_copy.is_some()
            || step.did == Did::Home)
    {
        return of_step(term, step, w);
    }
    let when = if seconds(moment.at, moment.to) > 90 {
        format!("{} to {}", clock(moment.at), clock(moment.to))
    } else {
        clock(moment.at)
    };
    let many = moment.steps.len();
    let says = match (moment.kind, many) {
        (Kind::Asks, _) => "It asks".to_owned(),
        (Kind::Good, 0) => "It asked".to_owned(),
        (_, 0) if moment.says.starts_with(story::ANOTHER) => "It was told".to_owned(),
        (_, 0) => "You said".to_owned(),
        _ if moment.says.starts_with("Wait") => "Waited".to_owned(),
        (_, many) => count(many, "step", "steps"),
    };
    let mut side = Side::new(Line::new().bold(&says), &when);
    let out = &mut side.lines;
    if many == 0 {
        let is_plain = moment.kind == Kind::Quiet;
        out.extend(
            wrap(&moment.words, w).iter().map(|line| {
                if is_plain { Line::new().plain(line) } else { Line::new().bold(line) }
            }),
        );
        if moment.kind == Kind::Asks {
            let how = if job.is_open { WAS_CLOSED } else { ITS_WINDOW };
            out.push(Line::new());
            out.extend(wrap(how, w).iter().map(|line| grey(line)));
        }
        return side;
    }
    let all = once(job, moment);
    let is = |did: Did| move |(step, _): &&(&Step, usize)| step.did == did;
    let wrote: Vec<Step> =
        all.iter().filter(is(Did::Wrote)).map(|(step, _)| (*step).clone()).collect();
    // A file that it wrote a few times stands here once.
    out.extend(super::jobs::changed(&wrote).iter().take(12).map(|file| of_file(file, w)));
    let ran: Vec<&(&Step, usize)> =
        all.iter().filter(|(step, _)| !matches!(step.did, Did::Wrote | Did::Read)).collect();
    // The first of them does not stick to the edge either.
    if out.is_empty() {
        out.push(Line::new());
    }
    for (step, many) in ran.iter().take(4) {
        gap(out);
        out.extend(plains(&at_most(&step.what, w, if ran.len() > 2 { 3 } else { 6 })));
        if *many > 1 {
            let failed = job.steps_of(moment).filter(|step| step.failed == Some(true)).count();
            let failed = match failed {
                0 => String::new(),
                _ if ran.len() > 1 => String::new(),
                failed => format!(", {failed} failed"),
            };
            out.push(grey(&format!("{many} times{failed}")));
        } else if step.failed == Some(true) {
            out.push(grey("it failed"));
        }
    }
    if ran.len() > 4 {
        out.extend([Line::new(), grey(&count(ran.len() - 4, "more command", "more commands"))]);
    }
    let read: Vec<&(&Step, usize)> = all.iter().filter(is(Did::Read)).collect();
    if !read.is_empty() {
        gap(out);
        let most = if ran.is_empty() { 9 } else { 4 };
        let name = |what: &str| cut(&brief::tail(what, w - 5), w - 5);
        out.extend(read.iter().take(most).map(|(step, _)| grey("read ").plain(&name(&step.what))));
        if read.len() > most {
            out.push(grey(&count(read.len() - most, "more file", "more files")));
        }
    }
    side
}

/// `310 files`, for the copies in a part of the story.
pub(super) fn much(steps: &[&Step]) -> String {
    if files_in(steps) == 0 { String::new() } else { much_of(steps) }
}
