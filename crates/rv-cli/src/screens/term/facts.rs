//! From what lies on the disk to the agents that rv term shows.
//!
//! What a box says of itself is only ever shown: every id that leads to a
//! folder or to a copy comes from rv's own files out here.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{Host, Stop};
use rv_keys::known;
use rv_log::{Entry, Event, NotKept};
use rv_undo::Copy;

use super::super::{log, undo};
use super::now::came_home;
use super::world::{self, Back, Changed, Did, Needs, Run, Said, Since, Step, Stopped, World};
use crate::hook::project;
use crate::look::{self, agent, plain};

/// An agent outside a box that did nothing for so long is done.
const RESTS: i64 = 10 * 60;
/// After so long it is another piece of work, also in the same session.
const APART: i64 = 6 * 60 * 60;
/// Where a box has the project.
const INSIDE: &str = "/work/";

/// A box, as rv's own files tell of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct BoxFacts {
    pub(super) host: Host,
    pub(super) project: PathBuf,
    pub(super) began: Timestamp,
    pub(super) ended: Option<Timestamp>,
    /// The names of its keys.
    pub(super) keys: Vec<String>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct Facts {
    pub(super) home: PathBuf,
    /// By their ids.
    pub(super) boxes: BTreeMap<String, BoxFacts>,
    /// This computer's log, the oldest first.
    pub(super) entries: Vec<Entry>,
    /// What a box's own log says, for the boxes above.
    pub(super) inside: HashMap<String, Vec<Entry>>,
    /// Every copy, the newest first.
    pub(super) copies: Vec<Copy>,
    /// What a box changed until now.
    pub(super) so_far: HashMap<String, Vec<Changed>>,
    pub(super) needs: Option<Needs>,
    pub(super) since: HashMap<String, Since>,
}

impl Facts {
    pub(super) fn world(&self, now: Timestamp) -> World {
        let mut runs: Vec<Run> = self.boxes.iter().map(|(id, one)| self.of_box(id, one)).collect();
        let mut made = Unboxed { facts: self, runs: Vec::new(), open: HashMap::new() };
        for entry in &self.entries {
            if matches!(entry.event, Event::BoxEnded { .. }) {
                continue;
            }
            let own = entry.in_box.as_ref();
            match own.and_then(|id| runs.iter_mut().find(|run| run.key == *id)) {
                Some(run) => self.add(run, entry),
                None => made.take(entry),
            }
        }
        for run in &mut made.runs {
            // Nobody says when an agent outside a box ends.
            if !run.in_box && run.ended.is_some_and(|last| world::seconds(last, now) < RESTS) {
                run.ended = None;
            }
        }
        runs.append(&mut made.runs);
        for run in &mut runs {
            run.steps.sort_by_key(|step| step.at);
            if !run.in_box {
                run.files = written(&run.steps);
            }
        }
        // One that did nothing at all and is over has nothing to tell.
        runs.retain(|run| run.in_box || !run.steps.is_empty());
        runs.sort_by(|a, b| (a.began, &a.key).cmp(&(b.began, &b.key)));
        World { now, runs, needs: self.needs.clone(), since: self.since.clone() }
    }

    fn of_box(&self, id: &str, one: &BoxFacts) -> Run {
        let mut run = Run {
            key: id.to_owned(),
            host: Some(one.host),
            who: agent(one.host).to_owned(),
            place: look::place(&one.project, &self.home),
            project: Some(one.project.clone()),
            in_box: true,
            began: one.began,
            ended: one.ended,
            steps: Vec::new(),
            files: self.so_far.get(id).cloned().unwrap_or_default(),
            keys: named(&one.keys),
        };
        // What rv wrote down out here counts more: it stands there once.
        let told = self.entries.iter().filter(|entry| entry.in_box.as_deref() == Some(id));
        let mut told: HashSet<&str> = told.map(|entry| entry.id.as_str()).collect();
        for entry in self.inside.get(id).into_iter().flatten() {
            if told.insert(&entry.id)
                && let Some(mut step) = self.step(entry, Path::new(INSIDE))
            {
                // A copy in the box's own folder is none that a person has.
                (step.back, step.no_copy) = (None, None);
                step.id = format!("{id}/{}", entry.id);
                run.steps.push(step);
            }
        }
        run
    }

    fn add(&self, run: &mut Run, entry: &Entry) {
        if let Event::BroughtHome { changed, .. } = &entry.event {
            let one = |came: &rv_log::Came| Changed {
                path: plain(&came.path),
                added: came.added,
                removed: came.removed,
            };
            run.files = changed.iter().map(one).collect();
        }
        let from = if run.in_box {
            Path::new(INSIDE)
        } else {
            run.project.as_deref().unwrap_or(Path::new("/"))
        };
        let Some(mut step) = self.step(entry, from) else { return };
        // A key is told once for each place it went to.
        if step.did == Did::Used && run.steps.iter().any(|one| one.what == step.what) {
            return;
        }
        if run.in_box {
            step.id = format!("{}/{}", run.key, step.id);
        }
        run.steps.push(step);
    }

    /// `None` for what is no step of an agent.
    fn step(&self, entry: &Entry, from: &Path) -> Option<Step> {
        let mut step = Step {
            id: entry.id.clone(),
            at: entry.at,
            did: Did::Ran,
            what: String::new(),
            stop: None,
            back: None,
            no_copy: None,
            said: Said::default(),
        };
        match &entry.event {
            Event::Judged { kind, what, stopped, stop, kept, not_kept, micros, .. } => {
                step.did = match &**kind {
                    "read" => Did::Read,
                    "write" => Did::Wrote,
                    "delete" => Did::Removed,
                    _ => Did::Ran,
                };
                step.what =
                    if step.did == Did::Ran { plain(what.trim()) } else { self.path(what, from) };
                if *stopped {
                    let stop = stop.as_deref().map(|stop| because(stop, *micros));
                    step.stop = Some(stop.unwrap_or_default());
                    return Some(step);
                }
                (step.back, step.no_copy) = self.back(kept.as_deref(), *not_kept);
            }
            Event::KeyUsed { key, to, .. } => {
                step.did = Did::Used;
                step.what = format!("{} key at {}", name_of_key(key), plain(to));
            }
            Event::Served { server, tool, failed, .. } => {
                step.did = Did::Called;
                let end = if *failed { ", and it failed" } else { "" };
                step.what = format!("{} in {}{end}", plain(tool), plain(server));
            }
            Event::BroughtHome { files, kept, .. } => {
                (step.did, step.what) = came_home(*files);
                (step.back, step.no_copy) = self.back(kept.as_deref(), None);
            }
            Event::BoxEnded { .. }
            | Event::Asked { .. }
            | Event::Ended { .. }
            | Event::Waits { .. }
            | Event::Answered { .. } => return None,
        }
        Some(step)
    }

    /// A path as the agent would say it. Several stand behind each other.
    fn path(&self, what: &str, from: &Path) -> String {
        let from = format!("{}/", from.display().to_string().trim_end_matches('/'));
        let home = format!("{}/", self.home.display());
        plain(&what.replace(&from, "").replace(&home, "~/"))
    }

    /// What `u` does about it, or why there is no copy.
    fn back(
        &self,
        id: Option<&str>,
        not_kept: Option<NotKept>,
    ) -> (Option<Back>, Option<&'static str>) {
        let no_copy = match not_kept {
            Some(why @ (NotKept::Unnamed | NotKept::Failed)) => Some(log::no_copy(why)),
            Some(NotKept::Elsewhere) | None => None,
        };
        let own = id.and_then(|id| self.copies.iter().find(|copy| copy.id == id));
        let Some(own) = own.filter(|own| !undo::is_idle(own)) else { return (None, no_copy) };
        let last = self.last(own);
        // Each undo turns it around.
        let is_turned = last.1 % 2 == 1;
        let last = last.0;
        let can = last.put_back.is_none() && (is_turned || last.brings_back());
        let undone = is_turned || own.put_back.is_some() && last.id == own.id;
        if !can && !undone {
            return (None, Some(ONLY_A_PART));
        }
        let takes = undo::takes(last, &self.home).filter(|_| undone);
        let back = Back {
            copy: if can { last.id.clone() } else { String::new() },
            much: undo::how_much(own),
            will: undo::comes_back(own, &self.home),
            names: undo::names(own, &self.home),
            again: takes.map_or(AGAIN.to_owned(), |takes| format!("Takes away {takes}")),
            undone,
            missing: plain(&own.missing.join(" ")),
        };
        (Some(back), None)
    }

    /// The last copy of the undos that began with this one, and how many
    /// there were.
    fn last<'a>(&'a self, own: &'a Copy) -> (&'a Copy, usize) {
        let (mut last, mut turns) = (own, 0);
        while last.put_back.is_some()
            && let Some(next) =
                self.copies.iter().find(|copy| copy.undoes.as_ref() == Some(&last.id))
            && turns < self.copies.len()
        {
            (last, turns) = (next, turns + 1);
        }
        (last, turns)
    }
}

const ONLY_A_PART: &str = "rv has only a part of its copy.";
const AGAIN: &str = "What came back goes away again";

/// Puts together what an agent did right on this computer.
struct Unboxed<'a> {
    facts: &'a Facts,
    runs: Vec<Run>,
    /// The run that a session goes on in.
    open: HashMap<String, usize>,
}

impl Unboxed<'_> {
    fn take(&mut self, entry: &Entry) {
        let top = entry.cwd.as_deref().map(|cwd| project(cwd).unwrap_or_else(|| cwd.to_owned()));
        // A key goes out for whoever works at that moment.
        let by_time = matches!(entry.event, Event::KeyUsed { .. });
        if by_time || matches!(entry.event, Event::Served { .. }) && entry.session.is_none() {
            let host = entry.host;
            let is_it = |run: &&mut Run| {
                let last = run.steps.last().map_or(run.began, |step| step.at);
                host.is_some()
                    && run.host == host
                    && !run.in_box
                    && world::seconds(last, entry.at) < APART
            };
            if let Some(run) = self.runs.iter_mut().rev().find(is_it) {
                self.facts.add(run, entry);
                return;
            }
            if by_time {
                return;
            }
        }
        let who = log::who(entry);
        let of =
            entry.session.clone().or_else(|| top.as_ref().map(|top| top.display().to_string()));
        // A box whose own lines are gone: only that its work came home.
        let key = match &entry.in_box {
            Some(id) => format!("box {id}"),
            None if matches!(entry.event, Event::BroughtHome { .. }) => entry.id.clone(),
            None => format!("{who} {}", of.unwrap_or_default()),
        };
        let open = self.open.get(&key).copied();
        let open = open.filter(|at| {
            let last = self.runs.get(*at).and_then(|run| run.ended);
            last.is_some_and(|last| world::seconds(last, entry.at) < APART)
        });
        let at = open.unwrap_or_else(|| {
            let of_box = entry.in_box.is_some() || matches!(entry.event, Event::BroughtHome { .. });
            self.runs.push(Run {
                key: format!("{key} {}", entry.id),
                host: entry.host,
                who: who.to_owned(),
                place: top
                    .as_ref()
                    .map(|top| look::place(top, &self.facts.home))
                    .unwrap_or_default(),
                project: top,
                in_box: of_box,
                began: entry.at,
                ended: None,
                steps: Vec::new(),
                files: Vec::new(),
                keys: Vec::new(),
            });
            self.runs.len() - 1
        });
        self.open.insert(key, at);
        if let Some(run) = self.runs.get_mut(at) {
            self.facts.add(run, entry);
            // Its end moves on with each step.
            run.ended = Some(entry.at);
        }
    }
}

/// Why, in the words of the stop.
fn because(stop: &Stop, micros: u64) -> Stopped {
    let text = |text: &Option<String>| text.as_deref().map(plain).unwrap_or_default();
    Stopped {
        harm: log::reason(stop),
        safer: text(&stop.instead),
        note: text(&stop.instead_note),
        rule: stop.rule.as_ref().map(|rule| plain(rule.as_str())).unwrap_or_default(),
        micros,
        part: plain(&stop.excerpt),
    }
}

/// `STRIPE_SECRET_KEY` is Stripe's.
fn name_of_key(name: &str) -> String {
    known::service(name).map_or_else(|| plain(name), |service| service.name.to_owned())
}

fn named(keys: &[String]) -> Vec<String> {
    let mut names: Vec<String> = keys.iter().map(|key| name_of_key(key)).collect();
    names.sort();
    names.dedup();
    names
}

/// The files that it wrote. Without a box nobody counts their lines.
fn written(steps: &[Step]) -> Vec<Changed> {
    let mut files: Vec<Changed> = Vec::new();
    for step in steps.iter().filter(|step| step.did == Did::Wrote && !step.is_stop()) {
        if !files.iter().any(|file| file.path == step.what) {
            files.push(Changed { path: step.what.clone(), added: 0, removed: 0 });
        }
    }
    files
}

#[cfg(test)]
mod tests;
