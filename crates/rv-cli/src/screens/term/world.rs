//! What rv term knows: the jobs, each with its steps and the story they make.
//! Every screen reads it from here, and so does every number, so that no two
//! of them can disagree.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use super::story::{Deed, Does};
use super::{brief, jobs};
use crate::look::{self, day};
use jiff::Timestamp;

#[derive(Debug, Clone)]
pub(super) struct World {
    pub(super) now: Timestamp,
    /// The one that began first comes first.
    pub(super) jobs: Vec<Job>,
    pub(super) needs: Option<Needs>,
    /// What to do so that rv hears what the person asks, when an agent doesn't
    /// tell it yet.
    pub(super) deaf: Option<String>,
    /// For a copy: which of its files somebody changed since.
    pub(super) since: HashMap<String, Since>,
    pub(super) tally: OnceLock<Tally>,
}

/// An agent that the person has to do something for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Needs {
    pub(super) who: String,
    /// What to do.
    pub(super) todo: String,
    /// The part of it that is typed.
    pub(super) types: String,
    /// What is missing until then.
    pub(super) until: String,
}

/// `src/api.ts was changed after` and `Claude's command`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Since {
    pub(super) says: String,
    pub(super) what: String,
}

/// What a person asked an agent for, and all that came of it.
#[derive(Debug, Clone)]
pub(super) struct Job {
    pub(super) key: String,
    /// The jobs of one session have the same.
    pub(super) session: String,
    pub(super) who: String,
    /// `~/shop`
    pub(super) place: String,
    pub(super) project: Option<PathBuf>,
    pub(super) in_box: bool,
    /// The box that is still open.
    pub(super) open_box: Option<String>,
    pub(super) began: Timestamp,
    /// `None` while the agent works or waits.
    pub(super) ended: Option<Timestamp>,
    /// When rv heard of it last.
    pub(super) last: Timestamp,
    /// What the person asked, in one line. When rv does not know that, what
    /// came of the job.
    pub(super) ask: String,
    /// All that the person asked, or nothing.
    pub(super) more: String,
    /// The name was made of what it did, and this goes on with it.
    pub(super) also: String,
    /// Another agent asked for it, and not the person.
    pub(super) is_relayed: bool,
    /// The last thing the agent said about it, on one line.
    pub(super) says: String,
    /// The same as it wrote it, in Markdown.
    pub(super) answer: String,
    /// Since when it waits for the person, and for what.
    pub(super) waits: Option<Timestamp>,
    pub(super) asks: String,
    /// It ended, and nobody answered that.
    pub(super) is_open: bool,
    /// It ended with an error.
    pub(super) broke: bool,
    /// The oldest first.
    pub(super) steps: Vec<Step>,
    pub(super) story: Vec<Moment>,
    /// What it changed, as far as rv can tell.
    pub(super) files: Vec<Changed>,
    /// The keys it used, or was lent.
    pub(super) keys: Vec<String>,
    /// How often each key went to each host: `(key, host)`.
    pub(super) key_uses: Vec<((String, String), u32)>,
    /// The sites it reached through rv, and how often.
    pub(super) sites: Vec<(String, u32)>,
    /// Whether the last tests passed, and when that was.
    pub(super) tests: Option<(bool, Timestamp)>,
    pub(super) commits: usize,
    pub(super) pushes: usize,
}

/// A few steps that make one line of a job's story.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Moment {
    pub(super) key: String,
    pub(super) at: Timestamp,
    pub(super) to: Timestamp,
    pub(super) says: String,
    /// What the agent does now, when this is where it is.
    pub(super) now: Option<String>,
    pub(super) kind: Kind,
    /// By their places in the job.
    pub(super) steps: Vec<usize>,
    /// What was asked or said here, when it is about that.
    pub(super) words: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    Quiet,
    /// Something that lasts, such as a commit.
    Good,
    /// The last tests failed here.
    Warn,
    /// It waits for the person here.
    Asks,
    /// The box ended.
    Home,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Changed {
    pub(super) path: String,
    pub(super) added: usize,
    pub(super) removed: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(super) enum Did {
    Ran,
    Read,
    Wrote,
    Removed,
    /// A tool of a server.
    Called,
    /// The box ended, and this came home.
    Home,
}

#[derive(Debug, Clone)]
pub(super) struct Step {
    pub(super) id: String,
    /// The agent's own name for it.
    pub(super) call: Option<String>,
    pub(super) at: Timestamp,
    /// When it was over, if the agent said so.
    pub(super) until: Option<Timestamp>,
    pub(super) did: Did,
    /// The command, which can have several lines, or a path.
    pub(super) what: String,
    pub(super) stop: Option<Stopped>,
    pub(super) back: Option<Back>,
    /// Why there is no copy of what it took away.
    pub(super) no_copy: Option<&'static str>,
    pub(super) failed: Option<bool>,
    /// Whether the output said that tests passed.
    pub(super) tests: Option<bool>,
    /// The files that it wrote.
    pub(super) changes: Vec<Changed>,
    pub(super) known: Arc<Known>,
}

/// What rv worked out about a step. It stays the same while the step does, so
/// that no command is read twice.
#[derive(Debug, Default)]
pub(super) struct Known {
    pub(super) does: Does,
    /// Its short form, once somebody asked for it.
    said: OnceLock<String>,
}

impl From<Does> for Known {
    fn from(does: Does) -> Self {
        Self { does, said: OnceLock::new() }
    }
}

/// Why rv stopped it. Everything is empty when only the box knows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Stopped {
    pub(super) harm: String,
    pub(super) safer: String,
    pub(super) note: String,
    pub(super) rule: String,
    /// The part of the command that rv stopped it for.
    pub(super) part: String,
}

/// A copy that rv kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Back {
    /// What `rv undo` puts back now: the copy, or the undo of it.
    pub(super) copy: String,
    /// `14 files`, `a branch`
    pub(super) much: String,
    /// `None` when there is only something of git in it.
    pub(super) files: Option<usize>,
    /// What is in the copy, by name.
    pub(super) names: Vec<String>,
    /// It was put back, and that can be undone.
    pub(super) undone: bool,
    /// What is not in the copy.
    pub(super) missing: String,
}

impl Back {
    /// `src/redis.ts`, `.build-23 and coverage`
    pub(super) fn thing(&self) -> String {
        if self.names.is_empty() { self.much.clone() } else { named(&self.names) }
    }
}

/// The first names, and how many more there are.
pub(super) fn named(names: &[String]) -> String {
    match names {
        [first, second, rest @ ..] if rest.len() > 1 => {
            format!("{first}, {second} and {} more", rest.len())
        }
        some => look::and(some),
    }
}

impl Step {
    pub(super) const fn is_stop(&self) -> bool {
        self.stop.is_some()
    }

    /// It has a copy that can come back now.
    pub(super) fn can_come_back(&self) -> bool {
        self.back.as_ref().is_some_and(|back| !back.undone)
    }

    /// `rv undo` can do something with it, in one direction or the other.
    pub(super) fn can_be_turned(&self) -> bool {
        self.back.as_ref().is_some_and(|back| !back.copy.is_empty())
    }

    pub(super) fn is_undone(&self) -> bool {
        self.back.as_ref().is_some_and(|back| back.undone)
    }

    /// What it did, in the few words that fit a line. A short command is as it
    /// was typed.
    pub(super) fn brief(&self) -> &str {
        self.known.said.get_or_init(|| match self.did {
            Did::Ran => {
                let names = self.back.as_ref().map_or(&[][..], |back| &back.names);
                let short = brief::of(&self.what, names);
                let part = self.part();
                if short == self.what || part == self.what { short } else { brief::of(part, &[]) }
            }
            Did::Read | Did::Wrote | Did::Removed => brief::of_path(&self.what),
            Did::Called | Did::Home => self.what.clone(),
        })
    }

    /// What rv stopped, or all of it.
    pub(super) fn part(&self) -> &str {
        let part = self.stop.as_ref().map_or("", |stop| stop.part.trim());
        if part.is_empty() { &self.what } else { part }
    }

    /// The same thing as another step, but for numbers in it.
    pub(super) fn is_like(&self, other: &Self) -> bool {
        let is_quiet = |step: &Self| !step.is_stop() && step.back.is_none();
        let bare = |text: &str| -> String {
            let letters = text.chars().map(|c| if c.is_ascii_digit() { '0' } else { c });
            let mut out: Vec<char> = letters.collect();
            out.dedup_by(|a, b| *a == '0' && *b == '0');
            out.into_iter().collect()
        };
        is_quiet(self)
            && is_quiet(other)
            && self.did == other.did
            && (self.what == other.what
                || self.did == Did::Ran && bare(&self.what) == bare(&other.what))
    }

    pub(super) fn deed(&self) -> &Deed {
        &self.known.does.deed
    }

    /// It failed, and nothing behind it hides that.
    pub(super) fn has_failed(&self) -> bool {
        self.failed == Some(true) && self.known.does.tells
    }
}

/// Why a job that is over needs a look all the same.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Doubt {
    /// It asked something, and its window was closed.
    Unanswered,
    TestsFailed,
    Broke,
}

impl Job {
    pub(super) const fn works(&self) -> bool {
        self.ended.is_none()
    }

    /// The part of the story that a step is in.
    pub(super) fn moment_of(&self, id: &str) -> Option<String> {
        let at = self.steps.iter().position(|step| step.id == id)?;
        let moment = self.story.iter().find(|moment| moment.steps.contains(&at))?;
        Some(moment.key.clone())
    }

    pub(super) fn step(&self, id: &str) -> Option<&Step> {
        self.steps.iter().find(|step| step.id == id)
    }

    pub(super) fn moment(&self, key: &str) -> Option<&Moment> {
        self.story.iter().find(|moment| moment.key == key)
    }

    pub(super) fn steps_of<'a>(&'a self, moment: &'a Moment) -> impl Iterator<Item = &'a Step> {
        moment.steps.iter().filter_map(|at| self.steps.get(*at))
    }

    pub(super) fn landing(&self) -> Option<&Step> {
        self.steps.iter().rev().find(|step| step.did == Did::Home)
    }

    /// What the agent did itself.
    pub(super) fn own(&self) -> impl Iterator<Item = &Step> {
        self.steps.iter().filter(|step| step.did != Did::Home)
    }

    pub(super) fn stops(&self) -> impl Iterator<Item = &Step> {
        self.steps.iter().filter(|step| step.is_stop())
    }

    /// What `u` is about: everything that can come back, and when nothing is
    /// left of it, what came back.
    pub(super) fn backs(&self) -> Vec<&Step> {
        let of = |is_wanted: fn(&Step) -> bool| -> Vec<&Step> {
            self.steps.iter().filter(|step| is_wanted(step)).collect()
        };
        let can = of(Step::can_come_back);
        if can.is_empty() { of(Step::is_undone) } else { can }
    }

    pub(super) fn can_come_back(&self) -> bool {
        self.steps.iter().any(Step::can_come_back)
    }

    /// All that its box brought home went back again.
    pub(super) fn is_undone(&self) -> bool {
        self.landing().is_some_and(Step::is_undone)
    }

    /// Whether rv can say that nothing changed. Outside a box a command can
    /// change files that nobody tells rv of.
    pub(super) fn left_all_as_it_was(&self) -> bool {
        self.files.is_empty()
            && self.own().filter(|step| !step.is_stop()).all(|step| {
                step.back.is_none() && step.no_copy.is_none() && step.deed().only_looks()
            })
    }

    pub(super) fn doubt(&self) -> Option<Doubt> {
        match self.tests {
            _ if self.works() || self.is_undone() => None,
            _ if self.is_open => Some(Doubt::Unanswered),
            _ if self.broke => Some(Doubt::Broke),
            Some((false, _)) => Some(Doubt::TestsFailed),
            _ => None,
        }
    }

    /// `You asked`
    pub(super) const fn asker(&self) -> &'static str {
        if self.is_relayed { "Another Claude asked" } else { "You asked" }
    }

    /// Its page opens on what it said, and not on how it went.
    pub(super) fn has_answer(&self) -> bool {
        let is_told = self.ended.is_some() && !self.answer.is_empty();
        !self.more.is_empty() && (is_told || self.is_open || self.waits.is_some())
    }

    /// The answer without the question at its end, which has its own place.
    pub(super) fn findings(&self) -> &str {
        if self.waits.is_none() && !self.is_open {
            return &self.answer;
        }
        jobs::before(&self.answer, &self.asks)
    }

    /// What came of it, in a sentence: what the agent said, or how it ended.
    pub(super) fn outcome(&self) -> String {
        match (&*self.says, self.broke) {
            ("", true) => "It stopped with an error.".to_owned(),
            ("", false) if self.more.is_empty() => self.also.clone(),
            ("", false) => "It ended without an answer.".to_owned(),
            (says, _) => says.to_owned(),
        }
    }

    /// `measuring the page`
    pub(super) fn doing(&self) -> String {
        let last = self.story.last();
        last.and_then(|last| last.now.clone()).unwrap_or_else(|| match last {
            Some(last) => look::lower(&last.says),
            None => "beginning".to_owned(),
        })
    }

    /// The day it is told under: when it ended, and today while it works.
    pub(super) fn is_of_today(&self, now: Timestamp) -> bool {
        self.ended.is_none_or(|end| day(end, now) == "Today")
    }
}

/// How many files these copies hold. One without files counts as one thing.
pub(super) fn files_in(backs: &[&Step]) -> usize {
    backs.iter().filter_map(|step| step.back.as_ref()).map(|back| back.files.unwrap_or(1)).sum()
}

/// `311 files`, `a branch`
pub(super) fn much_of(backs: &[&Step]) -> String {
    let of = || backs.iter().filter_map(|step| step.back.as_ref());
    match backs {
        [_] if of().all(|back| back.files.is_none()) => {
            of().map(|back| back.much.clone()).collect()
        }
        _ if of().any(|back| back.files.is_none()) => {
            look::count(files_in(backs), "thing", "things")
        }
        _ => files(files_in(backs)),
    }
}

/// `188 ran · 2 stopped · 312 files can come back`, since midnight.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Tally {
    pub(super) ran: usize,
    pub(super) stopped: usize,
    /// How many files, and whether something else is among them.
    pub(super) back: usize,
    pub(super) is_mixed: bool,
}

impl Tally {
    /// `312 files`
    pub(super) fn much(self) -> String {
        if self.is_mixed { look::count(self.back, "thing", "things") } else { files(self.back) }
    }
}

impl World {
    /// The boxes that are still open, the one that began first first.
    pub(super) fn open_boxes(&self) -> Vec<String> {
        let mut all: Vec<String> = Vec::new();
        for id in self.jobs.iter().filter_map(|job| job.open_box.clone()) {
            if !all.contains(&id) {
                all.push(id);
            }
        }
        all
    }

    /// The jobs of an open box, the newest last.
    pub(super) fn jobs_of_box(&self, id: &str) -> Vec<&Job> {
        self.jobs.iter().filter(|job| job.open_box.as_deref() == Some(id)).collect()
    }

    /// Whether no later job of its box is known. Only that one says that the
    /// box is open, and closes it.
    pub(super) fn is_newest_of_box(&self, job: &Job) -> bool {
        let Some(id) = &job.open_box else { return false };
        self.jobs_of_box(id).iter().all(|other| other.began <= job.began)
    }

    /// Before anything is read.
    pub(super) fn empty(now: Timestamp) -> Self {
        Self {
            now,
            jobs: Vec::new(),
            needs: None,
            deaf: None,
            since: HashMap::new(),
            tally: OnceLock::new(),
        }
    }

    pub(super) fn tally(&self) -> Tally {
        *self.tally.get_or_init(|| self.counted())
    }

    fn counted(&self) -> Tally {
        let mut tally = Tally::default();
        let steps = self.jobs.iter().flat_map(|job| &job.steps);
        for step in steps.filter(|step| day(step.at, self.now) == "Today") {
            if step.is_stop() {
                tally.stopped += 1;
            } else if matches!(step.did, Did::Ran | Did::Read | Did::Wrote | Did::Removed) {
                tally.ran += 1;
            }
            if step.can_come_back() {
                tally.back += files_in(&[step]);
                tally.is_mixed |= step.back.as_ref().is_some_and(|back| back.files.is_none());
            }
        }
        tally
    }

    pub(super) fn job(&self, key: &str) -> Option<&Job> {
        self.jobs.iter().find(|job| job.key == key)
    }

    /// The copies of these steps, the newest first: what went last comes back
    /// first.
    pub(super) fn copies(&self, job: &str, steps: &[String]) -> Vec<String> {
        let Some(job) = self.job(job) else { return Vec::new() };
        let mut wanted: Vec<&Step> = steps.iter().filter_map(|id| job.step(id)).collect();
        wanted.sort_by_key(|step| std::cmp::Reverse(step.at));
        let backs = wanted.iter().filter_map(|step| step.back.as_ref());
        backs.map(|back| back.copy.clone()).filter(|copy| !copy.is_empty()).collect()
    }

    /// The jobs of the same session, in their order.
    pub(super) fn siblings(&self, job: &Job) -> Vec<&Job> {
        self.jobs.iter().filter(|one| one.session == job.session).collect()
    }
}

/// How many seconds lie between the two. A time in the future is now.
pub(super) fn seconds(from: Timestamp, to: Timestamp) -> i64 {
    to.duration_since(from).as_secs().max(0)
}

/// `40s`, `18 min`, `5 h 31 min`
pub(super) fn took(from: Timestamp, to: Timestamp) -> String {
    let seconds = seconds(from, to);
    // To the nearest minute.
    let minutes = (seconds + 30) / 60;
    match (seconds, minutes / 60, minutes % 60) {
        (0..60, ..) => format!("{}s", seconds.max(1)),
        (_, 0, minutes) => format!("{minutes} min"),
        (_, hours, 0) => format!("{hours} h"),
        (_, hours, minutes) => format!("{hours} h {minutes} min"),
    }
}

pub(super) fn files(number: usize) -> String {
    look::count(number, "file", "files")
}
