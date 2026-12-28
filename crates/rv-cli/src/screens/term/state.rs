//! Where the person is, and what each key does there.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::Host;

use super::list::What;
use super::world::{Doubt, Job, Since, Step, World, seconds};
use crate::look::{Key, Line};

/// How long a word at the bottom stays.
pub(super) const STAYS: Duration = Duration::from_millis(6500);
/// An end that the person saw happen gets its light for so long.
const NEWS: Duration = Duration::from_millis(1300);
/// The edge of a box is red for so long after a stop.
const FLASH: Duration = Duration::from_millis(5200);
/// An agent that did nothing for so many seconds is quiet, not at work.
const QUIET: i64 = 10 * 60;

/// The agents that a person can start.
pub(super) const AGENTS: [Host; 5] =
    [Host::Claude, Host::Codex, Host::Opencode, Host::Pi, Host::Antigravity];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Tab {
    Now,
    Log,
}

/// A list that has a place of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(super) enum View {
    Now,
    Log,
    /// How a job went.
    Page,
    /// What it came to.
    Answer,
}

/// Which jobs the log shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Only {
    All,
    Stops,
    Back,
}

impl Only {
    pub(super) const EVERY: [Self; 3] = [Self::All, Self::Stops, Self::Back];
}

/// What stands over the screen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Sheet {
    /// Puts these steps of a job back. `since` when it is being done.
    Undo {
        job: String,
        steps: Vec<String>,
        since: Option<Instant>,
    },
    New {
        at: usize,
        project: PathBuf,
        place: String,
    },
    Keys,
    /// Closes these open boxes. `since` when it is being done.
    Close {
        boxes: Vec<String>,
        since: Option<Instant>,
    },
}

/// A word at the bottom, for a moment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Toast {
    pub(super) is_good: bool,
    /// Neither good nor bad, only something to know.
    pub(super) is_plain: bool,
    pub(super) says: String,
    pub(super) note: String,
    pub(super) at: Instant,
}

/// What a key does that is more than another screen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Deed {
    Quit,
    /// Puts back the copies with these ids, one after the other.
    PutBack(Vec<String>),
    Start(Host, PathBuf),
    /// Shows the browser of the box with this id.
    Browser(String),
    Copy(String),
    /// All that an agent answered.
    CopyAnswer(String),
    /// Closes the boxes with these ids.
    Close(Vec<String>),
}

/// What the keys at the bottom do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Act {
    /// The arrows, which [`Term::press`] knows.
    Arrows,
    /// One step closer to the picked line.
    Enter,
    /// From the answer to how it went.
    Steps,
    /// Asks whether these steps of a job go back.
    Ask(String, Vec<String>),
    /// The person saw that this job needs a look.
    Seen(String),
    /// Asks whether the box with this id closes.
    AskClose(String),
    /// The same sheet, for every open box.
    CloseAll,
    New,
    Go(Tab),
    Help,
    Back,
    Close,
    Find,
    Clear,
    Yes,
    Do(Deed),
}

/// A key, what it says, and what it does.
pub(super) type Bound = (&'static str, String, Act);

pub(super) struct Term {
    pub(super) world: World,
    pub(super) tab: Tab,
    /// The job whose page is open.
    pub(super) page: Option<String>,
    /// Its page shows how it went, also when there is an answer.
    pub(super) is_on_steps: bool,
    /// How many lines of the answer are above the window, how many can be, and
    /// how many are in it.
    pub(super) scroll: usize,
    pub(super) most: usize,
    pub(super) room: usize,
    /// The picked line of each list, once the person moved.
    pub(super) picked: HashMap<View, String>,
    /// How many lines of each list are above the window.
    pub(super) from: HashMap<View, usize>,
    /// The lines that can be picked, and the one that is, as drawn last.
    pub(super) keys_of_lines: Vec<String>,
    pub(super) me: Option<(String, What)>,
    /// The jobs of the boxes on Now, a list for each row.
    pub(super) grid: Vec<Vec<String>>,
    /// What is open in its place, by the keys of the lines.
    pub(super) open: HashSet<String>,
    pub(super) sheet: Option<Sheet>,
    pub(super) only: Only,
    pub(super) find: Option<String>,
    /// When the person looked last, before now.
    pub(super) looked: Option<Timestamp>,
    /// The jobs that need no look any more.
    pub(super) seen: HashSet<String>,
    pub(super) toast: Option<Toast>,
    /// When a step came, or a job ended, while rv term was looking.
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
            world,
            tab: Tab::Now,
            page: None,
            is_on_steps: false,
            scroll: 0,
            most: 0,
            room: 0,
            picked: HashMap::new(),
            from: HashMap::new(),
            keys_of_lines: Vec::new(),
            me: None,
            grid: Vec::new(),
            open: HashSet::new(),
            sheet: None,
            only: Only::All,
            find: None,
            looked: None,
            seen: HashSet::new(),
            toast: None,
            fresh: HashMap::new(),
            here: None,
            keys: Vec::new(),
            computer: if cfg!(target_os = "macos") { "Mac" } else { "computer" },
            columns: 80,
            rows: 24,
        }
    }

    pub(super) fn view(&self) -> View {
        let page = self.page.as_ref().map(|page| self.world.job(page));
        match (page, self.tab) {
            (Some(Some(job)), _) if job.has_answer() && !self.is_on_steps => View::Answer,
            (Some(_), _) => View::Page,
            (None, Tab::Log) => View::Log,
            (None, Tab::Now) => View::Now,
        }
    }

    /// What this job still needs a look for.
    pub(super) fn doubt(&self, job: &Job) -> Option<Doubt> {
        job.doubt().filter(|_| !self.seen.contains(&Self::seen_key(job)))
    }

    /// This job with this end. When it goes on, it can need another look.
    pub(super) fn seen_key(job: &Job) -> String {
        format!("{} {}", job.key, job.ended.map_or(0, Timestamp::as_second))
    }

    pub(super) fn needs_person(&self, job: &Job) -> bool {
        job.waits.is_some() || self.doubt(job).is_some()
    }

    /// For how long rv term knows of something that came while it was open.
    pub(super) fn since(&self, key: &str) -> Option<Duration> {
        self.fresh.get(key).map(Instant::elapsed)
    }

    /// The same for the end of a job, while it is news.
    pub(super) fn just_ended(&self, job: &Job) -> Option<Duration> {
        self.since(&format!("end {}", job.key)).filter(|since| *since < NEWS)
    }

    /// Whether something on the screen moves by itself just now.
    pub(super) fn is_moving(&self) -> bool {
        self.fresh.values().any(|at| at.elapsed() < Duration::from_secs(3))
            || self.toast.is_some()
            || self.is_busy()
            || self
                .world
                .jobs
                .iter()
                .any(|job| job.works() && job.waits.is_none() && self.quiet_since(job).is_none())
    }

    /// Since when an agent that is not done did nothing.
    pub(super) fn quiet_since(&self, job: &Job) -> Option<Timestamp> {
        let is_quiet =
            job.works() && job.waits.is_none() && seconds(job.last, self.world.now) >= QUIET;
        is_quiet.then_some(job.last)
    }

    /// rv stopped something in it while the person was looking.
    pub(super) fn was_just_stopped(&self, job: &Job) -> bool {
        let is_new = |key: &str| self.since(key).is_some_and(|since| since < FLASH);
        job.works()
            && job.story.iter().any(|one| is_new(&one.key) && job.steps_of(one).any(Step::is_stop))
    }

    /// Takes what the reader found.
    pub(super) fn learn(&mut self, world: World) {
        let was = &self.world;
        for job in &world.jobs {
            let old = was.job(&job.key);
            let mut news = Vec::new();
            if old.is_some_and(Job::works) && !job.works() {
                news.push(format!("end {}", job.key));
            }
            // What is newest, and every stop, also when more came right after it.
            let many = job.story.len();
            for (at, one) in job.story.iter().enumerate().rev() {
                if seconds(one.at, world.now) >= 60 {
                    break;
                }
                let counts = at + 1 == many || job.steps_of(one).any(Step::is_stop);
                let is_new = old.map_or(job.began > was.now, |old| old.moment(&one.key).is_none());
                if counts && is_new {
                    news.push(one.key.clone());
                }
            }
            for key in news {
                self.fresh.entry(key).or_insert_with(Instant::now);
            }
        }
        self.fresh.retain(|_, at| at.elapsed() < Duration::from_secs(60));
        // The line that the person looks at stays picked, wherever it goes.
        if !self.picked.is_empty()
            && let Some((key, _)) = &self.me
        {
            self.picked.entry(self.view()).or_insert_with(|| key.clone());
        }
        self.world = world;
        if self.page.as_ref().is_some_and(|page| self.world.job(page).is_none()) {
            self.leave_page();
        }
    }

    pub(super) fn say(&mut self, is_good: bool, says: &str, note: &str) {
        let (says, note) = (says.to_owned(), note.to_owned());
        self.toast = Some(Toast { is_good, is_plain: false, says, note, at: Instant::now() });
    }

    fn tell(&mut self, says: &str) {
        self.say(false, says, "");
        self.toast.iter_mut().for_each(|toast| toast.is_plain = true);
    }

    const fn is_busy(&self) -> bool {
        matches!(
            self.sheet,
            Some(Sheet::Undo { since: Some(_), .. } | Sheet::Close { since: Some(_), .. })
        )
    }

    /// `⌫ close box`, on the newest job of a box that is still open.
    pub(super) fn close_key(&self, job: &Job) -> Option<Bound> {
        let open = job.open_box.as_ref().filter(|_| self.world.is_newest_of_box(job))?;
        Some(("⌫", "close box".to_owned(), Act::AskClose(open.clone())))
    }

    /// `u put back`, for these steps of a job.
    pub(super) fn undo_key(job: &Job, steps: &[&Step], is_one: bool) -> Option<Bound> {
        let steps: Vec<&&Step> = steps.iter().filter(|step| step.can_be_turned()).collect();
        let says = match steps.first()?.is_undone() {
            true => "undo that",
            false if is_one => "put it back",
            false => "put back",
        };
        let ids = steps.iter().map(|step| step.id.clone()).collect();
        Some(("u", says.to_owned(), Act::Ask(job.key.clone(), ids)))
    }

    /// `c copy safer`, on a stop with a safer command.
    pub(super) fn copy_key(step: &Step) -> Option<Bound> {
        let safer = &step.stop.as_ref()?.safer;
        let copies = Act::Do(Deed::Copy(safer.clone()));
        (!safer.is_empty()).then(|| ("c", "copy safer".to_owned(), copies))
    }

    fn go(&mut self, tab: Tab) {
        self.tab = tab;
        self.find = None;
        self.leave_page();
        self.picked.remove(&View::Log);
    }

    fn leave_page(&mut self) {
        self.page = None;
        (self.is_on_steps, self.scroll) = (false, 0);
        self.open.clear();
        self.picked.remove(&View::Page);
        self.from.remove(&View::Page);
    }

    fn open_page(&mut self, job: String, at: Option<String>) {
        self.leave_page();
        self.page = Some(job);
        self.is_on_steps = at.is_some();
        self.picked.extend(at.map(|at| (View::Page, at)));
    }

    pub(super) fn press(&mut self, key: Key) -> Option<Deed> {
        if key == Key::Leave {
            return Some(Deed::Quit);
        }
        if self.is_busy() {
            return None;
        }
        let is_in_log = self.sheet.is_none() && self.view() == View::Log;
        if is_in_log && let Some(find) = self.find.clone() {
            return self.type_in(find, key);
        }
        let name = match key {
            Key::Left | Key::Right => {
                match (&self.sheet, self.view()) {
                    (None, View::Page | View::Answer) => self.hop(key == Key::Right),
                    (None, View::Log) => self.filter(key == Key::Right),
                    (None, View::Now) => self.step_by(key == Key::Right),
                    _ => {}
                }
                return None;
            }
            Key::Tab => {
                if self.sheet.is_none() {
                    let is_now = self.view() == View::Now;
                    self.go(if is_now { Tab::Log } else { Tab::Now });
                }
                return None;
            }
            Key::Escape => {
                self.back();
                return None;
            }
            Key::Letter(letter @ ('h' | 'l'))
                if self.sheet.is_none() && self.view() == View::Now =>
            {
                self.step_by(letter == 'l');
                return None;
            }
            Key::Up | Key::Letter('k') => {
                self.step_down(false);
                return None;
            }
            Key::Down | Key::Letter('j') => {
                self.step_down(true);
                return None;
            }
            Key::PageUp | Key::PageDown | Key::Letter(' ') => {
                if self.sheet.is_none() && self.view() == View::Answer {
                    // Two lines stay, so that one finds the place again.
                    self.read_on(key != Key::PageUp, self.room.saturating_sub(2).max(1));
                }
                return None;
            }
            Key::Enter => "⏎".to_owned(),
            Key::Back => "⌫".to_owned(),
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
                _ => return None,
            };
            self.sheet.is_none().then_some(anywhere)
        });
        self.act(act?)
    }

    /// Keys while the person looks for something.
    fn type_in(&mut self, mut find: String, key: Key) -> Option<Deed> {
        match key {
            Key::Back => {
                find.pop();
                self.find = Some(find);
                self.begin_again();
            }
            Key::Letter(letter) => {
                find.push(letter);
                self.find = Some(find);
                self.begin_again();
            }
            Key::Escape => return self.act(Act::Clear),
            Key::Enter => return self.act(Act::Enter),
            Key::Up => self.step_by(false),
            Key::Down => self.step_by(true),
            _ => {}
        }
        None
    }

    /// The log from its first line.
    fn begin_again(&mut self) {
        self.picked.remove(&View::Log);
        self.from.remove(&View::Log);
        // News may come before the next drawing. It keeps the line that was
        // picked, and that one is let go here.
        self.me = None;
    }

    fn act(&mut self, act: Act) -> Option<Deed> {
        match act {
            Act::Arrows => {}
            Act::Enter => self.enter(),
            Act::Steps => self.is_on_steps = true,
            Act::Ask(job, steps) => self.sheet = Some(Sheet::Undo { job, steps, since: None }),
            Act::AskClose(open) => {
                self.sheet = Some(Sheet::Close { boxes: vec![open], since: None })
            }
            Act::CloseAll => {
                let boxes = self.world.open_boxes();
                self.sheet = Some(Sheet::Close { boxes, since: None });
            }
            Act::Seen(job) => {
                self.seen.extend(self.world.job(&job).map(Self::seen_key));
                self.tell("It moved to Done today.");
            }
            Act::New => self.ask_for_an_agent(),
            Act::Go(tab) => self.go(tab),
            Act::Help => self.sheet = Some(Sheet::Keys),
            Act::Back => self.back(),
            Act::Close => self.sheet = None,
            Act::Find => {
                self.go(Tab::Log);
                self.find = Some(String::new());
                self.begin_again();
            }
            Act::Clear => {
                self.find = None;
                self.begin_again();
            }
            Act::Yes => return self.yes(),
            Act::Do(deed) => return Some(deed),
        }
        None
    }

    /// Back to the preview, which now names these later edits.
    pub(super) fn warn(&mut self, later: HashMap<String, Since>) {
        self.world.since.extend(later);
        if let Some(Sheet::Undo { since, .. }) = &mut self.sheet {
            *since = None;
        }
    }

    /// The first key of a sheet.
    fn yes(&mut self) -> Option<Deed> {
        match self.sheet.clone()? {
            Sheet::Undo { job, steps, .. } => {
                let copies = self.world.copies(&job, &steps);
                if copies.is_empty() {
                    return None;
                }
                self.sheet = Some(Sheet::Undo { job, steps, since: Some(Instant::now()) });
                Some(Deed::PutBack(copies))
            }
            Sheet::New { at, project, .. } => {
                self.sheet = None;
                Some(Deed::Start(*AGENTS.get(at)?, project))
            }
            Sheet::Keys => {
                self.sheet = None;
                None
            }
            Sheet::Close { boxes, .. } => {
                let open = self.world.open_boxes();
                let boxes: Vec<String> = boxes.into_iter().filter(|id| open.contains(id)).collect();
                if boxes.is_empty() {
                    self.sheet = None;
                    return None;
                }
                self.sheet =
                    Some(Sheet::Close { boxes: boxes.clone(), since: Some(Instant::now()) });
                Some(Deed::Close(boxes))
            }
        }
    }

    fn ask_for_an_agent(&mut self) {
        let is_there = |job: &Job| {
            let project = job.project.clone().filter(|project| project.is_dir())?;
            Some((project, job.place.clone()))
        };
        let of = |key: Option<&str>| self.world.job(key?).and_then(is_there);
        let picked = self.me.as_ref().map(|(_, what)| what.job());
        let place = of(self.page.as_deref()).or_else(|| self.here.clone()).or_else(|| of(picked));
        match place {
            Some((project, place)) => self.sheet = Some(Sheet::New { at: 0, project, place }),
            None => self.tell("Start rv term in a project, and n starts an agent there."),
        }
    }

    fn back(&mut self) {
        if self.sheet.is_some() {
            self.sheet = None;
            return;
        }
        match self.view() {
            View::Answer => self.leave_page(),
            View::Page => {
                // Out of what is open first.
                let inside = self.me.as_ref().and_then(|(key, what)| {
                    let outer = what.opened_by().unwrap_or(key).to_owned();
                    self.open.contains(&outer).then_some(outer)
                });
                match inside {
                    Some(outer) => {
                        self.open.remove(&outer);
                        self.picked.insert(View::Page, outer);
                    }
                    None if self.is_on_steps && self.has_answer() => {
                        self.is_on_steps = false;
                        self.open.clear();
                        self.picked.remove(&View::Page);
                        self.from.remove(&View::Page);
                    }
                    None => self.leave_page(),
                }
            }
            View::Log => self.go(Tab::Now),
            View::Now => {}
        }
    }

    /// Whether there is an answer behind the steps of this page.
    fn has_answer(&self) -> bool {
        let page = self.page.as_ref().and_then(|page| self.world.job(page));
        page.is_some_and(Job::has_answer)
    }

    /// So many lines further in the answer, or back.
    fn read_on(&mut self, is_down: bool, many: usize) {
        self.scroll = if is_down {
            (self.scroll + many).min(self.most)
        } else {
            self.scroll.saturating_sub(many)
        };
    }

    /// One step closer to the picked line.
    fn enter(&mut self) {
        let Some((key, what)) = self.me.clone() else { return };
        let view = self.view();
        self.picked.insert(view, key.clone());
        if view == View::Page {
            if !self.opens(&what) {
                return;
            }
            if !self.open.remove(&key) {
                self.open.insert(key);
            }
            return;
        }
        let job = what.job().to_owned();
        // On the page the line stands for the part of the story it is in.
        let at = what.step().and_then(|id| self.world.job(&job)?.moment_of(id));
        self.open_page(job, at);
    }

    /// Another job of the same session.
    fn hop(&mut self, is_next: bool) {
        let to = self.page.as_ref().and_then(|page| self.world.job(page)).and_then(|job| {
            let all = self.world.siblings(job);
            let at = all.iter().position(|one| one.key == job.key)?;
            let to = if is_next { at + 1 } else { at.checked_sub(1)? };
            all.get(to).map(|job| job.key.clone())
        });
        if let Some(to) = to {
            let is_on_steps = self.is_on_steps;
            self.open_page(to, None);
            self.is_on_steps = is_on_steps;
        }
    }

    fn filter(&mut self, is_next: bool) {
        let every = Only::EVERY;
        let at = every.iter().position(|only| *only == self.only).unwrap_or(0);
        let by = if is_next { 1 } else { every.len() - 1 };
        self.only = every.get((at + by) % every.len()).copied().unwrap_or(Only::All);
        self.begin_again();
    }

    /// On Now to the box above or below, and in a list one line.
    fn step_down(&mut self, is_down: bool) {
        if self.sheet.is_none() && self.view() == View::Answer {
            return self.read_on(is_down, 1);
        }
        if self.sheet.is_some() || self.view() != View::Now {
            return self.step_by(is_down);
        }
        let Some((me, _)) = &self.me else { return };
        let place = self.grid.iter().enumerate().find_map(|(row, keys)| {
            Some((row, keys.iter().position(|key| key == me)?, keys.len()))
        });
        let Some((row, at, many)) = place else { return };
        let to = if is_down { Some(row + 1) } else { row.checked_sub(1) };
        // Rows can hold more or fewer boxes: the one that is nearest.
        let to = to.and_then(|to| self.grid.get(to)).and_then(|keys| {
            keys.get(((2 * at + 1) * keys.len() / (2 * many)).min(keys.len().checked_sub(1)?))
        });
        if let Some(key) = to.cloned() {
            self.picked.insert(View::Now, key);
        }
    }

    /// The next one, or the one before.
    fn step_by(&mut self, is_down: bool) {
        if let Some(sheet) = &mut self.sheet {
            if let Sheet::New { at, .. } = sheet {
                let by = if is_down { 1 } else { AGENTS.len() - 1 };
                *at = (*at + by) % AGENTS.len();
            }
            return;
        }
        let all = &self.keys_of_lines;
        let Some((me, _)) = &self.me else { return };
        let at = all.iter().position(|key| key == me).unwrap_or(0);
        let to = if is_down { (at + 1).min(all.len() - 1) } else { at.saturating_sub(1) };
        if let Some(key) = all.get(to).cloned() {
            let view = self.view();
            // The answer of a job that ends does not take these lines away.
            self.is_on_steps |= view == View::Page;
            self.picked.insert(view, key);
        }
    }

    /// The bottom line: as many keys as fit, and always how to see the rest.
    pub(super) fn key_bar(&self) -> Line {
        let one = |(key, says, _): &Bound| Line::new().bold(key).plain(" ").grey(says);
        // Beside a text that takes the whole window, the way back is that key.
        let stays = if self.page.is_some() && self.view() == View::Answer { "esc" } else { "?" };
        let help = self.keys.iter().find(|(key, ..)| *key == stays).map(one);
        let end = help.as_ref().map_or(0, |help| help.width() + 3);
        let mut parts: Vec<Line> = Vec::new();
        let mut taken = 1;
        for bound in self.keys.iter().filter(|(key, ..)| *key != stays) {
            let next = one(bound);
            if taken + next.width() + end >= self.columns {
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
