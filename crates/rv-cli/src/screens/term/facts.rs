//! From what lies on the disk to the jobs that rv term shows.
//!
//! What a box says of itself is only ever shown: every id that leads to a
//! folder or to a copy comes from rv's own files out here.

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use jiff::Timestamp;
use rv_core::{Host, Stop};
use rv_keys::known;
use rv_log::{Entry, Event, NotKept};
use rv_undo::Copy;

use super::super::{log, undo};
use super::jobs::{APART, Item, Session, split};
use super::story::Does;
use super::world::{
    Back, Changed, Did, Job, Known, Needs, Since, Step, Stopped, World, files, seconds,
};
use crate::hook::project;
use crate::look::{self, agent, plain};

/// Where a box has the project.
const INSIDE: &str = "/work/";

/// A box, as rv's own files tell of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct BoxFacts {
    pub(super) host: Host,
    pub(super) project: PathBuf,
    pub(super) began: Timestamp,
    pub(super) ended: Option<Timestamp>,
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
    pub(super) deaf: Option<String>,
    pub(super) since: HashMap<String, Since>,
    /// What rv worked out about each step already.
    pub(super) known: RefCell<HashMap<(String, bool), Arc<Known>>>,
}

/// The sessions, while they are put together.
#[derive(Default)]
struct Sessions {
    all: Vec<Session>,
    /// Where each is in the list, by its key.
    by_key: HashMap<String, usize>,
}

impl Facts {
    pub(super) fn world(&self, now: Timestamp) -> World {
        let mut sessions = Sessions::default();
        for (id, one) in &self.boxes {
            sessions.add(self.of_box(id, one));
        }
        for entry in &self.entries {
            if !matches!(entry.event, Event::BoxEnded { .. })
                && let Some(session) = self.session_of(entry, &mut sessions)
            {
                let from = if session.in_box {
                    Path::new(INSIDE).to_owned()
                } else {
                    session.project.clone().unwrap_or_else(|| "/".into())
                };
                if let Some(item) = self.item(entry, &from, session.in_box.then_some(&session.key))
                {
                    session.items.push((entry.at, entry.id.clone(), item));
                }
            }
        }
        let mut jobs: Vec<Job> = Vec::new();
        for mut session in sessions.all {
            session.items.sort_by_key(|(at, ..)| *at);
            let mut own = split(&session, now);
            if let Some(one) = self.boxes.get(&session.key) {
                if own.is_empty() {
                    own.push(self.idle(&session, one));
                }
                if let ([job], Some(files)) = (&mut *own, self.files_of(&session.key)) {
                    job.files = files;
                    job.name_itself();
                }
            }
            jobs.append(&mut own);
        }
        // One that nobody asked for, and that did nothing, has nothing to tell.
        jobs.retain(|job| job.in_box || !job.more.is_empty() || !job.steps.is_empty());
        jobs.sort_by(|a, b| (a.began, &a.key).cmp(&(b.began, &b.key)));
        World {
            now,
            jobs,
            needs: self.needs.clone(),
            deaf: self.deaf.clone(),
            since: self.since.clone(),
            tally: OnceLock::new(),
        }
    }

    /// A box, with what its own log says.
    fn of_box(&self, id: &str, one: &BoxFacts) -> Session {
        // What rv wrote down out here counts more: it stands there once.
        let told = self.entries.iter().filter(|entry| entry.in_box.as_deref() == Some(id));
        let mut told: HashSet<&str> = told.map(|entry| entry.id.as_str()).collect();
        let mut items = Vec::new();
        for entry in self.inside.get(id).into_iter().flatten() {
            if told.insert(&entry.id)
                && let Some(mut item) = self.item(entry, Path::new(INSIDE), Some(&id.to_owned()))
            {
                // A copy in the box's own folder is none that a person has.
                if let Item::Step(step) = &mut item {
                    (step.back, step.no_copy) = (None, None);
                }
                items.push((entry.at, format!("{id}/{}", entry.id), item));
            }
        }
        Session {
            key: id.to_owned(),
            who: agent(one.host).to_owned(),
            place: look::place(&one.project, &self.home),
            project: Some(one.project.clone()),
            in_box: true,
            open_box: one.ended.is_none().then(|| id.to_owned()),
            closed: one.ended,
            items,
        }
    }

    /// The job of a box in which nothing happened yet.
    fn idle(&self, session: &Session, one: &BoxFacts) -> Job {
        // As if its key was used at its start, and without the key.
        let mut session = session.clone();
        session.items.push((
            one.began,
            session.key.clone(),
            Item::Key(String::new(), (String::new(), String::new()), 0),
        ));
        let mut jobs = split(&session, one.began);
        let mut job = jobs.remove(0);
        (job.ended, job.keys) = (one.ended, Vec::new());
        job
    }

    /// What a box changed, counted by rv itself.
    fn files_of(&self, id: &str) -> Option<Vec<Changed>> {
        let landed = self.entries.iter().rev().filter(|entry| entry.in_box.as_deref() == Some(id));
        let landed = landed.filter_map(|entry| match &entry.event {
            Event::BroughtHome { changed, .. } => {
                Some(changed.iter().map(|came| self.came(came, Path::new(INSIDE))).collect())
            }
            _ => None,
        });
        landed.into_iter().next().or_else(|| self.so_far.get(id).cloned())
    }

    fn came(&self, came: &rv_log::Came, from: &Path) -> Changed {
        Changed { path: self.path(&came.path, from), added: came.added, removed: came.removed }
    }

    /// The session that an entry belongs to. Makes it when it is new.
    fn session_of<'a>(&self, entry: &Entry, sessions: &'a mut Sessions) -> Option<&'a mut Session> {
        if let Some(at) = entry.in_box.as_ref().and_then(|id| sessions.by_key.get(id)) {
            return sessions.all.get_mut(*at);
        }
        let who = log::who(entry);
        // A key goes out for whoever works at that moment.
        let by_time = matches!(entry.event, Event::KeyUsed { .. } | Event::Reached { .. });
        if by_time || matches!(entry.event, Event::Served { .. }) && entry.session.is_none() {
            let last = |one: &Session| one.items.last().map(|(at, ..)| *at);
            let near = sessions.all.iter().enumerate().filter(|(_, one)| {
                entry.host.is_some()
                    && !one.in_box
                    && one.who == who
                    && last(one).is_some_and(|last| seconds(last, entry.at) < APART)
            });
            if let Some((at, _)) = near.max_by_key(|(_, one)| last(one)) {
                return sessions.all.get_mut(at);
            }
            if by_time {
                return None;
            }
        }
        let top = entry.cwd.as_deref().map(|cwd| project(cwd).unwrap_or_else(|| cwd.to_owned()));
        let of =
            entry.session.clone().or_else(|| top.as_ref().map(|top| top.display().to_string()));
        // A box whose own lines are gone: only that its work came home.
        let key = match &entry.in_box {
            Some(id) => format!("box {id}"),
            None if matches!(entry.event, Event::BroughtHome { .. }) => entry.id.clone(),
            None => format!("{who} {}", of.unwrap_or_default()),
        };
        let at = match sessions.by_key.get(&key) {
            Some(at) => *at,
            None => sessions.add(Session {
                key,
                who: who.to_owned(),
                place: top.as_ref().map(|top| look::place(top, &self.home)).unwrap_or_default(),
                project: top,
                in_box: entry.in_box.is_some() || matches!(entry.event, Event::BroughtHome { .. }),
                open_box: None,
                closed: None,
                items: Vec::new(),
            }),
        };
        sessions.all.get_mut(at)
    }

    /// An entry as a part of a job. `in_box` is the box that it is from.
    fn item(&self, entry: &Entry, from: &Path, in_box: Option<&String>) -> Option<Item> {
        Some(match &entry.event {
            Event::KeyUsed { key, to, times, .. } => {
                Item::Key(name_of_key(key), (key.clone(), to.clone()), *times)
            }
            Event::Reached { to, times } => Item::Site(to.clone(), *times),
            Event::Asked { words } => Item::Asked(words.clone()),
            Event::Waits { words } => Item::Waits(words.clone()),
            Event::Answered { words, busy, failed } => {
                Item::Answered { words: words.clone(), busy: *busy, failed: *failed }
            }
            Event::Ended { call, failed, tests } => {
                Item::Ended { call: call.clone(), failed: *failed, tests: *tests }
            }
            _ => {
                let mut step = self.step(entry, from)?;
                if let Some(id) = in_box {
                    step.id = format!("{id}/{}", step.id);
                }
                Item::Step(Box::new(step))
            }
        })
    }

    /// `None` for what is no step of an agent.
    fn step(&self, entry: &Entry, from: &Path) -> Option<Step> {
        let mut step = Step {
            id: entry.id.clone(),
            call: Some(entry.id.clone()),
            at: entry.at,
            until: None,
            did: Did::Ran,
            what: String::new(),
            stop: None,
            back: None,
            no_copy: None,
            failed: None,
            tests: None,
            changes: Vec::new(),
            known: Arc::default(),
        };
        match &entry.event {
            Event::Judged { kind, what, stopped, stop, kept, not_kept, call, changes, .. } => {
                step.did = match &**kind {
                    "read" => Did::Read,
                    "write" => Did::Wrote,
                    "delete" => Did::Removed,
                    _ => Did::Ran,
                };
                step.what = if step.did == Did::Ran {
                    // The lines stay: they say where a command ends.
                    let lines: Vec<String> = what.trim().lines().map(plain).collect();
                    lines.join("\n")
                } else {
                    self.path(what, from)
                };
                if call.is_some() {
                    step.call.clone_from(call);
                }
                if *stopped {
                    step.stop = Some(stop.as_deref().map(because).unwrap_or_default());
                } else {
                    step.changes = changes.iter().map(|came| self.came(came, from)).collect();
                    (step.back, step.no_copy) = self.back(kept.as_deref(), *not_kept);
                    // An older rv only wrote down which file it was.
                    if step.did == Did::Wrote && step.changes.is_empty() {
                        let path = step.what.clone();
                        step.changes = vec![Changed { path, added: 0, removed: 0 }];
                    }
                }
            }
            Event::Served { server, tool, failed, .. } => {
                step.did = Did::Called;
                let end = if *failed { ", and it failed" } else { "" };
                step.what = format!("{} in {}{end}", plain(tool), plain(server));
            }
            Event::Unchecked { tool } => {
                step.did = Did::Called;
                step.what = format!("{}, which rv doesn't know", plain(tool));
            }
            Event::BroughtHome { files: many, kept, changed } => {
                (step.did, step.what) = (Did::Home, format!("{} came home", files(*many)));
                (step.back, step.no_copy) = self.back(kept.as_deref(), None);
                step.changes = changed.iter().map(|came| self.came(came, from)).collect();
            }
            Event::BoxEnded { .. }
            | Event::KeyUsed { .. }
            | Event::Reached { .. }
            | Event::Asked { .. }
            | Event::Ended { .. }
            | Event::Waits { .. }
            | Event::Answered { .. } => return None,
        }
        step.known = self.known(&step);
        Some(step)
    }

    /// What the step is for. Worked out once: a world is made again every few
    /// seconds.
    fn known(&self, step: &Step) -> Arc<Known> {
        let key = (step.id.clone(), step.back.is_some());
        let mut known = self.known.borrow_mut();
        known.entry(key).or_insert_with(|| Arc::new(Does::of(step.did, &step.what).into())).clone()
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
        let back = Back {
            copy: if can { last.id.clone() } else { String::new() },
            files: undo::how_many(own),
            much: undo::how_much(own),
            names: undo::names(own, &self.home),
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

impl Sessions {
    /// Gives back where it is.
    fn add(&mut self, session: Session) -> usize {
        self.by_key.insert(session.key.clone(), self.all.len());
        self.all.push(session);
        self.all.len() - 1
    }
}

/// Why, in the words of the stop.
fn because(stop: &Stop) -> Stopped {
    let text = |text: &Option<String>| text.as_deref().map(plain).unwrap_or_default();
    Stopped {
        harm: log::reason(stop),
        safer: text(&stop.instead),
        note: text(&stop.instead_note),
        rule: stop.rule.as_ref().map(|rule| plain(rule.as_str())).unwrap_or_default(),
        part: plain(&stop.excerpt),
    }
}

/// `STRIPE_SECRET_KEY` is Stripe's.
fn name_of_key(name: &str) -> String {
    known::service(name).map_or_else(|| plain(name), |service| service.name.to_owned())
}

#[cfg(test)]
mod tests;
