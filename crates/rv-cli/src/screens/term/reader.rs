//! Reads what happens while rv term is open, in a thread of its own, so that
//! no key waits for a disk.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};

use jiff::{Timestamp, ToSpan as _};
use rv_box::ProjectCopy;
use rv_box::home::Homecoming;
use rv_box::journal::Journal;
use rv_box::run::{self, Run};
use rv_box::talk::Stopped;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Host, Paths};
use rv_guard::DEADLINE;
use rv_log::{Entry, Event, Follow, Log};
use rv_undo::Keeper;

use super::super::{boxed, home::Guard, log, undo};
use super::facts::{BoxFacts, Facts};
use super::world::{Changed, Needs, Since, World};
use crate::look::{plain, sentence};

/// Between two looks at the logs.
const LOOK: Duration = Duration::from_millis(250);
const BOXES: Duration = Duration::from_secs(1);
const COPIES: Duration = Duration::from_secs(10);
const GUARD: Duration = Duration::from_secs(10);
/// A world is made again at least so often: an agent rests by the clock.
const AGAIN: Duration = Duration::from_secs(2);
/// Counting what a box changed reads its project.
const COUNT: Duration = Duration::from_secs(3);
/// A box that takes longer to count is shown without numbers.
const LONGEST_COUNT: Duration = Duration::from_secs(60);
/// How far back it knows.
const DAYS: i64 = 7;
/// How long a line of a box waits for rv to know the box.
const WAITS: Duration = Duration::from_secs(10);
/// How much of one box is remembered. It can write as much as it likes.
const MOST_STEPS: usize = 5_000;
const MOST_WAITING: usize = 2_000;
const LONGEST: usize = 2_000;

/// What the screen asks for.
pub(super) enum Ask {
    /// Something came back: look at the copies now.
    Copies,
    /// Which files of this copy were changed since.
    Since(String),
}

pub(super) struct Reader {
    asks: Sender<Ask>,
    worlds: Receiver<World>,
}

impl Reader {
    pub(super) fn start(paths: &Paths, here: Option<PathBuf>) -> Self {
        let (asks, asked) = channel();
        let (sends, worlds) = channel();
        let mut state = State::new(paths.clone(), here);
        std::thread::spawn(move || state.run(&asked, &sends));
        Self { asks, worlds }
    }

    pub(super) fn ask(&self, ask: Ask) {
        let _ = self.asks.send(ask);
    }

    /// The newest world, when there is a new one.
    pub(super) fn news(&self) -> Option<World> {
        self.worlds.try_iter().last()
    }

    /// The first one, unless it takes long.
    pub(super) fn first(&self, most: Duration) -> Option<World> {
        self.worlds.recv_timeout(most).ok()
    }
}

/// When something was done last, and how long it took.
#[derive(Default)]
struct Turn(Option<(Instant, Duration)>);

impl Turn {
    /// Whether it is time again. What takes long is done less often.
    fn is_due(&self, every: Duration) -> bool {
        self.0.is_none_or(|(at, took)| at.elapsed() >= every.max(took * 10))
    }

    fn take<T>(&mut self, does: impl FnOnce() -> T) -> T {
        let begin = Instant::now();
        let done = does();
        self.0 = Some((Instant::now(), begin.elapsed()));
        done
    }
}

/// A line of a box, before rv knows whose.
struct Waiting {
    since: Instant,
    host: Host,
    entry: Entry,
}

struct State {
    paths: Paths,
    here: Option<PathBuf>,
    facts: Facts,
    follow: Follow,
    journals: HashMap<Host, Journal>,
    waiting: VecDeque<Waiting>,
    copies: HashMap<String, ProjectCopy>,
    /// The copy whose files the person looks at.
    looks_at: Option<String>,
    boxes_turn: Turn,
    copies_turn: Turn,
    guard_turn: Turn,
    since_turn: Turn,
    count: Counter,
}

impl State {
    fn new(paths: Paths, here: Option<PathBuf>) -> Self {
        let log = Log::at(paths.log());
        // Followed first: what comes in between is in both, and not in none.
        let follow = log.follow();
        let mut entries = old_entries(&log, Timestamp::now());
        entries.reverse();
        let mut state = Self {
            here,
            facts: Facts { home: paths.home().to_owned(), ..Facts::default() },
            follow,
            journals: HashMap::new(),
            waiting: VecDeque::new(),
            copies: HashMap::new(),
            looks_at: None,
            boxes_turn: Turn::default(),
            copies_turn: Turn::default(),
            guard_turn: Turn::default(),
            since_turn: Turn::default(),
            count: Counter::start(),
            paths,
        };
        state.take(entries);
        state
    }

    fn run(&mut self, asked: &Receiver<Ask>, sends: &Sender<World>) {
        let mut sent: Option<Instant> = None;
        loop {
            let is_new = self.look();
            if is_new || sent.is_none_or(|sent| sent.elapsed() >= AGAIN) {
                sent = Some(Instant::now());
                if sends.send(self.facts.world(Timestamp::now())).is_err() {
                    return;
                }
            }
            match asked.recv_timeout(LOOK) {
                Ok(Ask::Copies) => self.copies_turn = Turn::default(),
                Ok(Ask::Since(copy)) => {
                    if self.looks_at.as_ref() != Some(&copy) {
                        (self.looks_at, self.since_turn) = (Some(copy), Turn::default());
                    }
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
            }
        }
    }

    /// Whether anything is new.
    fn look(&mut self) -> bool {
        let new = self.follow.more();
        let mut is_new = !new.is_empty();
        self.take(new);
        if self.boxes_turn.is_due(BOXES) {
            let mut turn = std::mem::take(&mut self.boxes_turn);
            is_new |= turn.take(|| self.look_at_boxes());
            self.boxes_turn = turn;
        }
        is_new |= self.look_inside();
        if self.copies_turn.is_due(COPIES) {
            let keeper = self.keeper();
            let copies = self.copies_turn.take(|| undo::copies(&keeper));
            if let Ok(copies) = copies
                && copies != self.facts.copies
            {
                self.facts.copies = copies;
                is_new = true;
            }
        }
        if self.guard_turn.is_due(GUARD) {
            let (paths, here) = (&self.paths, self.here.as_deref());
            let guard = self.guard_turn.take(|| Guard::read(paths, here));
            let needs = needs(&guard);
            is_new |= needs != self.facts.needs;
            self.facts.needs = needs;
        }
        is_new |= self.look_since();
        for (id, files) in self.count.done() {
            is_new |= self.facts.so_far.get(&id) != Some(&files);
            self.facts.so_far.insert(id, files);
        }
        if let Some(id) = self.count.given_up() {
            is_new |= self.facts.so_far.remove(&id).is_some();
        }
        is_new
    }

    fn keeper(&self) -> Keeper {
        Keeper::at(self.paths.undo()).with_home(self.paths.home())
    }

    /// New lines of this computer's log.
    fn take(&mut self, new: Vec<Entry>) {
        for entry in new {
            if self.facts.entries.iter().rev().take(log::MOST_READ).any(|one| one.id == entry.id) {
                continue;
            }
            if let (Event::BoxEnded { began }, Some(id), Some(host), Some(project)) =
                (&entry.event, &entry.in_box, entry.host, &entry.cwd)
            {
                let one = self.facts.boxes.entry(id.clone()).or_insert_with(|| BoxFacts {
                    host,
                    project: project.clone(),
                    began: *began,
                    ended: None,
                    keys: Vec::new(),
                });
                one.ended = Some(entry.at);
                self.facts.so_far.remove(id);
            }
            if matches!(
                entry.event,
                Event::Judged { kept: Some(_), .. } | Event::BroughtHome { kept: Some(_), .. }
            ) {
                self.copies_turn = Turn::default();
            }
            self.facts.entries.push(entry);
        }
        self.facts.entries.sort_by_key(|entry| entry.at);
    }

    /// Which boxes run now.
    fn look_at_boxes(&mut self) -> bool {
        let Ok(others) = Run::others(&self.paths) else { return false };
        let before = self.facts.boxes.clone();
        for one in &others.at_work {
            let record = &one.record;
            self.copies.insert(one.id().to_owned(), record.copy.clone());
            self.facts.boxes.entry(one.id().to_owned()).or_insert_with(|| BoxFacts {
                host: record.host,
                project: record.copy.project.clone(),
                began: record.started_at,
                ended: None,
                keys: record.keys.clone(),
            });
        }
        for (id, one) in &mut self.facts.boxes {
            let is_gone = one.ended.is_none() && !others.at_work.iter().any(|work| work.id() == id);
            if is_gone {
                // It says so itself, but for one that was killed.
                one.ended = Some(Timestamp::now());
            }
        }
        self.copies.retain(|id, _| self.facts.boxes.get(id).is_some_and(|one| one.ended.is_none()));
        self.facts.boxes != before
    }

    /// What the boxes wrote into their own logs since the last look. All of
    /// it is an agent's word.
    fn look_inside(&mut self) -> bool {
        let now = Timestamp::now();
        let month = |at: Timestamp| at.strftime("%Y-%m").to_string();
        for host in Host::ALL.into_iter().filter(|host| rv_box::agent(*host).is_some()) {
            let is_known = self.facts.boxes.values().any(|one| one.host == host);
            if !is_known {
                continue;
            }
            let home = run::home_of(&self.paths, host);
            let journal = self.journals.entry(host).or_insert_with(|| Journal::of(home));
            let mut months = vec![month(now)];
            if let Ok(before) = now.checked_sub((24 * DAYS).hours()) {
                months.push(month(before));
            }
            months.sort();
            months.dedup();
            for line in months.iter().flat_map(|month| journal.look(month)) {
                if let Ok(entry) = serde_json::from_slice(&line)
                    && self.waiting.len() < MOST_WAITING * Host::ALL.len()
                {
                    self.waiting.push_back(Waiting { since: Instant::now(), host, entry });
                }
            }
        }
        let config = Config::load_or_last(&self.paths.config());
        // One deadline for all: the commands are the box's.
        let until = Instant::now() + DEADLINE;
        let mut is_new = false;
        for one in std::mem::take(&mut self.waiting) {
            if Instant::now() >= until {
                self.waiting.push_back(one);
            } else if let Some(id) = self.whose(&one) {
                is_new |= self.believe(&id, one.entry, &config, until);
            } else if one.since.elapsed() < WAITS {
                self.waiting.push_back(one);
            }
        }
        is_new
    }

    /// The box that a line is from: one that rv knows, and of this agent.
    /// An older rv in a box does not name it, and then there must be only one.
    fn whose(&self, one: &Waiting) -> Option<String> {
        let mut of_host = self.facts.boxes.iter().filter(|(_, facts)| facts.host == one.host);
        if let Some(id) = &one.entry.in_box {
            return of_host.find(|(known, _)| *known == id).map(|(id, _)| id.clone());
        }
        let mut at_work = of_host.filter(|(_, facts)| facts.ended.is_none());
        let only = at_work.next().filter(|_| at_work.next().is_none())?;
        (one.entry.at >= only.1.began).then(|| only.0.clone())
    }

    /// Takes what can be shown from a line, and works out a stop's reason
    /// here again.
    fn believe(&mut self, id: &str, entry: Entry, config: &Config, until: Instant) -> bool {
        let Some(facts) = self.facts.boxes.get(id) else { return false };
        let Event::Judged { kind, what, stopped, .. } = entry.event else { return false };
        let steps = self.facts.inside.entry(id.to_owned()).or_default();
        if !boxed::is_id(&entry.id)
            || steps.len() >= MOST_STEPS
            || steps.iter().any(|step| step.id == entry.id)
        {
            return false;
        }
        let what: String = what.chars().take(LONGEST).collect();
        let last = facts.ended.unwrap_or_else(Timestamp::now).max(facts.began);
        let at = entry.at.clamp(facts.began, last);
        let is_stop = |step: &&Entry| log::was_stopped(step);
        let event = if stopped {
            if steps.iter().filter(is_stop).count() >= boxed::MOST_STOPS {
                return false;
            }
            let one = Stopped { id: entry.id.clone(), at, cwd: entry.cwd, kind, what };
            boxed::judged_again(one, facts.host, config, until)
        } else {
            Event::Judged {
                kind,
                what,
                stopped,
                stop: None,
                unread: Vec::new(),
                kept: None,
                not_kept: None,
                micros: 0,
                call: None,
                changes: Vec::new(),
            }
        };
        let entry = Entry {
            id: entry.id,
            at,
            host: Some(facts.host),
            session: None,
            cwd: None,
            in_box: Some(id.to_owned()),
            event,
        };
        steps.push(entry);
        if let Some(copy) = self.copies.get(id) {
            self.count.wants(id, copy);
        }
        true
    }

    fn look_since(&mut self) -> bool {
        let Some(id) = self.looks_at.clone().filter(|_| self.since_turn.is_due(AGAIN)) else {
            return false;
        };
        let keeper = self.keeper();
        let home = self.paths.home();
        let copy = self.facts.copies.iter().find(|copy| copy.id == id);
        let since = self.since_turn.take(|| {
            let copy = copy?;
            let (says, what) = undo::changed_after(copy, &keeper.changed_since(copy).later, home)?;
            Some(Since { says, what })
        });
        let was = match since {
            Some(since) => self.facts.since.insert(id.clone(), since),
            None => self.facts.since.remove(&id),
        };
        was != self.facts.since.get(&id).cloned()
    }
}

/// The newest first, as far back as rv term shows.
fn old_entries(log: &Log, now: Timestamp) -> Vec<Entry> {
    let Ok(entries) = log.entries() else { return Vec::new() };
    let is_near = |entry: &Entry| now.duration_since(entry.at).as_hours() < 24 * DAYS;
    entries.take(log::MOST_READ).map_while(rv_core::Result::ok).filter(is_near).collect()
}

/// What a person has to do before rv sees everything.
fn needs(guard: &Guard) -> Option<Needs> {
    let until = "Until then rv does not see its commands.".to_owned();
    if let Some((who, why)) = guard.broken.first() {
        let types = format!("{COMMAND_NAME} doctor");
        let todo = format!("{} Type {types} to repair it.", sentence(&plain(why)));
        return Some(Needs { who: who.clone(), todo, types, until });
    }
    let (who, todo) = guard.waiting.first()?;
    let types = todo.split_whitespace().find(|word| word.starts_with('/')).unwrap_or_default();
    let types = types.to_owned();
    Some(Needs { who: who.clone(), todo: format!("{}.", sentence(&plain(todo))), types, until })
}

/// Counts what the boxes changed until now, one after the other.
struct Counter {
    asks: Sender<(String, ProjectCopy)>,
    answers: Receiver<(String, Option<Vec<Changed>>)>,
    /// What a box did since it was counted last.
    wanted: HashMap<String, ProjectCopy>,
    /// The one that is counted now, and since when.
    now: Option<(String, Instant)>,
    /// Those that took too long. They are not counted again.
    too_long: HashSet<String>,
    turn: Turn,
}

impl Counter {
    fn start() -> Self {
        let (asks, asked) = channel::<(String, ProjectCopy)>();
        let (sends, answers) = channel();
        std::thread::spawn(move || {
            for (id, copy) in asked {
                let files = Homecoming::so_far(&copy).ok().map(|changes| {
                    let one = |change: &rv_box::home::Change| Changed {
                        path: plain(&change.path.display().to_string()),
                        added: change.lines.added,
                        removed: change.lines.removed,
                    };
                    let is_file = |change: &&rv_box::home::Change| !change.path.starts_with(".git");
                    changes.iter().filter(is_file).map(one).collect()
                });
                if sends.send((id, files)).is_err() {
                    return;
                }
            }
        });
        let (wanted, too_long) = (HashMap::new(), HashSet::new());
        Self { asks, answers, wanted, now: None, too_long, turn: Turn::default() }
    }

    fn wants(&mut self, id: &str, copy: &ProjectCopy) {
        if !self.too_long.contains(id) {
            self.wanted.insert(id.to_owned(), copy.clone());
        }
    }

    /// A box whose count takes too long. The others get a new thread, so that
    /// one box cannot keep them waiting.
    fn given_up(&mut self) -> Option<String> {
        let (id, _) = self.now.take_if(|(_, since)| since.elapsed() >= LONGEST_COUNT)?;
        self.wanted.remove(&id);
        self.too_long.insert(id.clone());
        let new = Self::start();
        (self.asks, self.answers) = (new.asks, new.answers);
        Some(id)
    }

    /// What is counted, and starts the next one.
    fn done(&mut self) -> Vec<(String, Vec<Changed>)> {
        let mut all = Vec::new();
        for (id, files) in self.answers.try_iter() {
            if let Some((_, since)) = self.now.take() {
                self.turn = Turn(Some((Instant::now(), since.elapsed())));
            }
            // A box that writes at this moment can't be counted: next time.
            all.extend(files.map(|files| (id, files)));
        }
        if self.now.is_none()
            && self.turn.is_due(COUNT)
            && let Some(id) = self.wanted.keys().next().cloned()
            && let Some(copy) = self.wanted.remove(&id)
            && self.asks.send((id.clone(), copy)).is_ok()
        {
            self.now = Some((id, Instant::now()));
        }
        all
    }
}

#[cfg(test)]
mod tests;
