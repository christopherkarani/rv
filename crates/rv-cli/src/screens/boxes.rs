//! `rv box`: every open box, and closing one or all of them from outside.
//!
//! Closing ends a box as the agent's end would, only sooner: the step it is on
//! is cut off, what it changed so far comes home, and `rv undo` takes that
//! back. Files that this computer would run by themselves wait in `rv held`,
//! since nobody is at the box's window to say yes. Only a person closes a box:
//! one agent must not end another one's work.

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use jiff::{Timestamp, ToSpan as _};
use rv_box::engine::Engine;
use rv_box::home::Landed;
use rv_box::journal::Journal;
use rv_box::run::{AtWork, Away, Run};
use rv_core::{Error, Host, Paths, Result};
use rv_log::{Entry, Event};
use serde_json::json;

use super::boxed::{self, THIS_COMPUTER, end_alone, landed_files};
use super::keys::here;
use super::log;
use crate::look::{
    self, Key, List, Mark, Question, Row, SPINNER, Stage, agent, beside, bold, green, grey, pad,
    plain, typed,
};
use crate::person;

pub(super) const COMMAND: &str = "rv box";

/// What only a person may do.
const DEED: &str = "close a box";
/// A box whose agent did nothing for so long is quiet, as in `rv term`.
const QUIET_AFTER: Duration = Duration::from_secs(10 * 60);
/// How long a box may take to end and bring its work home.
const PATIENCE: Duration = Duration::from_secs(180);
/// How often the closing window looks whether the work is home.
const LOOKS: Duration = Duration::from_millis(200);
/// How long a count of what a box changed stands, so that a big project is
/// not walked twice a second.
const COUNT_STANDS: Duration = Duration::from_secs(5);

const CLOSE: Key = Key::Letter('x');
const CLOSE_ALL: Key = Key::Letter('X');
const FOOT: &str = "↑↓ move   x close   X close all   esc";

/// What a box does now, as far as its own log says. Its words are the
/// agent's: they are only shown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Now {
    /// A command, when one runs.
    Working(Option<String>),
    /// The agent waits for an answer.
    Waits,
    /// Nothing since then.
    Quiet(Timestamp),
    /// No rv looks after it: its work did not come home.
    Left,
}

/// One open box.
#[derive(Debug, Clone)]
struct Open {
    id: String,
    host: Host,
    project: PathBuf,
    started: Timestamp,
    now: Now,
    /// The files it changed so far, when they could be counted.
    files: Option<usize>,
    /// `None` for one that was left behind.
    at_work: Option<AtWork>,
}

/// Reads the boxes again and again, and each agent's log only from where it
/// was before.
#[derive(Default)]
struct Looker {
    /// One for each home.
    journals: HashMap<PathBuf, Journal>,
    /// The newest line of each box.
    last: HashMap<String, Entry>,
    /// The files each box changed so far, and when they were counted.
    counted: HashMap<String, (Instant, Option<usize>)>,
}

impl Looker {
    fn all(&mut self, paths: &Paths) -> Result<Vec<Open>> {
        let others = Run::others(paths)?;
        let mut all: Vec<Open> = Vec::new();
        for one in others.at_work {
            all.push(Open {
                id: one.id().to_owned(),
                host: one.record.host,
                project: one.record.copy.project.clone(),
                started: one.record.started_at,
                now: Now::Quiet(one.record.started_at),
                files: self.count(one.id(), &one.record.copy),
                at_work: Some(one),
            });
        }
        // Their locks go with `others`, so that a start may tidy them meanwhile.
        for run in &others.left {
            let Some(record) = run.record() else { continue };
            let files = self.count(&run.id, &record.copy);
            all.push(Open {
                id: run.id.clone(),
                host: record.host,
                project: record.copy.project,
                started: record.started_at,
                now: Now::Left,
                files,
                at_work: None,
            });
        }
        drop(others.left);
        self.read(paths, &all);
        let now = Timestamp::now();
        for one in &mut all {
            if one.now != Now::Left {
                one.now = now_of(self.last.get(&one.id), one.started, now);
            }
        }
        all.sort_by_key(|one| (one.now == Now::Left, one.started));
        Ok(all)
    }

    /// The files a box changed so far, as at its homecoming, without `.git`.
    fn count(&mut self, id: &str, copy: &rv_box::ProjectCopy) -> Option<usize> {
        if let Some((at, files)) =
            self.counted.get(id).filter(|(at, _)| at.elapsed() < COUNT_STANDS)
        {
            let _ = at;
            return *files;
        }
        let changes = rv_box::home::Homecoming::so_far(copy).ok();
        let files =
            changes.map(|all| all.iter().filter(|one| !one.path.starts_with(".git")).count());
        self.counted.insert(id.to_owned(), (Instant::now(), files));
        files
    }

    /// The new lines of the agents' logs, each to its box.
    fn read(&mut self, paths: &Paths, all: &[Open]) {
        let now = Timestamp::now();
        let month = |at: Timestamp| at.strftime("%Y-%m").to_string();
        let mut months = vec![month(now)];
        if let Ok(before) = now.checked_sub(24.hours()) {
            months.insert(0, month(before));
        }
        months.dedup();
        for host in Host::ALL {
            let of_host: Vec<&Open> =
                all.iter().filter(|one| one.host == host && one.at_work.is_some()).collect();
            if of_host.is_empty() {
                continue;
            }
            let mut homes: Vec<PathBuf> = of_host
                .iter()
                .filter_map(|one| one.at_work.as_ref().map(|work| work.record.home(paths)))
                .collect();
            homes.sort();
            homes.dedup();
            let mut lines = Vec::new();
            for home in homes {
                let journal =
                    self.journals.entry(home.clone()).or_insert_with(|| Journal::of(home));
                lines.extend(months.iter().flat_map(|month| journal.look(month)));
            }
            for line in lines {
                let Ok(entry) = serde_json::from_slice::<Entry>(&line) else { continue };
                // An older rv in a box names none, and then there must be one.
                let id = match &entry.in_box {
                    Some(id) => of_host.iter().find(|one| one.id == *id),
                    None if of_host.len() == 1 => {
                        of_host.first().filter(|one| entry.at >= one.started)
                    }
                    None => None,
                };
                if let Some(one) = id {
                    let is_newer = self.last.get(&one.id).is_none_or(|last| last.at <= entry.at);
                    if is_newer {
                        self.last.insert(one.id.clone(), entry);
                    }
                }
            }
        }
    }
}

/// What a box does, from its newest line.
pub(super) fn now_of(last: Option<&Entry>, started: Timestamp, now: Timestamp) -> Now {
    let Some(last) = last else { return Now::Quiet(started) };
    match &last.event {
        Event::Waits { .. } => return Now::Waits,
        Event::Answered { .. } => return Now::Quiet(last.at),
        _ => {}
    }
    let since = now.duration_since(last.at).unsigned_abs();
    if since > QUIET_AFTER {
        return Now::Quiet(last.at);
    }
    match &last.event {
        Event::Judged { kind, what, stopped: false, .. } if kind == "shell" => {
            Now::Working(Some(what.clone()))
        }
        _ => Now::Working(None),
    }
}

pub(super) fn show(
    close: Option<(Option<PathBuf>, bool)>,
    json: bool,
    paths: &Paths,
) -> Result<ExitCode> {
    let mut looker = Looker::default();
    match close {
        None => list(&mut looker, json, paths),
        Some((folder, all)) => close_from_line(&mut looker, folder.as_deref(), all, paths),
    }
}

fn list(looker: &mut Looker, json: bool, paths: &Paths) -> Result<ExitCode> {
    let all = looker.all(paths)?;
    if json {
        all.iter().for_each(|one| look::data(&log::escaped(&as_json(one))));
        return Ok(ExitCode::SUCCESS);
    }
    if all.is_empty() {
        look::header("box", "");
        nothing_open();
        return Ok(ExitCode::SUCCESS);
    }
    if !person::is_here() {
        look::header("box", &format!("{} open", all.len()));
        for one in &all {
            look::say(&row(one, paths, Timestamp::now()));
        }
        look::blank();
        look::detail("Only a person can close a box, in their own terminal.");
        look::next("Close one", "rv box close ~/my-project");
        return Ok(ExitCode::SUCCESS);
    }
    open(looker, all, paths)
}

fn nothing_open() {
    look::result(Mark::Off, "No box is open", "");
    look::next("Start one", "rv claude");
}

/// The list stays open until the person leaves, or no box is left.
fn open(looker: &mut Looker, all: Vec<Open>, paths: &Paths) -> Result<ExitCode> {
    let all = RefCell::new(all);
    let looker = RefCell::new(looker);
    let mut at = 0;
    loop {
        let shown = all.borrow().len();
        if shown == 0 {
            look::header("box", "");
            nothing_open();
            return Ok(ExitCode::SUCCESS);
        }
        look::header("box", &format!("{shown} open"));
        let rows = |all: &[Open]| -> Vec<Row> {
            let now = Timestamp::now();
            all.iter()
                .map(|one| Row { id: one.id.clone(), ..Row::new(row(one, paths, now)) })
                .collect()
        };
        let mut list = List::new(rows(&all.borrow()), FOOT);
        list.pick(at);
        let below = |at: usize| all.borrow().get(at).map(fate).unwrap_or_default();
        let again = || {
            let mut looker = looker.borrow_mut();
            if let Ok(new) = looker.all(paths) {
                *all.borrow_mut() = new;
            }
            rows(&all.borrow())
        };
        let (picked, key) = list.watch(&[CLOSE, CLOSE_ALL], &below, Some(&again));
        at = picked;
        if key == Key::Leave {
            list.leave();
            return Ok(ExitCode::SUCCESS);
        }
        list.clear();
        let chosen: Vec<Open> = match key {
            CLOSE => all.borrow().get(at).cloned().into_iter().collect(),
            _ => all.borrow().clone(),
        };
        if key == CLOSE_ALL {
            close_all(&chosen, paths)?;
        } else {
            close_one(&chosen, paths)?;
        }
        look::blank();
        let fresh = looker.borrow_mut().all(paths)?;
        *all.borrow_mut() = fresh;
    }
}

/// `rv box close`, `rv box close ~/shop`, `rv box close --all`.
fn close_from_line(
    looker: &mut Looker,
    folder: Option<&Path>,
    all: bool,
    paths: &Paths,
) -> Result<ExitCode> {
    person::check(DEED)?;
    let open = looker.all(paths)?;
    if all {
        look::header("box close --all", &format!("{} open", open.len()));
        if open.is_empty() {
            nothing_open();
            return Ok(ExitCode::SUCCESS);
        }
        close_all(&open, paths)?;
        return Ok(ExitCode::SUCCESS);
    }
    let here = here()?;
    let folder = match folder {
        Some(folder) => here.join(folder),
        None => here,
    };
    let folder = folder.canonicalize().map_err(Error::file("Finding", &folder))?;
    let (project, _) = boxed::project(&folder, paths)?;
    let place = look::place(&project, paths.home());
    look::header("box close", &place);
    let in_it: Vec<Open> = open.into_iter().filter(|one| same(&one.project, &project)).collect();
    match in_it.len() {
        0 => {
            look::result(Mark::Off, &format!("No box is open in {place}"), "");
            look::next("See them all", COMMAND);
        }
        1 => close_one(&in_it, paths)?,
        _ => close_all(&in_it, paths)?,
    }
    Ok(ExitCode::SUCCESS)
}

fn same(one: &Path, other: &Path) -> bool {
    let real = |path: &Path| path.canonicalize().unwrap_or_else(|_| path.to_owned());
    real(one) == real(other)
}

/// The folder, in a column that leaves a narrow window room for what the box
/// does.
fn place_column(one: &Open, paths: &Paths) -> String {
    let wide = if look::room_beside(0) < 70 { 10 } else { 20 };
    pad(&look::cut(&look::place(&one.project, paths.home()), wide), wide + 2)
}

/// `  ● Claude    ~/shop          running npm test             18 min`
fn row(one: &Open, paths: &Paths, now: Timestamp) -> String {
    let mark = match one.now {
        Now::Working(_) => green(&SPINNER.to_string()),
        Now::Waits | Now::Left => Mark::Partly.to_string(),
        Now::Quiet(_) => Mark::Off.to_string(),
    };
    let place = place_column(one, paths);
    let left = format!("  {mark} {}{}{}", pad(agent(one.host), 10), place, grey(&doing(one)));
    beside(&left, &grey(&how_long(one, now)))
}

/// `running npm test`, `waits for you`
fn doing(one: &Open) -> String {
    match &one.now {
        Now::Working(Some(what)) => look::cut(&format!("running {}", plain(what)), 34),
        Now::Working(None) => "working".to_owned(),
        Now::Waits => "waits for you".to_owned(),
        Now::Quiet(at) => format!("quiet since {}", look::clock(*at)),
        Now::Left => "work waits to come home".to_owned(),
    }
}

fn how_long(one: &Open, now: Timestamp) -> String {
    look::long(now.duration_since(one.started).unsigned_abs())
}

/// What closing the picked one would do, before anything is pressed.
fn fate(one: &Open) -> Vec<String> {
    let lines: Vec<String> = match &one.now {
        Now::Working(what) => {
            let what = what.as_deref().map_or_else(
                || "what it is doing now".to_owned(),
                |what| look::cut(&plain(what), 40),
            );
            vec![
                format!("{}{what}{}", grey("If you close it, "), grey(" is cut off.")),
                grey(
                    format!(
                        "{} {}",
                        comes_home(one.files, " so far"),
                        takes_back(one.files, "", "")
                    )
                    .trim_end(),
                ),
            ]
        }
        Now::Left => vec![
            grey("rv could not bring this home when it ended."),
            grey(&match one.files {
                Some(0) => "Closing tidies it away now.".to_owned(),
                Some(files) => {
                    format!("Closing brings its {} home now.", look::count(files, "file", "files"))
                }
                None => "Closing brings its work home now.".to_owned(),
            }),
        ],
        Now::Waits | Now::Quiet(_) if one.files == Some(0) => {
            vec![grey("Nothing is running, and it changed nothing.")]
        }
        Now::Waits | Now::Quiet(_) => vec![
            grey(&format!(
                "Nothing is running. {},",
                comes_home(one.files, "").trim_end_matches('.')
            )),
            grey(&takes_back(one.files, "", "and ")),
        ],
    };
    lines.iter().map(|line| format!("  {line}")).collect()
}

/// `The 4 files it changed so far come home.`
fn comes_home(files: Option<usize>, so_far: &str) -> String {
    match files {
        Some(0) => format!("It changed nothing{so_far}."),
        Some(1) => format!("The 1 file it changed{so_far} comes home."),
        Some(files) => format!("The {files} files it changed{so_far} come home."),
        None => format!("What it changed{so_far} comes home."),
    }
}

/// `rv undo there takes them back.`, when anything comes home.
fn takes_back(files: Option<usize>, there: &str, before: &str) -> String {
    let them = match files {
        Some(0) => return String::new(),
        Some(1) | None => "it",
        Some(_) => "them",
    };
    format!("{before}rv undo{there} takes {them} back.")
}

fn is_working(one: &Open) -> bool {
    matches!(one.now, Now::Working(_))
}

/// Closes one box, after one question when its agent still works.
fn close_one(chosen: &[Open], paths: &Paths) -> Result<()> {
    let Some(one) = chosen.first() else { return Ok(()) };
    let place = look::place(&one.project, paths.home());
    if is_working(one) {
        let doing = match &one.now {
            Now::Working(Some(what)) => format!("is running {}", look::cut(&plain(what), 40)),
            _ => "is still working".to_owned(),
        };
        look::say(&format!(
            "  {} {}",
            Mark::On,
            bold(&format!("{} in {place} {doing}.", agent(one.host)))
        ));
        let home = comes_home(one.files, " so far");
        let back = takes_back(one.files, " there", "and ");
        if back.is_empty() {
            look::detail(&format!("Closing cuts that off. {home}"));
        } else {
            look::detail(&format!("Closing cuts that off. {},", home.trim_end_matches('.')));
            look::detail(&back);
        }
        look::blank();
        if !person::agrees(DEED, &Question::no("Close it anyway?"))? {
            look::detail(&format!("Nothing changed. {} is still working.", agent(one.host)));
            return Ok(());
        }
    }
    close_these(chosen, paths)
}

/// Closes every one of them, after one question.
fn close_all(chosen: &[Open], paths: &Paths) -> Result<()> {
    let count = look::count(chosen.len(), "box closes", "boxes close");
    look::say(&format!("  {}", bold(&format!("{count}."))));
    let who = if chosen.len() == 1 { "it" } else { "they" };
    look::detail(&format!("What {who} changed comes home, and rv undo takes it back."));
    look::blank();
    for one in chosen {
        let place = place_column(one, paths);
        let (mark, what) = match &one.now {
            Now::Working(Some(what)) => (
                Mark::On,
                look::paint(
                    look::Tone::Amber,
                    &look::cut(&format!("{} is cut off", plain(what)), 40),
                ),
            ),
            Now::Working(None) => {
                (Mark::On, look::paint(look::Tone::Amber, "what it does now is cut off"))
            }
            _ => (if one.now == Now::Left { Mark::Partly } else { Mark::Off }, grey(&doing(one))),
        };
        look::say(&format!("  {mark} {}{}{what}", pad(agent(one.host), 10), place));
    }
    look::blank();
    let ask = if chosen.len() == 1 {
        "Close it?".to_owned()
    } else {
        format!("Close all {}?", chosen.len())
    };
    if !person::agrees(DEED, &Question::no(&ask))? {
        look::detail("Nothing changed.");
        return Ok(());
    }
    close_these(chosen, paths)
}

/// What became of one box.
enum Closed {
    Home(Box<Away>),
    /// It ended before rv got to it.
    Gone,
    /// It is still on its way home.
    Later,
    /// Its folder went without a word: an rv from before this one runs it,
    /// and its own window tells what came home.
    Elsewhere,
}

/// Closes them side by side, a row each, and says what came home.
fn close_these(chosen: &[Open], paths: &Paths) -> Result<()> {
    let stage = Stage::new();
    let (tell, told) = mpsc::channel();
    let mut steps = Vec::new();
    for (number, one) in chosen.iter().enumerate() {
        let place = look::place(&one.project, paths.home());
        steps.push(Some(stage.step("Box", &format!("Stopping the box in {place}"))));
        let (one, paths, tell) = (one.clone(), paths.clone(), tell.clone());
        std::thread::spawn(move || {
            let _ = tell.send((number, close(&one, &paths)));
        });
    }
    drop(tell);
    let mut failed = None;
    let mut ways = Vec::new();
    for (number, closed) in told {
        if let Some(step) = steps.get_mut(number).and_then(Option::take) {
            drop(step);
        }
        let Some(one) = chosen.get(number) else { continue };
        let place = look::place(&one.project, paths.home());
        let lines = match closed {
            Ok(closed) => said(one, &place, closed, &mut ways),
            Err(why) => {
                let text = look::plainly(&why, paths.home());
                failed.get_or_insert(why);
                vec![format!(
                    "{} {}  {}",
                    Mark::Stopped,
                    bold(&format!("{place} is still open")),
                    grey(&text)
                )]
            }
        };
        stage.print(&lines);
    }
    drop(stage);
    match ways.first() {
        Some((say, command)) => look::next(say, command),
        None if failed.is_some() => look::next("Try again", COMMAND),
        None => {}
    }
    Ok(())
}

/// The lines for one box that was closed, and what the person may want next.
fn said(one: &Open, place: &str, closed: Closed, ways: &mut Vec<(String, String)>) -> Vec<String> {
    let done = |note: &str| {
        format!("{} {}  {}", Mark::Done, bold(&format!("{place} is closed")), grey(note))
    };
    let away = match closed {
        Closed::Home(away) => *away,
        Closed::Gone => return vec![done("it had ended already")],
        Closed::Elsewhere => return vec![done("its own window says what came home")],
        Closed::Later => {
            ways.push(("Hear when it is home".to_owned(), "rv".to_owned()));
            return vec![done("its work is still on the way home")];
        }
    };
    let landed = match away.landed {
        Ok(landed) => landed,
        Err(why) => {
            ways.push(("Bring it home with the next start".to_owned(), boxed::command(one.host)));
            let why = plain(&why);
            return vec![
                format!(
                    "{} {}  {}",
                    Mark::Partly,
                    bold(&format!("{place} is closed")),
                    grey("its work still waits")
                ),
                format!("  {}", grey(&why)),
            ];
        }
    };
    let note = if landed.is_nothing() {
        "it had changed nothing".to_owned()
    } else {
        format!("{} came home", landed_files(&landed))
    };
    let mut lines = vec![done(&note)];
    lines.extend(held(&landed));
    if landed.kept.is_some() {
        let command = if chosen_here(&one.project) {
            "rv undo".to_owned()
        } else {
            format!("cd {} && rv undo", typed_place(place))
        };
        ways.push(("Take it back".to_owned(), command));
    }
    lines
}

/// A place that can be typed. A shell reads `~` only outside quotes.
fn typed_place(place: &str) -> String {
    match place.strip_prefix("~/") {
        Some(rest) => format!("~/{}", look::quoted(rest)),
        None if place == "~" => place.to_owned(),
        None => look::quoted(place),
    }
}

fn chosen_here(project: &Path) -> bool {
    here().is_ok_and(|here| here.starts_with(project) || same(&here, project))
}

/// `◐ .husky/pre-commit would run on this Mac at every commit, so it waits in rv held`
fn held(landed: &Landed) -> Option<String> {
    let first = landed.held.first()?;
    let text = match landed.held.len() {
        1 if first.runs.is_some() => {
            let why = plain(&first.why).replace("this computer", THIS_COMPUTER);
            format!(
                "{} {why}, so it waits in {}",
                plain(&first.path.display().to_string()),
                typed("rv held")
            )
        }
        1 => format!("{} waits in {}", plain(&first.path.display().to_string()), typed("rv held")),
        more => format!("{} wait in {}", look::count(more, "file", "files"), typed("rv held")),
    };
    Some(format!("  {} {text}", Mark::Partly))
}

/// Closes a box and waits until its work is home.
fn close(one: &Open, paths: &Paths) -> Result<Closed> {
    let Some(at_work) = &one.at_work else {
        // Nobody looks after it: this rv brings it home itself.
        let Some(run) = Run::take_over(paths, &one.id) else { return Ok(Closed::Gone) };
        return Ok(
            end_alone(paths, run).map_or(Closed::Gone, |(_, away)| Closed::Home(Box::new(away)))
        );
    };
    let cut_off = match &one.now {
        Now::Working(Some(what)) => what.as_str(),
        _ => "",
    };
    at_work.close(&Engine::installed(paths), cut_off)?;
    let began = Instant::now();
    let mut gone_for = 0_u8;
    while began.elapsed() < PATIENCE {
        if let Some(away) = Away::take(paths, &one.id) {
            return Ok(Closed::Home(Box::new(away)));
        }
        // The word is written before its folder goes.
        if at_work.folder.exists() {
            gone_for = 0;
        } else {
            gone_for = gone_for.saturating_add(1);
            if gone_for > 5 {
                return Ok(Away::take(paths, &one.id)
                    .map_or(Closed::Elsewhere, |away| Closed::Home(Box::new(away))));
            }
        }
        std::thread::sleep(LOOKS);
    }
    Ok(Closed::Later)
}

/// For `rv term`: closes the boxes with these ids, side by side, and says in
/// a few words what came home. Whether all went well.
pub(super) fn close_for_term(ids: &[String], paths: &Paths) -> (bool, String) {
    let mut looker = Looker::default();
    let open = looker.all(paths).unwrap_or_default();
    let chosen: Vec<Open> = open.into_iter().filter(|one| ids.contains(&one.id)).collect();
    if chosen.is_empty() {
        return (true, "That box is closed already.".to_owned());
    }
    let workers: Vec<_> = chosen
        .iter()
        .map(|one| {
            let (one, paths) = (one.clone(), paths.clone());
            std::thread::spawn(move || close(&one, &paths))
        })
        .collect();
    let (mut files, mut held, mut is_good) = (0, 0, true);
    let (mut left, mut later, mut elsewhere) = (0, 0, 0);
    for worker in workers {
        match worker.join() {
            Ok(Ok(Closed::Home(away))) => match away.landed {
                Ok(landed) => (files, held) = (files + landed.files, held + landed.held.len()),
                Err(_) => left += 1,
            },
            Ok(Ok(Closed::Gone)) => {}
            Ok(Ok(Closed::Later)) => later += 1,
            Ok(Ok(Closed::Elsewhere)) => elsewhere += 1,
            _ => is_good = false,
        }
    }
    let what = match chosen.as_slice() {
        [one] => format!("{} is closed", look::place(&one.project, paths.home())),
        all => format!("{} are closed", look::count(all.len(), "box", "boxes")),
    };
    let came = match files {
        0 => String::new(),
        files => format!(" · {} came home", look::count(files, "file", "files")),
    };
    let held = match held {
        0 => String::new(),
        held => format!(" · {held} wait in rv held"),
    };
    if !is_good {
        return (false, "A box did not close. rv box says which.".to_owned());
    }
    if later > 0 {
        let says = match chosen.as_slice() {
            [one] => format!(
                "{} is still closing. rv says when it is home.",
                look::place(&one.project, paths.home())
            ),
            _ => "A box is still closing. rv says when it is home.".to_owned(),
        };
        return (false, says);
    }
    if elsewhere > 0 && files == 0 {
        return (true, format!("{what} · its own window says what came home"));
    }
    if left > 0 {
        return (false, format!("{what}, but work still waits. The next start brings it home."));
    }
    (true, format!("{what}{came}{held}"))
}

fn as_json(one: &Open) -> serde_json::Value {
    let (now, doing, since) = match &one.now {
        Now::Working(what) => ("working", what.clone(), None),
        Now::Waits => ("waits", None, None),
        Now::Quiet(at) => ("quiet", None, Some(*at)),
        Now::Left => ("left", None, None),
    };
    json!({
        "id": one.id,
        "host": one.host,
        "project": one.project.display().to_string(),
        "started_at": one.started,
        "now": now,
        "doing": doing,
        "quiet_since": since,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(at: Timestamp, event: Event) -> Entry {
        Entry {
            id: "a1".into(),
            at,
            host: Some(Host::Claude),
            session: None,
            cwd: None,
            in_box: None,
            event,
        }
    }

    fn shell(what: &str) -> Event {
        Event::Judged {
            kind: "shell".into(),
            what: what.into(),
            stopped: false,
            stop: None,
            unread: Vec::new(),
            kept: None,
            not_kept: None,
            micros: 1,
            call: None,
            changes: Vec::new(),
        }
    }

    #[test]
    fn a_place_can_be_typed() {
        assert_eq!(typed_place("~/shop"), "~/shop");
        assert_eq!(typed_place("~/my shop"), "~/'my shop'");
        assert_eq!(typed_place("/srv/it's"), r"'/srv/it'\''s'");
        assert_eq!(typed_place("~"), "~");
    }

    #[test]
    fn a_box_says_what_it_does() {
        let now = Timestamp::from_second(10_000).unwrap();
        let started = Timestamp::from_second(1_000).unwrap();
        let just = Timestamp::from_second(9_900).unwrap();
        let long_ago = Timestamp::from_second(8_000).unwrap();
        assert_eq!(now_of(None, started, now), Now::Quiet(started));
        let running = entry(just, shell("npm test"));
        assert_eq!(now_of(Some(&running), started, now), Now::Working(Some("npm test".into())));
        let old = entry(long_ago, shell("npm test"));
        assert_eq!(now_of(Some(&old), started, now), Now::Quiet(long_ago));
        let waits = entry(long_ago, Event::Waits { words: "drop them?".into() });
        assert_eq!(now_of(Some(&waits), started, now), Now::Waits);
        let asked = entry(just, Event::Asked { words: "go on".into() });
        assert_eq!(now_of(Some(&asked), started, now), Now::Working(None));
    }
}
