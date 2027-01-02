//! `rv term`: what every agent does now, and all that rv remembers of them.
//!
//! [`reader`] looks at the disk in a thread of its own and makes a
//! [`world::World`] of it: [`facts`] gathers, [`jobs`] tells one job from the
//! next, and [`story`] says in lines what each did. [`state::Term`] knows
//! where the person is and what a key does, [`draw`] and the files beside it
//! make lines of both, and here is the loop between them and the terminal.
//!
//! It only watches. The keys that change something ask rv's own files, never
//! what a box says.

mod answer;
mod boxes;
mod brief;
mod draw;
mod facts;
mod feed;
mod jobs;
mod last;
mod list;
mod log;
mod markdown;
mod named;
mod now;
mod page;
mod reader;
mod sheet;
mod side;
mod state;
mod story;
#[cfg(test)]
mod tests;
mod world;

use std::collections::HashMap;
use std::io::BufRead as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::terminal::{Interrupt, Terminal};
use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Host, Paths, Result};
use rv_undo::{Copy, Keeper, PutBack};

use super::{boxed, browser, undo};
use crate::hook::project;
use crate::look::{self, Window};
use crate::person;
use last::Last;
use reader::{Ask, Reader};
use state::{Act, Deed, Sheet, Term, Toast};
use world::{Did, Since, World, much_of};

pub(super) use feed::show as feed;

/// From here on a list has the picked line's facts beside it.
const WIDE: usize = 110;
/// Below it a line has no room for more than the thing itself.
const SMALL: usize = 60;
/// How wide the box with those facts is.
const BESIDE: usize = 43;

/// Long enough to see that something is put back.
const LEAST: Duration = Duration::from_millis(620);
/// How long the first screen waits for the logs. After that it shows what it
/// has.
const FIRST: Duration = Duration::from_millis(1200);

pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    person::check("open rv term")?;
    let here = std::env::current_dir().ok();
    let reader = Reader::start(paths, here.clone());
    let world = reader.first(FIRST).unwrap_or_else(|| World::empty(Timestamp::now()));
    let mut term = Term::new(world);
    let last = Last::load(&paths.term());
    (term.looked, term.seen) = (last.looked, last.seen);
    term.here = here.as_deref().and_then(|here| place_here(here, paths));
    let (says, hears) = channel();
    let mut live = Live { paths, reader, says, hears, asked: Vec::new() };
    loop {
        let window = Window::open()
            .ok_or_else(|| Error::NotHere("This terminal can't show a whole window.".to_owned()))?;
        match live.watch(&mut term, window) {
            None => {
                Last::of(&term).save(&paths.term());
                return Ok(ExitCode::SUCCESS);
            }
            Some((host, project)) => live.start(&mut term, host, &project),
        }
    }
}

/// The project that this folder is in, when an agent can get a box for it.
fn place_here(here: &Path, paths: &Paths) -> Option<(PathBuf, String)> {
    project(here)?;
    let (project, _) = boxed::project(here, paths).ok()?;
    let place = look::place(&project, paths.home());
    Some((project, place))
}

/// What a thread that does something has to say.
enum Heard {
    /// Nothing was put back: these copies have later edits that the preview
    /// did not name yet.
    Later(HashMap<String, Since>),
    /// The files are back, or not.
    Undone(state::Toast),
    /// The browser of a box is open, or why it is not.
    Browser(state::Toast),
    /// Boxes are closed, and what came home.
    Closed(state::Toast),
}

struct Live<'a> {
    paths: &'a Paths,
    reader: Reader,
    says: Sender<Heard>,
    hears: Receiver<Heard>,
    /// The copies that the reader looks after.
    asked: Vec<String>,
}

impl Live<'_> {
    /// Draws and takes keys until the person leaves, or starts an agent that
    /// needs the window.
    fn watch(&mut self, term: &mut Term, mut window: Window) -> Option<(Host, PathBuf)> {
        let clock = Instant::now();
        let mut drawn: Option<(i64, (usize, usize))> = None;
        let mut is_due = true;
        loop {
            if let Some(world) = self.reader.news() {
                term.learn(world);
                is_due = true;
            }
            for heard in self.hears.try_iter() {
                match heard {
                    Heard::Later(since) => term.warn(since),
                    Heard::Undone(toast) => {
                        term.sheet = None;
                        term.toast = Some(toast);
                        self.reader.ask(Ask::Copies);
                    }
                    Heard::Browser(toast) => term.toast = Some(toast),
                    Heard::Closed(toast) => {
                        term.sheet = None;
                        term.toast = Some(toast);
                    }
                }
                is_due = true;
            }
            term.world.now = Timestamp::now();
            let moment = (term.world.now.as_second(), Window::size());
            if is_due || term.is_moving() || drawn != Some(moment) {
                let lines = term.draw(moment.1.0, moment.1.1);
                window.draw(&lines, clock.elapsed());
                drawn = Some(moment);
            }
            self.ask_since(term);
            let key = window.next();
            is_due = key.is_some();
            match key.and_then(|key| term.press(key)) {
                None => {}
                Some(Deed::Quit) => return None,
                Some(Deed::Start(host, project)) => return Some((host, project)),
                Some(Deed::PutBack(copies)) => self.put_back(term, copies),
                Some(Deed::Browser(id)) => self.open_browser(term, &id),
                Some(Deed::Close(ids)) => self.close_boxes(&ids),
                Some(Deed::Copy(text)) => copy(term, &text, &text),
                Some(Deed::CopyAnswer(text)) => {
                    copy(term, &text, "the whole answer, as Markdown");
                }
            }
        }
    }

    /// The person may put something back: which of its files were changed
    /// since?
    fn ask_since(&mut self, term: &Term) {
        let asks = term.keys.iter().find_map(|(.., act)| match act {
            Act::Ask(job, steps) => Some((job, steps)),
            _ => None,
        });
        let (job, steps) = match (&term.sheet, asks) {
            (Some(Sheet::Undo { job, steps, since: None }), _) => (job, steps),
            // Known before the person asks.
            (None, Some(asks)) => asks,
            _ => return,
        };
        let copies = term.world.copies(job, steps);
        if copies != self.asked {
            self.reader.ask(Ask::Since(copies.clone()));
            self.asked = copies;
        }
    }

    fn put_back(&self, term: &Term, copies: Vec<String>) {
        let (words, named) = (Words::of(term), term.world.since.clone());
        let (paths, says) = (self.paths.clone(), self.says.clone());
        std::thread::spawn(move || {
            let begin = Instant::now();
            let later = not_named(&copies, &named, &paths);
            if !later.is_empty() {
                let _ = says.send(Heard::Later(later));
                return;
            }
            let toast = undone(&copies, words, &paths);
            std::thread::sleep(LEAST.saturating_sub(begin.elapsed()));
            let _ = says.send(Heard::Undone(Toast { at: Instant::now(), ..toast }));
        });
    }

    /// Closes boxes beside the screen, which shows the sheet until then.
    fn close_boxes(&self, ids: &[String]) {
        let (paths, says, ids) = (self.paths.clone(), self.says.clone(), ids.to_vec());
        std::thread::spawn(move || {
            let begin = Instant::now();
            let (is_good, words) = super::boxes::close_for_term(&ids, &paths);
            std::thread::sleep(LEAST.saturating_sub(begin.elapsed()));
            let toast = Toast {
                is_good,
                is_plain: false,
                says: words,
                note: String::new(),
                at: Instant::now(),
            };
            let _ = says.send(Heard::Closed(toast));
        });
    }

    fn open_browser(&self, term: &mut Term, id: &str) {
        // The folder comes from rv's own list of boxes.
        let boxes = rv_box::run::Run::others(self.paths).map(|others| others.at_work);
        let Some(one) = boxes.unwrap_or_default().into_iter().find(|one| one.id() == id) else {
            return term.say(false, "This box is over, and its browser with it.", "");
        };
        term.say(true, "Opening its browser", "");
        let (paths, says) = (self.paths.clone(), self.says.clone());
        std::thread::spawn(move || {
            let tell = |is_good: bool, words: &str, note: &str| {
                let _ = says.send(Heard::Browser(toast(is_good, words, note)));
            };
            let opened = |address: Option<String>| match address {
                None => tell(true, "Its browser is open in a window of yours.", ""),
                Some(address) => tell(false, "Open this in your browser:", &address),
            };
            if let Err(why) = browser::beside(&one.folder, &paths, &opened) {
                tell(false, &format!("{}.", why.trim_end_matches('.')), "");
            }
        });
    }

    /// Lends the window to an agent. Its own start and receipt stay in the
    /// terminal's history.
    fn start(&self, term: &mut Term, host: Host, project: &Path) {
        let word = boxed::host_command(host);
        let terminal = Terminal::now();
        // Ctrl-C is for the agent.
        let _interrupt = Interrupt::listen();
        let program = std::env::current_exe().map_err(Error::file("Finding", Path::new("rv")));
        let ended = program.and_then(|program| {
            let mut child = Command::new(program);
            child.arg(word).current_dir(project);
            child.status().map_err(Error::file("Starting", Path::new(COMMAND_NAME)))
        });
        if let Some(terminal) = &terminal {
            terminal.restore();
        }
        match ended {
            Ok(status) if status.success() => {}
            Ok(_) => {
                // Why stands above, and must not go away unread.
                look::blank();
                look::detail("Press Enter to go back to rv term.");
                let _ = std::io::stdin().lock().lines().next();
            }
            Err(why) => term.say(false, &look::plain(&why.to_string()), ""),
        }
    }
}

fn copy(term: &mut Term, text: &str, what: &str) {
    if look::copy(text) {
        term.say(true, "Copied", what);
    } else {
        term.say(false, "It could not be copied.", what);
    }
}

fn toast(is_good: bool, says: &str, note: &str) -> Toast {
    Toast {
        is_good,
        is_plain: false,
        says: says.to_owned(),
        note: note.to_owned(),
        at: Instant::now(),
    }
}

/// What to say when all of it is back.
struct Words {
    says: String,
    note: String,
}

impl Words {
    fn of(term: &Term) -> Option<Self> {
        let Some(Sheet::Undo { job, steps, .. }) = &term.sheet else { return None };
        let job = term.world.job(job)?;
        let steps: Vec<_> = steps.iter().filter_map(|id| job.step(id)).collect();
        let first = steps.first()?;
        let much = much_of(&steps);
        // What a box brought home is told by its project.
        Some(match (first.did == Did::Home, first.is_undone()) {
            (true, true) => {
                Self { says: format!("What the box changed is in {} again", job.place), note: much }
            }
            (true, false) => {
                Self { says: format!("{} is as it was before the box", job.place), note: much }
            }
            (false, true) => {
                Self { says: "It is as it was before the undo".to_owned(), note: String::new() }
            }
            (false, false) => {
                let backs = steps.iter().filter_map(|step| step.back.as_ref());
                let names: Vec<String> = backs.map(world::Back::thing).collect();
                let are =
                    if much.starts_with("1 ") || much.starts_with("a ") { "is" } else { "are" };
                Self { says: format!("{much} {are} back"), note: names.join(", ") }
            }
        })
    }
}

/// The later edits that would go, and that the person has not read of: the
/// preview is quicker than the look at the files, and somebody may write while
/// it is open.
fn not_named(
    ids: &[String],
    named: &HashMap<String, Since>,
    paths: &Paths,
) -> HashMap<String, Since> {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let later = ids.iter().filter_map(|id| {
        let copy = undo::by_now(&keeper, keeper.find(id).ok()?);
        Some((id.clone(), later(&keeper, &copy, paths.home())?))
    });
    later.filter(|(id, since)| named.get(id) != Some(since)).collect()
}

/// What was changed after this copy was made.
fn later(keeper: &Keeper, copy: &Copy, home: &Path) -> Option<Since> {
    let (says, what) = undo::changed_after(copy, &keeper.changed_since(copy).later, home)?;
    Some(Since { says, what })
}

/// Puts the copies back, one after the other, and says what came of it.
fn undone(ids: &[String], words: Option<Words>, paths: &Paths) -> Toast {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let (mut left, mut did, mut says) = (Vec::new(), false, None);
    for id in ids {
        let done = keeper.find(id).and_then(|copy| {
            let copy = undo::by_now(&keeper, copy);
            Ok((keeper.put_back(&copy.id)?, copy))
        });
        let (done, copy): (PutBack, _) = match done {
            Ok(done) => done,
            Err(why) => {
                // An older copy could put its files over what this one keeps.
                left.push(look::plain(&why.to_string()));
                break;
            }
        };
        let is_whole = done.left.is_empty() && copy.missing.is_empty();
        left.extend(copy.missing.iter().chain(&done.left).map(|one| look::plain(one)));
        if let Some((what, _)) = undo::back(&done, &copy, is_whole, paths.home()) {
            did = true;
            says.get_or_insert(what);
        }
    }
    match (did, left.first(), words) {
        (true, None, Some(words)) => toast(true, &words.says, &words.note),
        (true, None, None) => toast(true, &says.unwrap_or_default(), ""),
        (true, Some(why), _) => {
            let says = says.filter(|_| ids.len() == 1).unwrap_or_else(|| "Some is back".to_owned());
            toast(false, &format!("{says}, but not everything."), why)
        }
        (false, None, _) => toast(true, "Everything is already as it was", ""),
        (false, Some(why), _) => toast(false, "Nothing was put back.", why),
    }
}
