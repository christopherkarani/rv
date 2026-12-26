//! `rv term`: what every agent does now, and all that rv remembers of them.
//!
//! [`reader`] looks at the disk in a thread of its own and makes a
//! [`world::World`] of it ([`facts`]). [`state::Term`] knows where the person
//! is and what a key does, [`draw`] and the files beside it make lines of
//! both, and here is the loop between them and the terminal.
//!
//! It only watches. The keys that change something ask rv's own files, never
//! what a box says.

mod brief;
mod details;
mod draw;
mod facts;
mod log;
mod now;
mod page;
mod reader;
mod sheet;
mod state;
#[cfg(test)]
mod tests;
mod world;

use std::io::BufRead as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::terminal::{Interrupt, Terminal};
use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Host, Paths, Result};
use rv_undo::Keeper;

use super::{boxed, browser, undo};
use crate::hook::project;
use crate::look::{self, Window};
use crate::person;
use reader::{Ask, Reader};
use state::{Deed, Sheet, Term};
use world::{Did, World};

/// From here on a list has the picked line's facts beside it.
const WIDE: usize = 110;
/// Below it a line has no room for more than the thing itself.
const SMALL: usize = 60;
/// How wide those facts are.
const SUMMARY: usize = 39;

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
    term.here = here.as_deref().and_then(|here| place_here(here, paths));
    let (says, hears) = channel();
    let mut live = Live { paths, reader, says, hears, asked: None };
    loop {
        let window = Window::open()
            .ok_or_else(|| Error::NotHere("This terminal can't show a whole window.".to_owned()))?;
        match live.watch(&mut term, window) {
            None => return Ok(ExitCode::SUCCESS),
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
    /// The files are back, or not.
    Undone(state::Toast),
    /// The browser of a box is open, or why it is not.
    Browser(state::Toast),
}

struct Live<'a> {
    paths: &'a Paths,
    reader: Reader,
    says: Sender<Heard>,
    hears: Receiver<Heard>,
    /// The copy that the reader looks after.
    asked: Option<String>,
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
                    Heard::Undone(toast) => {
                        term.sheet = None;
                        term.toast = Some(toast);
                        self.reader.ask(Ask::Copies);
                    }
                    Heard::Browser(toast) => term.toast = Some(toast),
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
                Some(Deed::PutBack(copy)) => self.put_back(term, copy),
                Some(Deed::Browser(id)) => self.open_browser(term, &id),
                Some(Deed::Copy(text)) => {
                    if look::copy(&text) {
                        term.say(true, "Copied", &text);
                    } else {
                        term.say(false, "It could not be copied.", &text);
                    }
                }
            }
        }
    }

    /// The person looks at something that can come back: which of its files
    /// were changed since?
    fn ask_since(&mut self, term: &Term) {
        let copy = term.undoable().and_then(|(run, step, _)| {
            let back = term.world.run(&run)?.step(&step)?.back.as_ref()?;
            Some(back.copy.clone())
        });
        if copy != self.asked {
            if let Some(copy) = &copy {
                self.reader.ask(Ask::Since(copy.clone()));
            }
            self.asked = copy;
        }
    }

    fn put_back(&self, term: &Term, copy: String) {
        // What a box brought home is told by its project.
        let home = term.sheet.as_ref().and_then(|sheet| match sheet {
            Sheet::Undo { run, step, .. } => {
                let run = term.world.run(run)?;
                let step = run.step(step).filter(|step| step.did == Did::Home)?;
                let back = step.back.as_ref()?;
                let says = if back.undone {
                    format!("What the box changed is in {} again", run.place)
                } else {
                    format!("{} is as it was before the box", run.place)
                };
                Some((says, back.much.clone()))
            }
            _ => None,
        });
        let (paths, says) = (self.paths.clone(), self.says.clone());
        std::thread::spawn(move || {
            let begin = Instant::now();
            let toast = undone(&copy, home, &paths);
            std::thread::sleep(LEAST.saturating_sub(begin.elapsed()));
            let _ = says.send(Heard::Undone(state::Toast { at: Instant::now(), ..toast }));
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

fn toast(is_good: bool, says: &str, note: &str) -> state::Toast {
    state::Toast { is_good, says: says.to_owned(), note: note.to_owned(), at: Instant::now() }
}

/// Puts a copy back and says what came of it.
fn undone(id: &str, home: Option<(String, String)>, paths: &Paths) -> state::Toast {
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let done = keeper.find(id).and_then(|copy| {
        let copy = undo::by_now(&keeper, copy);
        Ok((keeper.put_back(&copy.id)?, copy))
    });
    let (done, copy) = match done {
        Ok(done) => done,
        Err(why) => return toast(false, "Nothing was put back.", &look::plain(&why.to_string())),
    };
    let is_whole = done.left.is_empty() && copy.missing.is_empty();
    let left = copy.missing.iter().chain(&done.left).next().map(|one| look::plain(one));
    match (undo::back(&done, &copy, is_whole, paths.home()), home) {
        (Some(_), Some((says, much))) if is_whole => toast(true, &says, &much),
        (Some((says, files)), _) if is_whole => toast(true, &says, &files.unwrap_or_default()),
        (Some((says, _)), _) => {
            let says = format!("{says}, but not everything.");
            toast(false, &says, &left.unwrap_or_default())
        }
        (None, _) if is_whole => toast(true, "Everything is already as it was", ""),
        (None, _) => toast(false, "Nothing was put back.", &left.unwrap_or_default()),
    }
}
