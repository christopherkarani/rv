//! One made-up day: the one of the mockup, from `tests/pictures/term/day.json`.
//! Times in it are seconds since midnight.

use std::path::Path;

use jiff::civil::date;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use serde::Deserialize;

use super::super::world::{Back, Changed, Did, Job, Kind, Moment, Step, Stopped, World};

#[derive(Deserialize)]
struct MadeJob {
    key: String,
    session: String,
    who: String,
    place: String,
    in_box: bool,
    began: i64,
    ended: Option<i64>,
    ask: String,
    more: String,
    also: String,
    by_another: bool,
    says: String,
    answer: String,
    is_open: bool,
    still: Option<i64>,
    waits: Option<i64>,
    asks: String,
    keys: Vec<String>,
    files: Vec<(String, usize, usize)>,
    tests: Option<bool>,
    tested: i64,
    commits: usize,
    pushes: usize,
    home: Option<String>,
    undone: bool,
    story: Vec<MadeMoment>,
}

#[derive(Deserialize)]
struct MadeMoment {
    key: String,
    at: i64,
    to: i64,
    says: String,
    now: Option<String>,
    kind: String,
    steps: Vec<MadeStep>,
}

#[derive(Deserialize)]
struct MadeStep {
    at: i64,
    did: String,
    what: String,
    stop: Option<[String; 4]>,
    part: Option<String>,
    back: Option<String>,
    thing: Option<String>,
    failed: bool,
    lines: Option<(usize, usize)>,
}

pub(in super::super) fn at(seconds: i64) -> Timestamp {
    let midnight = date(2026, 6, 10).at(0, 0, 0, 0);
    TimeZone::system().to_timestamp(midnight).unwrap() + SignedDuration::from_secs(seconds)
}

pub(in super::super) fn clock(hours: i64, minutes: i64) -> Timestamp {
    at(hours * 3600 + minutes * 60)
}

fn changed((path, added, removed): (String, usize, usize)) -> Changed {
    Changed { path, added, removed }
}

fn number(text: &str) -> Option<usize> {
    text.split(' ').next()?.parse().ok()
}

/// A step that did nothing special.
pub(in super::super) fn step(id: &str, at: Timestamp, did: Did, what: &str) -> Step {
    Step {
        id: id.to_owned(),
        call: None,
        at,
        until: None,
        did,
        what: what.to_owned(),
        stop: None,
        back: None,
        no_copy: None,
        failed: Some(false),
        tests: None,
        changes: Vec::new(),
        known: std::sync::Arc::default(),
    }
}

fn back(id: &str, much: String, names: Vec<String>, undone: bool) -> Back {
    let files = number(&much);
    Back { copy: format!("copy {id}"), much, files, names, undone, missing: String::new() }
}

impl MadeStep {
    fn step(self, id: &str) -> Step {
        let did = match &*self.did {
            "ran" => Did::Ran,
            "read" => Did::Read,
            _ => Did::Wrote,
        };
        let changes =
            self.lines.map(|(added, removed)| changed((self.what.clone(), added, removed)));
        let part = self.part.unwrap_or_default();
        let stop =
            self.stop.map(|[harm, safer, note, rule]| Stopped { harm, safer, note, rule, part });
        let names = self.thing.unwrap_or_default();
        let names = names.split(" and ").map(str::to_owned).collect();
        Step {
            stop,
            back: self.back.map(|much| back(id, much, names, false)),
            failed: Some(self.failed),
            changes: changes.into_iter().collect(),
            ..step(id, at(self.at), did, &self.what)
        }
    }
}

impl MadeJob {
    fn job(self) -> Job {
        let last = self.story.last().map(|one| one.to);
        let files: Vec<Changed> = self.files.into_iter().map(changed).collect();
        let (mut steps, mut story) = (Vec::new(), Vec::new());
        for one in self.story {
            let first = steps.len();
            let kind = match &*one.kind {
                "warn" => Kind::Warn,
                "asks" => Kind::Asks,
                "good" => Kind::Good,
                "home" => Kind::Home,
                _ => Kind::Quiet,
            };
            for (at, made) in one.steps.into_iter().enumerate() {
                steps.push(made.step(&format!("{}-{at}", one.key)));
            }
            if kind == Kind::Home {
                let much = self.home.clone().unwrap_or_default();
                let home = step("home", at(one.at), Did::Home, &one.says);
                let back = back("home", much, Vec::new(), self.undone);
                steps.push(Step { back: Some(back), changes: files.clone(), ..home });
            }
            story.push(Moment {
                key: one.key,
                at: at(one.at),
                to: at(one.to),
                says: one.says,
                now: one.now,
                words: if kind == Kind::Asks { self.asks.clone() } else { String::new() },
                kind,
                steps: (first..steps.len()).collect(),
            });
        }
        Job {
            open_box: (self.in_box && self.ended.is_none()).then(|| self.key.clone()),
            key: self.key,
            session: self.session,
            who: self.who,
            place: self.place,
            project: None,
            in_box: self.in_box,
            began: at(self.began),
            ended: self.ended.map(at),
            ask: self.ask,
            more: self.more,
            is_relayed: self.by_another,
            says: self.says,
            answer: self.answer,
            is_open: self.is_open,
            waits: self.waits.map(at),
            asks: self.asks,
            also: self.also,
            last: at(self.still.or(last).unwrap_or(self.began)),
            broke: false,
            steps,
            story,
            files,
            keys: self.keys,
            key_uses: Vec::new(),
            sites: Vec::new(),
            tests: self.tests.map(|passed| (passed, at(self.tested))),
            commits: self.commits,
            pushes: self.pushes,
        }
    }
}

/// The day itself, more agents for a full window, and a day on which nobody
/// told rv what was asked.
#[derive(Deserialize)]
struct Made {
    day: Vec<MadeJob>,
    more: Vec<MadeJob>,
    open: Vec<MadeJob>,
    rough: Vec<MadeJob>,
}

fn made() -> Made {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/pictures/term/day.json");
    serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap()
}

pub(in super::super) fn world() -> World {
    of(made().day, clock(18, 47))
}

/// The same with three more agents at work.
pub(in super::super) fn full() -> World {
    let made = made();
    of(made.day.into_iter().chain(made.more).collect(), clock(18, 47))
}

/// The same with a job whose question nobody answered.
pub(in super::super) fn asked() -> World {
    let made = made();
    of(made.day.into_iter().chain(made.open).collect(), clock(18, 47))
}

pub(in super::super) fn rough() -> World {
    of(made().rough, clock(23, 12))
}

fn of(made: Vec<MadeJob>, now: Timestamp) -> World {
    let mut jobs: Vec<Job> = made.into_iter().map(MadeJob::job).collect();
    jobs.sort_by_key(|job| job.began);
    World { jobs, ..World::empty(now) }
}
