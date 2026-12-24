//! From the agent's last line to the receipt.

use std::path::Path;
use std::time::Duration;

use anstyle::{AnsiColor, Style};
use jiff::Timestamp;
use rv_box::home::{Change, Homecoming, Landed, Landing, Lines};
use rv_box::run::{self, Record, Run};
use rv_box::talk::Note;
use rv_core::{Host, Paths, Result, new_id};
use rv_log::{Entry, Event, Log};
use rv_undo::Keeper;

use super::stage::{Stage, line, long};
use super::start::Started;
use super::{THIS_COMPUTER, command, host_command};
use crate::look::{self, BOLD, GREY, Mark, plain, typed};
use crate::person;

const GREEN: Style = AnsiColor::Green.on_default();
const RED: Style = AnsiColor::Red.on_default();

/// How many lines one kind of news gets.
const MOST: usize = 3;
/// How many stops of one box go into the log.
const MOST_STOPS: usize = 100;

/// The agent ended: ends its box, brings the work home and says what came.
pub(super) fn end(started: Started, stage: &Stage, paths: &Paths) {
    let Started { run, record, engine, watcher, began, proxy, .. } = started;
    let took = began.elapsed();
    drop(proxy);
    let step = stage.step("Stopped", "stopping the box");
    let landed = run.end_box(&engine).and_then(|()| {
        step.done("micro-VM");
        come_home(&record, stage, paths)
    });
    let stops = log_stops(paths, &run, &record);
    match landed {
        Ok(landed) => {
            stage.fold(&receipt(&record, &landed, &stops, took, paths));
            // Its folder is rv's own. The next start tries again.
            let _ = run.done();
        }
        Err(why) => {
            let name = look::agent(record.host);
            let work = look::place(&record.copy.work, paths.home());
            stage.keep_rows();
            stage.print(&[
                line(Mark::Stopped, "Home", &plain(&why.to_string()), ""),
                grey(&format!("{name}'s work is kept in {work}.")),
                look::way("bring it home with the next start:", &command(record.host)),
            ]);
        }
    }
    watcher.dismiss();
}

fn come_home(record: &Record, stage: &Stage, paths: &Paths) -> Result<Landed> {
    let mut work = Homecoming::look(&record.copy)?;
    let (coming, _) = counted(&work);
    let files = look::count(coming, "file", "files");
    let step = (coming > 0).then(|| stage.step("Home", &format!("bringing {files} home")));
    if let Some(step) = step {
        let (coming, lines) = counted(&work);
        step.done(&format!("{}{}", look::count(coming, "file", "files"), signed(lines)));
    }
    ask(&mut work, stage);
    let _turn = run::turn(paths, "landing")?;
    land(paths, record, work)
}

/// How many files come, and their lines.
fn counted(work: &Homecoming) -> (usize, Lines) {
    use rv_box::home::Fate;
    let mut lines = Lines::default();
    let mut files = 0;
    for change in work.changes.iter().filter(|change| change.fate == Fate::Lands) {
        files += 1;
        lines.added += change.lines.added;
        lines.removed += change.lines.removed;
    }
    (files, lines)
}

/// The one question: files that this computer would run by itself.
fn ask(work: &mut Homecoming, stage: &Stage) {
    let questions: Vec<(Change, &str)> =
        work.questions().map(|(change, when)| (change.clone(), when)).collect();
    for (change, when) in questions {
        let path = plain(&change.path.display().to_string());
        stage.print(&[format!(
            "{} {path} {GREY}would run on {THIS_COMPUTER} {when}{GREY:#}",
            Mark::Partly
        )]);
        // Without a person here, it waits.
        if !stage.is_live() || !person::agrees("  Let it in?").unwrap_or(false) {
            continue;
        }
        work.let_in(&change.path);
    }
}

/// Lands the work and writes it down. The caller has the turn.
pub(super) fn land(paths: &Paths, record: &Record, work: Homecoming) -> Result<Landed> {
    if work.is_empty() {
        return Ok(Landed::default());
    }
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let landing = Landing {
        keeper: &keeper,
        host: record.host,
        command: &command(record.host),
        held: &run::held(paths),
    };
    let landed = work.land(&record.copy, &landing)?;
    if !landed.is_nothing() {
        let at = Timestamp::now();
        let entry = Entry {
            id: landed.kept.clone().unwrap_or_else(|| new_id(at)),
            at,
            host: record.host,
            session: None,
            cwd: Some(record.copy.project.clone()),
            event: Event::BroughtHome { files: landed.files, kept: landed.kept.clone() },
        };
        let _ = Log::at(paths.log()).add(&entry);
    }
    Ok(landed)
}

/// Puts what rv stopped in the box into this computer's log, so that `rv
/// why` can tell. An agent could have written these itself; they are for
/// reading only.
pub(super) fn log_stops(paths: &Paths, run: &Run, record: &Record) -> Vec<Entry> {
    let Some(Note::Ended { stops }) = run.talk().heard() else { return Vec::new() };
    let is_id = |id: &str| (6..=16).contains(&id.len()) && id.chars().all(char::is_alphanumeric);
    let now = Timestamp::now();
    let mut all = Vec::new();
    for mut entry in stops.into_iter().take(MOST_STOPS) {
        if !matches!(entry.event, Event::Judged { stopped: true, .. }) || !is_id(&entry.id) {
            continue;
        }
        entry.host = record.host;
        entry.at = entry.at.clamp(record.started_at, now);
        entry.cwd = Some(record.copy.project.clone());
        if let Event::Judged { kept, .. } = &mut entry.event {
            *kept = None;
        }
        let _ = Log::at(paths.log()).add(&entry);
        all.push(entry);
    }
    all
}

/// The lines that stay.
fn receipt(
    record: &Record,
    landed: &Landed,
    stops: &[Entry],
    took: Duration,
    paths: &Paths,
) -> Vec<String> {
    let mut head = format!("{} {BOLD}{}{BOLD:#}", Mark::Done, command(record.host));
    if landed.is_nothing() && landed.held.is_empty() {
        head.push_str(&format!(" · nothing changed · {} {GREY}· box stopped{GREY:#}", long(took)));
        let mut lines = vec![head];
        lines.extend(stopped(stops));
        lines.extend(news(record.host, landed));
        return lines;
    }
    if landed.files > 0 {
        let files = look::count(landed.files, "file", "files");
        head.push_str(&format!(" · changed {files}{}", signed(landed.lines)));
    }
    if landed.commits > 0 {
        head.push_str(&format!(" · {}", look::count(landed.commits, "commit", "commits")));
    }
    head.push_str(&format!(" · {}", long(took)));
    let mut lines = vec![head];
    lines.extend(stopped(stops));
    lines.extend(news(record.host, landed));

    let mut last = Vec::new();
    if !landed.is_nothing() {
        last.push(format!("landed in {}", look::place(&record.copy.project, paths.home())));
    }
    last.push("box stopped".to_owned());
    if landed.kept.is_some() {
        last.push(format!("{} takes it back", typed("rv undo")));
    }
    lines.push(grey(&last.join(" · ")));
    if let Some(held) = held(landed, paths.home()) {
        lines.push(grey(&held));
    }
    lines
}

/// `✕ stopped 2: git push --force origin main · 1 more · rv why`
fn stopped(stops: &[Entry]) -> Option<String> {
    let last = stops.last()?;
    let what = look::cut(&super::super::log::says(&last.event, Path::new("/home/rv")), 40);
    let more = match stops.len() - 1 {
        0 => String::new(),
        more => format!("{more} more · "),
    };
    let why = typed("rv why");
    let all = stops.len();
    Some(format!(
        "{} {GREY}stopped {all}:{GREY:#} {what} {GREY}· {more}{why}{GREY:#}",
        Mark::Stopped
    ))
}

/// What a person should know about: both sides changed something, or it did
/// not come whole.
pub(super) fn news(host: Host, landed: &Landed) -> Vec<String> {
    let whose = format!("{}'s", host_command(host));
    let show = |path: &Path| plain(&path.display().to_string());
    let some = |path: String, what: String| format!("{} {path} {GREY}{what}{GREY:#}", Mark::Partly);
    let mut lines = Vec::new();
    lines.extend(few(&landed.beside, |(path, beside)| {
        let beside = beside.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let what =
            format!("you changed it too · yours stays, {whose} is beside it: {}", plain(&beside));
        some(show(path), what)
    }));
    lines.extend(few(&landed.branches, |(branch, beside)| {
        let what = format!("moved on both sides · yours stays, {whose} is {}", plain(beside));
        some(plain(branch), what)
    }));
    lines.extend(few(&landed.stayed, |path| {
        some(
            show(path),
            format!("you changed it, and {} deleted it · it stays", host_command(host)),
        )
    }));
    lines.extend(few(&landed.stand_ins, |path| {
        some(show(path), "has a stand-in where a key would be".to_owned())
    }));
    lines
}

/// The first few, and how many more there are.
fn few<T>(all: &[T], line: impl Fn(&T) -> String) -> Vec<String> {
    let mut lines: Vec<String> = all.iter().take(MOST).map(line).collect();
    if let Some(more) = all.len().checked_sub(MOST).filter(|more| *more > 0) {
        lines.push(grey(&format!("and {more} more like this")));
    }
    lines
}

/// `held .git/hooks/pre-commit in ~/.rv2/box/held/38n…`
pub(super) fn held(landed: &Landed, home: &Path) -> Option<String> {
    let first = landed.held.first()?;
    let what = match landed.held.len() {
        1 => plain(&first.path.display().to_string()),
        more => look::count(more, "file", "files"),
    };
    let place = landed.held_in.as_ref().map(|place| format!(" in {}", look::place(place, home)));
    // Several wait for their own reasons, and one can be told.
    let why =
        if landed.held.len() == 1 { format!(" · {}", plain(&first.why)) } else { String::new() };
    Some(format!("held {what}{}{why}", place.unwrap_or_default()))
}

/// ` +61 −12`
pub(super) fn signed(lines: Lines) -> String {
    let mut text = String::new();
    if lines.added > 0 {
        text.push_str(&format!(" {GREEN}+{}{GREEN:#}", lines.added));
    }
    if lines.removed > 0 {
        text.push_str(&format!(" {RED}−{}{RED:#}", lines.removed));
    }
    text
}

pub(super) fn grey(text: &str) -> String {
    format!("  {GREY}{text}{GREY:#}")
}
