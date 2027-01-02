//! `rv browser`: the screen of the browser in this folder's box, live in a
//! window of the person's own browser, to watch or to take over.
//! `rv browser share <site>` signs it in to one website by hand, and
//! `rv browser forget <site>` signs it out and deletes the sign-in.
//!
//! All of it is a person's: the window can do whatever they can, also at the
//! sites they signed in to.

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::time::{Duration, Instant};

use rv_box::run::{AtWork, Run};
use rv_box::terminal::Interrupt;
use rv_browser::{Event, Logins, SOCKET, Said, Site, Watcher, Window};
use rv_core::{Error, Paths, Result};

use super::boxed::{INTERRUPTED, get_for_a_person, project};
use super::{keys::here, mcp::open_page};
use crate::args::Browser;
use crate::look::{self, Mark, Stage, Step, plain};
use crate::person;

/// How long a box may take to show its browser. One that just starts needs a
/// few seconds.
const TO_ANSWER: Duration = Duration::from_secs(20);
/// How long signing out may take: it waits for what the agent does just now.
const TO_FORGET: Duration = Duration::from_secs(15);
const LOOK: Duration = Duration::from_millis(100);
/// For the window to draw its last line.
const LAST_LINE: Duration = Duration::from_millis(300);

const EXAMPLE: &str = "staging.shop.com";

/// Opens an address in the person's own browser, and says whether it did.
type Opens<'a> = &'a dyn Fn(&str) -> bool;

pub(super) fn show(action: Option<Browser>, paths: &Paths) -> Result<ExitCode> {
    let site = match &action {
        None => None,
        Some(Browser::Share { site }) => Some(named(site.as_deref(), "share")?),
        Some(Browser::Forget { site }) => Some(named(site.as_deref(), "forget")?),
    };
    person::check(match action {
        None => "watch the box's browser",
        Some(Browser::Share { .. }) => "sign the box's browser in to a website",
        Some(Browser::Forget { .. }) => "sign the box's browser out of a website",
    })?;
    let (project, _) = project(&here()?, paths)?;
    match (action, &site) {
        (Some(Browser::Forget { .. }), Some(site)) => forget(site, &project, paths),
        _ => watch(site.as_ref(), &project, paths, &open_page),
    }
}

/// The website that a person means.
fn named(typed: Option<&str>, verb: &'static str) -> Result<Site> {
    let try_this = match verb {
        "share" => "rv browser share staging.shop.com",
        _ => "rv browser forget staging.shop.com",
    };
    let usage = |what, try_this| Error::Usage { what, try_this: Some(try_this) };
    let Some(typed) = typed else {
        return Err(usage(format!("Name the site to {verb}, such as {EXAMPLE}."), try_this));
    };
    if Site::is_local(typed) {
        let what = "Your own localhost pages need no sharing.\nTake over in the box's browser, \
                    and sign in there.";
        return Err(usage(what.to_owned(), "rv browser"));
    }
    Site::parse(typed)
        .ok_or_else(|| usage(format!("{} isn't a website's name.", plain(typed)), try_this))
}

/// The boxes of this project that run, the newest first.
fn boxes(project: &Path, paths: &Paths) -> Result<Vec<AtWork>> {
    let mut boxes = Run::others(paths)?.at_work;
    boxes.retain(|one| one.record.copy.project == project);
    boxes.sort_by_key(|one| std::cmp::Reverse(one.record.started_at));
    Ok(boxes)
}

/// How watching ended.
#[derive(Debug, PartialEq, Eq)]
enum End {
    /// The window was closed, or Ctrl-C typed.
    Closed {
        is_typed: bool,
    },
    Shared {
        lost: Option<String>,
    },
    Unshared,
    Refused(String),
    /// Its files could not be had, and this is why.
    NotHere(String),
    /// The box is gone, and its browser with it.
    Gone,
    Silent,
}

/// What happens while the window is open.
enum Happened {
    Box(Option<Vec<u8>>),
    Window(Event),
}

fn watch(site: Option<&Site>, project: &Path, paths: &Paths, opens: Opens<'_>) -> Result<ExitCode> {
    look::header("browser", &look::place(project, paths.home()));
    let boxes = boxes(project, paths)?;
    let Some(one) = boxes.first() else {
        return Ok(no_box(site, paths));
    };
    let agent = look::agent(one.record.host);
    let command = format!("rv {}", super::boxed::host_command(one.record.host));

    let interrupt = Interrupt::listen();
    let got = get_for_a_person(paths, &Stage::new(), &|| !interrupt.is_typed());
    let end = match got {
        None => Ok(End::Closed { is_typed: true }),
        Some(Err(why)) => Ok(End::NotHere(why)),
        Some(Ok(())) => session(&one.folder, site, agent, &interrupt, opens),
    };
    let code = match (end?, site) {
        (End::Closed { .. }, None) => {
            look::result(Mark::Done, "Closed", &format!("{agent} keeps the browser"));
            0
        }
        (End::Closed { is_typed }, Some(_)) => {
            let why = if is_typed { "you stopped it" } else { "the window was closed" };
            look::result(Mark::Stopped, "Nothing was shared", why);
            if is_typed { INTERRUPTED } else { 1 }
        }
        (End::Shared { lost }, site) => {
            let site = site.map_or("the site", Site::name);
            look::success(&format!("Signed in to {site}"), "only for this project");
            look::detail(&format!("{agent} can use the site, not read the login."));
            if let Some(why) = lost {
                look::point("It ends with this box: rv could not keep it.");
                look::detail(&plain(&why));
            } else {
                look::next("Sign out again", &format!("rv browser forget {site}"));
            }
            0
        }
        (End::Unshared, _) => {
            look::result(Mark::Stopped, "Nothing was shared", "");
            1
        }
        (End::Refused(why), _) => {
            look::result(Mark::Stopped, &plain(&why), "");
            1
        }
        (End::NotHere(why), site) => {
            look::result(Mark::Stopped, "rv couldn't get the browser", &why);
            let again =
                site.map_or("rv browser".to_owned(), |site| format!("rv browser share {site}"));
            look::next("Try again", &again);
            1
        }
        (End::Gone, _) => {
            look::result(Mark::Stopped, "The box stopped, and its browser with it", "");
            1
        }
        (End::Silent, _) => {
            look::result(Mark::Stopped, "The box's browser didn't answer", "");
            look::next(&format!("End {agent} and start it again"), &command);
            1
        }
    };
    Ok(ExitCode::from(code))
}

fn no_box(site: Option<&Site>, paths: &Paths) -> ExitCode {
    look::result(Mark::Stopped, "No box is running for this folder", "");
    let elsewhere = Run::others(paths).map(|others| others.at_work).unwrap_or_default();
    if let Some(one) = elsewhere.first().map(|one| &one.record) {
        let place = look::place(&one.copy.project, paths.home());
        look::detail(&format!("{} has one in {place}.", look::agent(one.host)));
    }
    let then = if site.is_some() { "Start one, then share" } else { "Start one, then look again" };
    look::next(then, "rv claude");
    ExitCode::FAILURE
}

/// Shows the browser until somebody or something ends it.
fn session(
    folder: &Path,
    site: Option<&Site>,
    agent: &str,
    interrupt: &Interrupt,
    opens: Opens<'_>,
) -> Result<End> {
    let stage = Stage::new();
    let step = stage.act("Browser", "Finding the box's browser");
    shown(folder, site, interrupt, &mut |window| {
        let has_opened = opens(&window.address());
        invite(window, has_opened, &stage, &step, site, agent);
    })
}

/// The browser of a box in a window, for a screen that has no line for it.
/// `opened` gets the address when no window could be opened for it. It ends
/// with the window, with the box or with this process.
pub(super) fn beside(
    folder: &Path,
    paths: &Paths,
    opened: &dyn Fn(Option<String>),
) -> std::result::Result<(), String> {
    get_for_a_person(paths, &Stage::silent(), &|| true).unwrap_or(Ok(()))?;
    let end = shown(folder, None, &Interrupt::default(), &mut |window| {
        let address = window.address();
        opened(if open_page(&address) { None } else { Some(address) });
    });
    match end {
        Ok(End::Gone) => Err("The box stopped, and its browser with it".to_owned()),
        Ok(End::Silent) => Err("The box's browser didn't answer".to_owned()),
        Ok(_) => Ok(()),
        Err(why) => Err(why.to_string()),
    }
}

/// `rv app browser`: the browser of this project's first box, in rv's Mac
/// app. The address goes to the app as one JSON line, and the app shows the
/// page in its own window. It ends with the box or when the app lets go.
pub(super) fn for_app(paths: &Paths) -> Result<ExitCode> {
    person::check("watch the box's browser")?;
    let (project, _) = project(&here()?, paths)?;
    let Some(one) = boxes(&project, paths)?.into_iter().next() else {
        look::data(&serde_json::json!({ "error": "No box of this project is open." }).to_string());
        return Ok(ExitCode::from(1));
    };
    let interrupt = Interrupt::listen();
    if let Some(Err(why)) = get_for_a_person(paths, &Stage::silent(), &|| !interrupt.is_typed()) {
        look::data(&serde_json::json!({ "error": why }).to_string());
        return Ok(ExitCode::from(1));
    }
    let end = shown(&one.folder, None, &interrupt, &mut |window| {
        look::data_now(&serde_json::json!({ "window": window.address() }).to_string());
    })?;
    let error = match end {
        End::Gone => "The box stopped, and its browser with it.",
        End::Silent => "The box's browser didn't answer.",
        _ => return Ok(ExitCode::SUCCESS),
    };
    look::data(&serde_json::json!({ "error": error }).to_string());
    Ok(ExitCode::from(1))
}

/// `opens` is called once, when there is something to see.
fn shown(
    folder: &Path,
    site: Option<&Site>,
    interrupt: &Interrupt,
    opens: &mut dyn FnMut(&Window),
) -> Result<End> {
    let (happens, happened) = channel();
    let begin = Instant::now();
    let hears = happens.clone();
    let Some(watcher) = connect(folder, interrupt, move |line| {
        let _ = hears.send(Happened::Box(line));
    }) else {
        return Ok(if interrupt.is_typed() {
            End::Closed { is_typed: true }
        } else if folder.exists() {
            End::Silent
        } else {
            End::Gone
        });
    };
    let window = Window::open(move |event| {
        let _ = happens.send(Happened::Window(event));
    })?;
    let (mut is_open, mut is_signing) = (false, false);
    loop {
        if interrupt.is_typed() {
            return Ok(End::Closed { is_typed: true });
        }
        if !is_open && begin.elapsed() > TO_ANSWER {
            return Ok(End::Silent);
        }
        let line = match happened.recv_timeout(LOOK) {
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) | Ok(Happened::Box(None)) => return Ok(End::Gone),
            Ok(Happened::Window(Event::Said(line))) => {
                watcher.say(&line);
                continue;
            }
            Ok(Happened::Window(Event::Opened)) => {
                // Asked for only once the window can show it.
                if let Some(site) = site {
                    watcher.share(site);
                }
                continue;
            }
            Ok(Happened::Window(Event::Closed)) => return Ok(End::Closed { is_typed: false }),
            Ok(Happened::Box(Some(line))) => line,
        };
        window.show(&line);
        match Said::read(&line) {
            Said::State { is_signing: signs, .. } => {
                is_signing = signs;
                if !is_open {
                    is_open = true;
                    opens(&window);
                }
            }
            Said::Shared { lost } if site.is_some() => {
                std::thread::sleep(LAST_LINE);
                return Ok(End::Shared { lost });
            }
            Said::Unshared if site.is_some() => return Ok(End::Unshared),
            // Refused before there was a sign-in. Later the window says it.
            Said::Error(why) if site.is_some() && !is_signing => return Ok(End::Refused(why)),
            _ => {}
        }
    }
}

/// Waits for the browser of a box that may just start.
fn connect(
    folder: &Path,
    interrupt: &Interrupt,
    hears: impl FnMut(Option<Vec<u8>>) + Clone + Send + 'static,
) -> Option<Watcher> {
    let begin = Instant::now();
    let socket = folder.join(SOCKET);
    while begin.elapsed() < TO_ANSWER && !interrupt.is_typed() && folder.exists() {
        if let Ok(watcher) = Watcher::connect(&socket, hears.clone()) {
            return Some(watcher);
        }
        std::thread::sleep(LOOK);
    }
    None
}

/// Says what a person can do in the window.
fn invite(
    window: &Window,
    has_opened: bool,
    stage: &Stage,
    step: &Step,
    site: Option<&Site>,
    agent: &str,
) {
    let place = if has_opened { "in the window that just opened" } else { "on that page" };
    if !has_opened {
        // The address says who may look, so it is shown only when no window
        // could be opened for it.
        let address = format!("  {}", window.address());
        let ask = "  Open this in your browser, once:".to_owned();
        stage.print(&[ask, address, String::new()]);
    }
    let paused = format!("{agent} is paused until you finish.");
    let (doing, more) = match site {
        Some(site) => (
            format!("Sign in to {site}"),
            [place, "", &paused, "Only this site, only for this project."].to_vec(),
        ),
        None => (
            format!("Live {place}"),
            ["take over there, or just watch", "", "Ctrl-C closes it"].to_vec(),
        ),
    };
    if stage.is_live() {
        step.doing(&doing);
        step.more(&more);
    } else {
        let mut lines = vec![format!("  {doing}")];
        lines.extend(more.iter().map(|line| format!("  {line}")));
        stage.print(&lines);
    }
}

/// Through every box of the project whose browser runs, which signs its open
/// pages out too, and in rv's own folder.
fn forget(site: &Site, project: &Path, paths: &Paths) -> Result<ExitCode> {
    let logins = Logins::of(project, paths);
    let kept = logins.sites();
    let is_kept = kept.contains(site);
    let mut known: Vec<String> = kept.iter().map(|site| site.name().to_owned()).collect();
    let mut was_there = is_kept;
    let mut wrong = Vec::new();
    {
        let stage = Stage::new();
        let step = stage.act("Browser", &format!("Signing out of {site}"));
        for one in &boxes(project, paths)? {
            let place = one.folder.join(SOCKET);
            match forget_there(place, site, is_kept, &mut known) {
                There::Forgot => was_there = true,
                There::HadNone => {}
                There::Silent => wrong.push(format!(
                    "{}'s box did not answer. It stays signed in until {0} ends.",
                    look::agent(one.record.host)
                )),
            }
        }
        step.shown();
    }
    // Also after a box did: one that renews it now writes nothing any more.
    logins.forget(site)?;
    if !was_there {
        look::result(Mark::Stopped, &format!("This project has no login for {site}"), "");
        known.sort();
        known.dedup();
        if !known.is_empty() {
            look::detail(&format!("It has {}.", look::and(&known)));
        }
        return Ok(ExitCode::FAILURE);
    }
    look::success("Signed out and deleted", site.name());
    wrong.iter().for_each(|wrong| look::point(wrong));
    Ok(ExitCode::from(u8::from(!wrong.is_empty())))
}

/// What became of a sign-in in one box.
enum There {
    Forgot,
    HadNone,
    Silent,
}

/// Signs one box out. `known` gets the sites it is signed in to.
fn forget_there(socket: PathBuf, site: &Site, is_kept: bool, known: &mut Vec<String>) -> There {
    let (hears, heard) = channel();
    let Ok(watcher) = Watcher::connect(&socket, move |line| {
        let _ = hears.send(line);
    }) else {
        // Its service has not started yet, or is gone, and the sign-in with
        // it.
        return There::HadNone;
    };
    let begin = Instant::now();
    let mut is_asked = false;
    while let Some(line) = next(&heard, begin) {
        let Some(line) = line else { return There::HadNone };
        match Said::read(&line) {
            Said::State { sites, .. } if !is_asked => {
                let has = sites.iter().any(|one| one == site.name());
                known.extend(sites);
                if !has && !is_kept {
                    return There::HadNone;
                }
                watcher.forget(site);
                is_asked = true;
            }
            Said::Forgot { .. } => return There::Forgot,
            _ => {}
        }
    }
    There::Silent
}

/// What a box says next. `None` when it takes too long.
fn next(heard: &Receiver<Option<Vec<u8>>>, begin: Instant) -> Option<Option<Vec<u8>>> {
    let rest = TO_FORGET.checked_sub(begin.elapsed())?;
    match heard.recv_timeout(rest) {
        Ok(line) => Some(line),
        Err(RecvTimeoutError::Disconnected) => Some(None),
        Err(RecvTimeoutError::Timeout) => None,
    }
}

#[cfg(test)]
mod tests;
