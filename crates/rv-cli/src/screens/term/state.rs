//! Where the person is, and what each key does there.

use std::collections::HashMap;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::Host;

use super::log;
use super::world::{Step, World};
use crate::look::{Key, Line};

/// How long a word at the bottom stays.
pub(super) const STAYS: Duration = Duration::from_millis(6500);

/// The agents that a person can start.
pub(super) const AGENTS: [Host; 5] =
    [Host::Claude, Host::Codex, Host::Opencode, Host::Pi, Host::Antigravity];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Tab {
    Now,
    Log,
}

/// Which lines of the log are shown.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Only {
    All,
    Stops,
    Back,
    Keys,
}

impl Only {
    pub(super) const EVERY: [Self; 4] = [Self::All, Self::Stops, Self::Back, Self::Keys];
}

/// What stands over the screen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Sheet {
    /// Puts a step back. `since` when it is being done.
    Undo {
        run: String,
        step: String,
        since: Option<Instant>,
    },
    New {
        at: usize,
        project: PathBuf,
        place: String,
    },
    Keys,
}

/// A word at the bottom, for a moment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Toast {
    pub(super) is_good: bool,
    pub(super) says: String,
    pub(super) note: String,
    pub(super) at: Instant,
}

/// What a key does that is more than another screen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Deed {
    Quit,
    /// Puts back the copy with this id.
    PutBack(String),
    Start(Host, PathBuf),
    /// Shows the browser of the box with this id.
    Browser(String),
    Copy(String),
}

/// What the keys at the bottom do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Act {
    /// The arrows, which [`Term::press`] knows.
    Arrows,
    Open,
    /// Opens or closes a step in its place.
    Fold(String),
    /// Opens the line of the log that is picked.
    Enter,
    Ask(String, String),
    New,
    Go(Tab),
    Help,
    Back,
    Close,
    Find,
    Clear,
    Newest,
    Unfold,
    Yes,
    Do(Deed),
}

/// A key, what it says, and what it does.
pub(super) type Bound = (&'static str, String, Act);

pub(super) struct Term {
    pub(super) world: World,
    pub(super) tab: Tab,
    /// The agent whose page is open.
    pub(super) page: Option<String>,
    /// The picked agent on Now. The first one when there is none.
    pub(super) at: Option<String>,
    /// The picked step on a page.
    pub(super) step: Option<String>,
    /// What is open in its place, by its key.
    pub(super) open: Option<String>,
    pub(super) sheet: Option<Sheet>,
    pub(super) all: bool,
    pub(super) only: Only,
    pub(super) find: Option<String>,
    /// The picked line of the log, once the person moved.
    pub(super) picked: Option<String>,
    /// What came later is new.
    pub(super) seen: Timestamp,
    pub(super) scroll: log::Scroll,
    pub(super) toast: Option<Toast>,
    /// When a step came while rv term was looking.
    pub(super) fresh: HashMap<String, Instant>,
    /// The project that rv term was started in, and how a person writes it.
    pub(super) here: Option<(PathBuf, String)>,
    pub(super) keys: Vec<Bound>,
    /// `Mac`
    pub(super) computer: &'static str,
    pub(super) columns: usize,
    pub(super) rows: usize,
}

impl Term {
    pub(super) fn new(world: World) -> Self {
        Self {
            seen: world.now,
            world,
            tab: Tab::Now,
            page: None,
            at: None,
            step: None,
            open: None,
            sheet: None,
            all: false,
            only: Only::All,
            find: None,
            picked: None,
            scroll: log::Scroll::default(),
            toast: None,
            fresh: HashMap::new(),
            here: None,
            keys: Vec::new(),
            computer: if cfg!(target_os = "macos") { "Mac" } else { "computer" },
            columns: 80,
            rows: 24,
        }
    }

    /// For how long rv term knows of a step that came while it was open.
    pub(super) fn since(&self, step: &Step) -> Option<Duration> {
        self.fresh.get(&step.id).map(Instant::elapsed)
    }

    /// Whether something on the screen moves by itself just now.
    pub(super) fn is_moving(&self) -> bool {
        let is_new = self.fresh.values().any(|at| at.elapsed() < Duration::from_secs(10));
        is_new
            || self.toast.is_some()
            || matches!(self.sheet, Some(Sheet::Undo { since: Some(_), .. }))
            || self.world.runs.iter().any(super::world::Run::works)
    }

    /// Takes what the reader found.
    pub(super) fn learn(&mut self, world: World) {
        let was = &self.world;
        for run in &world.runs {
            let old = was.run(&run.key);
            for step in run.steps.iter().rev().take(20) {
                // The steps of a box that began before rv term did are old.
                let is_new = old.map_or(run.began > was.now, |old| old.step(&step.id).is_none());
                if is_new && super::world::seconds(step.at, world.now) < 60 {
                    self.fresh.entry(step.id.clone()).or_insert_with(Instant::now);
                }
            }
        }
        self.fresh.retain(|_, at| at.elapsed() < Duration::from_secs(60));
        // An open line must not run away from under the person's eyes.
        if self.tab == Tab::Log && (self.open.is_some() || self.sheet.is_some()) {
            self.hold_log();
        }
        self.world = world;
        if self.page.as_ref().is_some_and(|page| self.world.run(page).is_none()) {
            self.page = None;
            self.step = None;
        }
    }

    /// The agents on Now, by their keys: at work, and then done today.
    pub(super) fn listed(&self) -> Vec<String> {
        let (working, done) = (self.world.working(), self.world.done());
        working.iter().chain(&done).map(|run| run.key.clone()).collect()
    }

    /// Which of them is picked.
    pub(super) fn at(&self) -> usize {
        let picked = self.at.as_ref();
        picked.and_then(|at| self.listed().iter().position(|key| key == at)).unwrap_or(0)
    }

    pub(super) fn picked_run(&self) -> Option<String> {
        self.listed().get(self.at()).cloned()
    }

    /// What `u` would put back here: the agent and the step.
    pub(super) fn undoable(&self) -> Option<(String, String, bool)> {
        let of = |run: &super::world::Run, step: &Step| {
            let back = step.back.as_ref().filter(|back| !back.copy.is_empty())?;
            Some((run.key.clone(), step.id.clone(), back.undone))
        };
        if let Some(page) = &self.page {
            let run = self.world.run(page)?;
            let picked = self.step.as_ref().and_then(|id| run.step(id));
            if let Some(found) = picked.and_then(|step| of(run, step)) {
                return Some(found);
            }
            return if run.works() { None } else { run.landing().and_then(|step| of(run, step)) };
        }
        if self.tab == Tab::Log {
            let rows = log::rows(self);
            let row = log::picked(self, &rows)?;
            let run = self.world.runs.get(row.run)?;
            return row.step().and_then(|at| run.steps.get(at)).and_then(|step| of(run, step));
        }
        let run = self.world.run(&self.picked_run()?)?;
        if run.works() {
            return None;
        }
        let step = run.landing().filter(|step| step.back.is_some());
        let step = step.or_else(|| run.steps.iter().rev().find(|step| step.back.is_some()))?;
        of(run, step)
    }

    /// `u put it back`, where there is something to put back.
    pub(super) fn undo_key(&self) -> Option<Bound> {
        let (run, step, undone) = self.undoable()?;
        let says = if undone { "undo that" } else { "put it back" };
        Some(("u", says.to_owned(), Act::Ask(run, step)))
    }

    /// Keeps the picked line of the log where it is, whatever comes.
    pub(super) fn hold_log(&mut self) {
        let rows = log::rows(self);
        if let Some(key) = log::picked(self, &rows).map(|row| row.key.clone()) {
            self.hold(key);
        }
    }

    pub(super) fn hold(&mut self, key: String) {
        if self.picked.is_none() {
            self.seen = self.world.now;
        }
        self.picked = Some(key);
    }

    fn let_go(&mut self) {
        self.picked = None;
        self.open = None;
        self.scroll.from = 0;
    }

    fn go(&mut self, tab: Tab) {
        self.tab = tab;
        self.page = None;
        self.step = None;
        self.find = None;
        if tab == Tab::Now {
            self.at = None;
        }
        self.let_go();
    }

    pub(super) fn say(&mut self, is_good: bool, says: &str, note: &str) {
        let (says, note) = (says.to_owned(), note.to_owned());
        self.toast = Some(Toast { is_good, says, note, at: Instant::now() });
    }

    const fn is_busy(&self) -> bool {
        matches!(self.sheet, Some(Sheet::Undo { since: Some(_), .. }))
    }

    pub(super) fn press(&mut self, key: Key) -> Option<Deed> {
        if key == Key::Leave {
            return Some(Deed::Quit);
        }
        if self.is_busy() {
            return None;
        }
        let is_in_log = self.sheet.is_none() && self.page.is_none() && self.tab == Tab::Log;
        if is_in_log && let Some(find) = self.find.clone() {
            return self.type_in(find, key);
        }
        if is_in_log && matches!(key, Key::Left | Key::Right | Key::Letter('f')) {
            let every = Only::EVERY;
            let at = every.iter().position(|only| *only == self.only).unwrap_or(0);
            let by = if key == Key::Left { every.len() - 1 } else { 1 };
            self.only = every.get((at + by) % every.len()).copied().unwrap_or(Only::All);
            self.let_go();
            return None;
        }
        let name = match key {
            Key::Tab => {
                if self.sheet.is_none() {
                    let is_now = self.tab == Tab::Now && self.page.is_none();
                    self.go(if is_now { Tab::Log } else { Tab::Now });
                }
                return None;
            }
            Key::Escape => {
                self.back();
                return None;
            }
            Key::Up | Key::Letter('k') => {
                self.step_by(false);
                return None;
            }
            Key::Down | Key::Letter('j') => {
                self.step_by(true);
                return None;
            }
            Key::Enter => "⏎".to_owned(),
            Key::Letter(letter) => letter.to_string(),
            _ => return None,
        };
        let act = self.keys.iter().find(|(key, ..)| *key == name).map(|(.., act)| act.clone());
        let act = act.or_else(|| {
            let anywhere = match &*name {
                "?" => Act::Help,
                "/" => Act::Find,
                "n" => Act::New,
                "q" => Act::Do(Deed::Quit),
                "a" if is_in_log => Act::Unfold,
                _ => return None,
            };
            self.sheet.is_none().then_some(anywhere)
        });
        self.act(act?)
    }

    /// Keys while the person looks for something.
    fn type_in(&mut self, mut find: String, key: Key) -> Option<Deed> {
        match key {
            Key::Backspace => {
                find.pop();
                self.find = Some(find);
                self.let_go();
            }
            Key::Letter(letter) => {
                find.push(letter);
                self.find = Some(find);
                self.let_go();
            }
            Key::Escape if self.open.is_some() => self.open = None,
            Key::Escape => return self.act(Act::Clear),
            Key::Enter if find.is_empty() => self.find = None,
            Key::Enter => return self.act(Act::Enter),
            Key::Up => self.step_by(false),
            Key::Down => self.step_by(true),
            _ => {}
        }
        None
    }

    fn act(&mut self, act: Act) -> Option<Deed> {
        match act {
            Act::Arrows => {}
            Act::Open => {
                self.page = self.picked_run();
                self.step = None;
                self.open = None;
            }
            Act::Fold(key) => self.open = (self.open.as_ref() != Some(&key)).then_some(key),
            Act::Enter => self.enter(),
            Act::Ask(run, step) => self.sheet = Some(Sheet::Undo { run, step, since: None }),
            Act::New => self.ask_for_an_agent(),
            Act::Go(tab) => self.go(tab),
            Act::Help => self.sheet = Some(Sheet::Keys),
            Act::Back => self.back(),
            Act::Close => self.sheet = None,
            Act::Find => {
                self.go(Tab::Log);
                self.find = Some(String::new());
            }
            Act::Clear => {
                self.find = None;
                self.let_go();
            }
            Act::Newest => self.let_go(),
            Act::Unfold => self.all = !self.all,
            Act::Yes => return self.yes(),
            Act::Do(deed) => return Some(deed),
        }
        None
    }

    /// The first key of a sheet.
    fn yes(&mut self) -> Option<Deed> {
        match self.sheet.clone()? {
            Sheet::Undo { run, step, .. } => {
                let found = self.world.run(&run)?.step(&step)?;
                let copy = found.back.as_ref()?.copy.clone();
                self.sheet = Some(Sheet::Undo { run, step, since: Some(Instant::now()) });
                Some(Deed::PutBack(copy))
            }
            Sheet::New { at, project, .. } => {
                self.sheet = None;
                Some(Deed::Start(*AGENTS.get(at)?, project))
            }
            Sheet::Keys => {
                self.sheet = None;
                None
            }
        }
    }

    fn ask_for_an_agent(&mut self) {
        let is_there = |run: &super::world::Run| {
            let project = run.project.clone().filter(|project| project.is_dir())?;
            Some((project, run.place.clone()))
        };
        let of = |key: Option<String>| self.world.run(&key?).and_then(is_there);
        let place =
            of(self.page.clone()).or_else(|| self.here.clone()).or_else(|| of(self.picked_run()));
        match place {
            Some((project, place)) => self.sheet = Some(Sheet::New { at: 0, project, place }),
            None => self.say(false, "Start rv term in a project, and n starts an agent there.", ""),
        }
    }

    fn back(&mut self) {
        if self.sheet.is_some() {
            self.sheet = None;
        } else if self.open.is_some() {
            self.open = None;
        } else if self.page.is_some() {
            self.page = None;
            self.step = None;
        } else if self.tab == Tab::Log {
            self.go(Tab::Now);
        }
    }

    /// The picked line of the log: in a wide window its agent's page, and
    /// otherwise more of it in its place.
    fn enter(&mut self) {
        let rows = log::rows(self);
        let Some(row) = log::picked(self, &rows) else { return };
        let key = row.key.clone();
        if self.columns >= super::WIDE {
            let Some(run) = self.world.runs.get(row.run) else { return };
            let step = row.step().and_then(|at| run.steps.get(at)).map(|step| step.id.clone());
            let page = run.key.clone();
            self.page = Some(page);
            self.step = step;
            self.open = None;
        } else {
            self.open = (self.open.as_ref() != Some(&key)).then(|| key.clone());
        }
        self.hold(key);
    }

    fn step_by(&mut self, is_down: bool) {
        let next = |at: usize, many: usize| {
            if is_down { (at + 1).min(many.saturating_sub(1)) } else { at.saturating_sub(1) }
        };
        if let Some(sheet) = &mut self.sheet {
            if let Sheet::New { at, .. } = sheet {
                let by = if is_down { 1 } else { AGENTS.len() - 1 };
                *at = (*at + by) % AGENTS.len();
            }
            return;
        }
        self.open = None;
        if let Some(page) = &self.page {
            let Some(run) = self.world.run(page) else { return };
            let shown: Vec<&String> =
                run.shown(self.world.now).iter().map(|step| &step.id).collect();
            let at = self.step.as_ref().and_then(|id| shown.iter().position(|one| *one == id));
            // Below the last one is none: the page follows what comes.
            let next = match (at, is_down) {
                (None, false) => shown.len().checked_sub(1),
                (None, true) => None,
                (Some(at), true) => Some(at + 1),
                (Some(at), false) => Some(at.saturating_sub(1)),
            };
            self.step = next.and_then(|at| shown.get(at)).map(|id| (*id).clone());
            return;
        }
        if self.tab == Tab::Log {
            let rows = log::rows(self);
            let Some(row) = log::picked(self, &rows) else { return };
            let at = rows.iter().position(|one| one.key == row.key).unwrap_or(0);
            if let Some(row) = rows.get(next(at, rows.len())) {
                self.hold(row.key.clone());
            }
            return;
        }
        let listed = self.listed();
        self.at = listed.get(next(self.at(), listed.len())).cloned();
    }

    /// The bottom line: as many keys as fit, and always how to see the rest.
    pub(super) fn key_bar(&self) -> Line {
        let one = |(key, says, _): &Bound| Line::new().bold(key).plain(" ").grey(says);
        let help = self.keys.iter().find(|(key, ..)| *key == "?").map(one);
        let end = help.as_ref().map_or(0, |help| help.width() + 3);
        let mut parts: Vec<Line> = Vec::new();
        let mut taken = 1;
        for bound in self.keys.iter().filter(|(key, ..)| *key != "?") {
            let next = one(bound);
            if taken + next.width() + end > self.columns {
                break;
            }
            taken += next.width() + 3;
            parts.push(next);
        }
        parts.extend(help);
        parts.into_iter().enumerate().fold(Line::new().plain(" "), |line, (at, part)| {
            let line = if at > 0 { line.plain("   ") } else { line };
            line.then(part)
        })
    }
}
