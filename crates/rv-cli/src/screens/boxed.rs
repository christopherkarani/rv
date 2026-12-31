//! `rv claude`, `rv codex`, `rv opencode`, `rv pi`, `rv agy`: one word starts
//! an agent in a box of its own, on a copy of this project. When the agent
//! ends, the box does too, and the work is home.

mod browser;
mod end;
mod inside;
mod seat;
mod start;
mod watch;

pub(super) use browser::get_for_a_person;

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use rv_box::engine::Engine;
use rv_box::homes::SignIns;
use rv_box::run::{self, Away, Run};
use rv_box::terminal::{Interrupt, Quiet, Terminal};
use rv_core::{Error, Host, Paths, Result};

pub(super) use end::judged_again;
pub(super) use inside::servers as servers_outside;
pub(super) use inside::{MOST_STOPS, is_id};
pub(crate) use inside::{is_inside, make_scratch, name_of_this, start as start_inside};
pub(super) use watch::end_alone;
pub(crate) use watch::watch;

use super::keys::here;
use crate::analytics::{self, What};
use crate::look::{self, Header, Mark, Stage, Tone, bold, grey, line, plain, typed};
use crate::person;
use start::{NotStarted, Start};

/// What rv calls itself with inside a box, and to wait next to one. Nobody
/// types these.
pub(crate) const INSIDE: &str = "box-inside";
pub(crate) const WATCH: &str = "box-watch";

/// How often a running box's sign-in is made the same as every project's. Two
/// open boxes renew it at the same moment, and the second one needs the new
/// file at once.
const KEEPS_SIGN_IN: Duration = Duration::from_secs(1);

const COMPUTER: &str = if cfg!(target_os = "macos") { "Mac" } else { "Computer" };
pub(super) const THIS_COMPUTER: &str =
    if cfg!(target_os = "macos") { "this Mac" } else { "this computer" };

/// As a shell reports a program that Ctrl-C ended.
pub(super) const INTERRUPTED: u8 = 130;

pub(super) fn show(host: Host, typed: &[OsString], paths: &Paths) -> Result<ExitCode> {
    let agent = rv_box::agent(host)
        .ok_or_else(|| Error::NotHere(format!("rv has no box for {}.", look::agent(host))))?;
    let (project, start_in) = project(&here()?, paths)?;
    let interrupt = Interrupt::listen();
    let terminal = Terminal::now();
    let mut stage = Stage::beside();
    let others = Run::others(paths)?;
    run::clear_gone(paths);

    let folders = Folders::load(paths);
    let has_image = Engine::installed(paths).has_image();
    if has_image && folders.know(&project) {
        stage.be_brief();
    }
    let place = look::place(&project.join(&start_in), paths.home());
    let word = host_command(host);
    stage.print(&[Header::new(word, &place).tone(Tone::Green).line(), String::new()]);
    stage.title(&format!("rv {word} · starting"));
    if let Some(terminal) = &terminal {
        terminal.hide_typing();
    }
    stage.in_one_line();
    if !others.left.is_empty() {
        let step = stage.act("Tidied", "Tidying");
        let away = watch::tidy(paths, others.left);
        drop(step);
        stage.print(&tidied(&away, paths));
    }

    let start = Start {
        host,
        agent,
        typed,
        paths,
        project: &project,
        start_in: &start_in,
        stage: &stage,
        interrupt: &interrupt,
    };
    let clock = Instant::now();
    let started = start.begin(others.count);
    let mut started = match started {
        Ok(started) => started,
        Err(why) => {
            analytics::tell(&What::Box { host, came_up: Err(why.step()) }, paths);
            stage.print(&not_started(&why, host));
            stage.title(&place);
            stage.rest();
            if let Some(terminal) = &terminal {
                terminal.show_typing();
            }
            let code = matches!(why, NotStarted::Stopped(_)).then_some(INTERRUPTED);
            return Ok(ExitCode::from(code.unwrap_or(1)));
        }
    };
    folders.add(&project, paths);
    let came_up = Ok(clock.elapsed().as_secs());
    analytics::tell(&What::Box { host, came_up }, paths);
    stage.rest();
    // From here on the terminal is the agent's.
    if let Some(terminal) = &terminal {
        terminal.show_cursor();
    }
    let home = started.record.home(paths);
    let sign_ins = SignIns::of(paths, host, &home);
    let _ = started.run.talk().go();
    let status = keeping(sign_ins, || started.child.wait());
    if let Some(terminal) = &terminal {
        terminal.restore();
    }
    let _quiet = Quiet::begin();
    let stage = Stage::beside();
    stage.in_one_line();
    stage.title(&place);
    end::end(started, &stage, paths);
    Ok(ExitCode::from(status.map_or(1, super::run::code)))
}

/// While the box runs, its sign-in and every other project's stay one: an
/// agent that renews it gives the new one to the rest, and one that signs out
/// does it for all.
fn keeping<T>(mut sign_ins: SignIns, runs: impl FnOnce() -> T) -> T {
    let (is_over, wakes) = (Mutex::new(false), Condvar::new());
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let mut over = is_over.lock().unwrap_or_else(PoisonError::into_inner);
            while !*over {
                sign_ins.keep(false);
                let waited = wakes.wait_timeout(over, KEEPS_SIGN_IN);
                over = waited.unwrap_or_else(PoisonError::into_inner).0;
            }
            // What the agent did last.
            sign_ins.keep(true);
        });
        let ended = runs();
        *is_over.lock().unwrap_or_else(PoisonError::into_inner) = true;
        wakes.notify_all();
        ended
    })
}

/// The nearest folder at or above this one with a repository in it, and
/// where this one is in it.
pub(super) fn project(here: &Path, paths: &Paths) -> Result<(PathBuf, PathBuf)> {
    let home = paths.home().canonicalize().unwrap_or_else(|_| paths.home().to_owned());
    if home.starts_with(here) {
        return Err(Error::Usage {
            what: "Go to a project first.\nA box gets a copy of the folder it starts in, and this \
                   one holds all of your files."
                .to_owned(),
            try_this: Some("cd ~/my-project"),
        });
    }
    let project = here
        .ancestors()
        .take_while(|folder| !home.starts_with(folder))
        .find(|folder| folder.join(".git").symlink_metadata().is_ok())
        .unwrap_or(here);
    let inside = here.strip_prefix(project).unwrap_or(Path::new(""));
    Ok((project.to_owned(), inside.to_owned()))
}

fn project_name(project: &Path) -> String {
    let name = project.file_name().unwrap_or_default().to_string_lossy();
    look::cut(&plain(&name), 30)
}

/// The command that made a box, as the screens say it.
pub(super) const fn host_command(host: Host) -> &'static str {
    match rv_box::agent(host) {
        Some(agent) => agent.program,
        None => host.word(),
    }
}

/// `rv claude`
pub(super) fn command(host: Host) -> String {
    format!("rv {}", host_command(host))
}

/// `✓ Tidied    7 files of Claude's came home to ~/api · rv undo there takes them back`
fn tidied(away: &[Away], paths: &Paths) -> Vec<String> {
    let mut lines = Vec::new();
    for one in away {
        let (mark, text) = told(one, paths);
        lines.push(line(mark, "Tidied", &text, ""));
    }
    if lines.is_empty() {
        lines.push(line(Mark::Done, "Tidied", "a start that was cut off", ""));
    }
    lines
}

/// What became of a box that ended by itself.
fn told(away: &Away, paths: &Paths) -> (Mark, String) {
    let (name, place) = (look::agent(away.host), look::place(&away.project, paths.home()));
    match &away.landed {
        Err(why) => {
            (Mark::Partly, format!("{name}'s work for {place} still waits: {}", plain(why)))
        }
        Ok(landed) if landed.is_nothing() && landed.held.is_empty() => {
            (Mark::Done, format!("{name}'s box for {place} · it had changed nothing"))
        }
        Ok(landed) => {
            let mut text = landed_files(landed);
            text = format!("{text} of {name}'s came home to {place}");
            if let Some(held) = end::held_and_why(landed, paths.home()) {
                text.push_str(&format!(" · held {held}"));
            }
            (Mark::Done, text)
        }
    }
}

pub(super) fn landed_files(landed: &rv_box::home::Landed) -> String {
    match (landed.files, landed.commits) {
        (0, commits) if commits > 0 => look::count(commits, "commit", "commits"),
        (files, _) => look::count(files, "file", "files"),
    }
}

/// What bare `rv` says once about boxes that ended with nobody there. It waits
/// for a person: an agent that types `rv` must not use it up.
pub(super) fn while_away(paths: &Paths) -> Vec<String> {
    if person::check("").is_err() {
        return Vec::new();
    }
    // A box that changed nothing is no news to who closed its window.
    let has_news = |one: &Away| match &one.landed {
        Ok(landed) => {
            !landed.is_nothing()
                || !landed.held.is_empty()
                || !end::news(one.host, landed).is_empty()
        }
        Err(_) => true,
    };
    let mut away = Away::read(paths);
    away.retain(has_news);
    if away.is_empty() {
        return Vec::new();
    }
    let mut lines = vec![format!("  {}", bold("While you were away"))];
    for one in away {
        let (name, place) = (look::agent(one.host), look::place(&one.project, paths.home()));
        let at = look::ago(one.at, jiff::Timestamp::now());
        let head = format!("{name} in {place} ended when its window closed");
        let mark = if one.landed.is_ok() { Mark::Done } else { Mark::Partly };
        lines.push(look::beside(&format!("  {mark} {head}"), &grey(&at)));
        let mut under = |text: &str| {
            lines.extend(look::wrapped(text, 4).iter().map(|line| format!("    {}", grey(line))));
        };
        match &one.landed {
            Ok(landed) => {
                let mut said = "Nothing had changed.".to_owned();
                if !landed.is_nothing() {
                    said = format!("Brought home {}.", landed_files(landed));
                }
                if landed.kept.is_some() {
                    said.push_str(&format!(" {} there takes it back.", typed("rv undo")));
                }
                under(&said);
                if let Some(held) = end::held_and_why(landed, paths.home()) {
                    let lets_in = landed.held.iter().any(|one| one.runs.is_some());
                    let then = if lets_in {
                        format!(" {} shows it, and can let it in.", typed("rv held"))
                    } else {
                        String::new()
                    };
                    under(&format!("Held {held}.{then}"));
                }
                lines.extend(end::news(one.host, landed).iter().map(|line| format!("  {line}")));
            }
            Err(why) => {
                under(&plain(why));
                under(&format!(
                    "The work is kept. The next {} brings it home.",
                    typed(&command(one.host))
                ));
            }
        }
    }
    lines.push(String::new());
    lines
}

fn not_started(why: &NotStarted, host: Host) -> Vec<String> {
    let command = command(host);
    match why {
        NotStarted::Stopped(kept) => {
            let kept = kept.as_ref().map_or(String::new(), |kept| format!(" · {kept}"));
            let say = if kept.is_empty() { "Start it again" } else { "Pick it up" };
            vec![
                line(Mark::Stopped, "Stopped", &format!("nothing started{kept}"), ""),
                String::new(),
                look::way(say, &command),
            ]
        }
        NotStarted::Failed { label, why, then } => {
            let mut lines = look::lines(Mark::Stopped, label, &plain(why));
            let mut next = look::way("See what is wrong", "rv doctor");
            if let Some((what, say)) = then {
                lines.push(format!("  {}", grey(what)));
                next = look::way(say, &command);
            }
            lines.extend([String::new(), next]);
            lines
        }
    }
}

/// The folders in which a box has started before, one on each line.
struct Folders(String);

impl Folders {
    fn load(paths: &Paths) -> Self {
        Self(std::fs::read_to_string(Self::at(paths)).unwrap_or_default())
    }

    fn at(paths: &Paths) -> PathBuf {
        paths.boxes().join("folders")
    }

    fn know(&self, project: &Path) -> bool {
        self.0.lines().any(|line| Path::new(line) == project)
    }

    /// Only the look of the next start depends on it.
    fn add(&self, project: &Path, paths: &Paths) {
        if !self.know(project) {
            let _ = std::fs::write(Self::at(paths), format!("{}{}\n", self.0, project.display()));
        }
    }
}
