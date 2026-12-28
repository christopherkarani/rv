//! From the agent's last line to the receipt.

use std::path::{Path, PathBuf};
use std::sync::PoisonError;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::home::{Change, Fate, Homecoming, Landed, Landing, Lines};
use rv_box::run::{self, Record, Run};
use rv_box::talk::{Note, Stopped};
use rv_core::{CallKind, Config, Host, Judgement, Paths, Result, Takes, ToolCall, Verdict, new_id};
use rv_guard::{Around, DEADLINE, judge_in_time};
use rv_log::{Came, Entry, Event, Log, MOST_FILES};
use rv_undo::Keeper;

use super::super::log;
use super::super::run::Calls;
use super::inside::{MOST_STOPS, is_id};
use super::start::Started;
use super::{THIS_COMPUTER, command, host_command};
use crate::look::{
    self, Mark, Question, Stage, Tone, beside, bold, green, grey, line, long, plain, red,
};
use crate::person;

/// How many lines one kind of news gets.
const MOST: usize = 3;

/// What there is to tell about a run.
struct Told<'a> {
    host: Host,
    /// What the agent was doing when somebody closed its box from outside.
    closed: Option<&'a str>,
    landed: &'a Landed,
    /// The first few files that came home.
    names: &'a [String],
    stops: &'a [Entry],
    calls: &'a Calls,
    took: Duration,
    home: &'a Path,
}

/// The agent ended: ends its box, brings the work home and says what came.
pub(super) fn end(started: Started, stage: &Stage, paths: &Paths) {
    let Started { run, record, engine, watcher, began, doors, calls, .. } = started;
    let took = began.elapsed();
    // Somebody may have closed it from another window. Nobody answers here then.
    let closed = run.closed();
    drop(doors.ports);
    // What a website renewed last is written down by then.
    drop(doors.browser);
    drop(doors.gets);
    drop(doors.proxy);
    // Some servers take seconds to end, and nobody has to watch that.
    let servers = std::thread::spawn(move || drop(doors.servers));
    let step = stage.act("Box", "Stopping the box");
    let landed = run.end_box(&engine).and_then(|()| {
        step.done("stopped");
        come_home(&run.id, &record, stage, paths, closed.is_none())
    });
    let stops = log_stops(paths, &run, &record);
    match landed {
        Ok((landed, names)) => {
            log_end(paths, &run.id, &record);
            let calls = std::mem::take(&mut *calls.lock().unwrap_or_else(PoisonError::into_inner));
            if closed.is_some() {
                leave_word(paths, &run.id, &record, Ok(landed.clone()));
            }
            let told = Told {
                host: record.host,
                closed: closed.as_deref(),
                landed: &landed,
                names: &names,
                stops: &stops,
                calls: &calls,
                took,
                home: paths.home(),
            };
            // The agent's last line or the question stays above.
            let mut lines = vec![String::new()];
            lines.extend(told.receipt());
            stage.fold(&lines);
            // Its folder is rv's own. The next start tries again.
            let _ = run.done();
        }
        Err(why) => {
            if closed.is_some() {
                leave_word(paths, &run.id, &record, Err(why.to_string()));
            }
            let name = look::agent(record.host);
            let work = look::place(&record.copy.work, paths.home());
            stage.keep_rows();
            stage.print(&[
                line(Mark::Stopped, "Home", &plain(&why.to_string()), ""),
                format!("  {}", grey(&format!("{name}'s work is kept in {work}."))),
                String::new(),
                look::way("Bring it home with the next start", &command(record.host)),
            ]);
        }
    }
    watcher.dismiss();
    let _ = servers.join();
}

/// For the window that closed the box: what became of it.
fn leave_word(
    paths: &Paths,
    id: &str,
    record: &Record,
    landed: std::result::Result<Landed, String>,
) {
    let (host, project) = (record.host, record.copy.project.clone());
    let _ = run::Away { host, project, at: Timestamp::now(), landed }.leave(paths, id);
}

/// What came home, the names of the first files, and whether there was a
/// question. Without anybody to ask, what would run here waits aside.
fn come_home(
    id: &str,
    record: &Record,
    stage: &Stage,
    paths: &Paths,
    may_ask: bool,
) -> Result<(Landed, Vec<String>)> {
    let mut work = Homecoming::look(&record.copy)?;
    let coming = lands(&work).count();
    if coming > 0 {
        let files = look::count(coming, "file", "files");
        stage.act("Home", &format!("Bringing {files} home")).done(&files);
    }
    if may_ask {
        ask(&mut work, stage);
    }
    let names = lands(&work).take(MOST).map(|one| plain(&one.path.display().to_string())).collect();
    let _turn = run::turn(paths, "landing")?;
    Ok((land(paths, id, record, work)?, names))
}

/// The files that come home as they are.
fn lands(work: &Homecoming) -> impl Iterator<Item = &Change> {
    work.changes.iter().filter(|change| change.fate == Fate::Lands)
}

/// The one question: files that this computer would run by itself.
fn ask(work: &mut Homecoming, stage: &Stage) {
    let waiting: Vec<(PathBuf, &str)> =
        work.questions().map(|(change, when)| (change.path.clone(), when)).collect();
    if waiting.is_empty() {
        return;
    }
    let mut lines = vec![String::new()];
    lines.extend(waiting_lines(&waiting));
    stage.fold(&lines);
    let (ask, note) = if waiting.len() == 1 {
        ("Let it in?", "No keeps it aside")
    } else {
        ("Let them in?", "No keeps them aside")
    };
    let question = Question { note, ..Question::no(ask) };
    // Without a person here, they wait.
    if stage.is_live() && person::agrees("let these files in", &question).is_ok_and(|yes| yes) {
        for (path, _) in waiting {
            work.let_in(&path);
        }
    }
}

/// `▌ .husky/pre-commit would run on this Mac at every commit.` More than a
/// few in one folder get one line. None is left out: the answer is for all.
fn waiting_lines(waiting: &[(PathBuf, &str)]) -> Vec<String> {
    let folder = |path: &Path| path.parent().map(Path::to_owned).unwrap_or_default();
    let mut groups: Vec<(PathBuf, &str, Vec<&Path>)> = Vec::new();
    for (path, when) in waiting {
        let folder = folder(path);
        match groups.iter_mut().find(|(other, at, _)| *other == folder && at == when) {
            Some((_, _, paths)) => paths.push(path),
            None => groups.push((folder, when, vec![path])),
        }
    }
    let show = |path: &Path| plain(&path.display().to_string());
    let line = |what: String, when: &str| {
        let text = format!("{} would run on {THIS_COMPUTER} {when}.", bold(&what));
        look::bar_line(Tone::Amber, &text)
    };
    let mut lines = Vec::new();
    for (folder, when, paths) in groups {
        if paths.len() > MOST && folder != Path::new("") {
            let files = look::count(paths.len(), "file", "files");
            lines.push(line(format!("{files} in {}", show(&folder)), when));
        } else {
            lines.extend(paths.iter().map(|path| line(show(path), when)));
        }
    }
    lines
}

/// Lands the work and writes it down. The caller has the turn.
pub(super) fn land(paths: &Paths, id: &str, record: &Record, work: Homecoming) -> Result<Landed> {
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
    // Git's settings are no file of the project.
    let files = lands(&work).filter(|change| !change.path.starts_with(".git"));
    let came = |change: &Change| Came {
        path: change.path.display().to_string(),
        added: change.lines.added,
        removed: change.lines.removed,
    };
    let changed: Vec<Came> = files.take(MOST_FILES).map(came).collect();
    let landed = work.land(&record.copy, &landing)?;
    if !landed.is_nothing() {
        let at = Timestamp::now();
        let entry = Entry {
            id: landed.kept.clone().unwrap_or_else(|| new_id(at)),
            at,
            host: Some(record.host),
            session: None,
            cwd: Some(record.copy.project.clone()),
            in_box: Some(id.to_owned()),
            event: Event::BroughtHome { files: landed.files, kept: landed.kept.clone(), changed },
        };
        let _ = Log::at(paths.log()).add(&entry);
    }
    Ok(landed)
}

/// Writes down that a box is done, also when it brought nothing home.
pub(super) fn log_end(paths: &Paths, id: &str, record: &Record) {
    let at = Timestamp::now();
    let _ = Log::at(paths.log()).add(&Entry {
        id: new_id(at),
        at,
        host: Some(record.host),
        session: None,
        cwd: Some(record.copy.project.clone()),
        in_box: Some(id.to_owned()),
        event: Event::BoxEnded { began: record.started_at },
    });
}

/// Puts what rv stopped in the box into this computer's log, so that `rv
/// why` can tell. The reason is worked out here again: the box only says what
/// the command was.
pub(super) fn log_stops(paths: &Paths, run: &Run, record: &Record) -> Vec<Entry> {
    let Some(Note::Ended { stops }) = run.talk().heard() else { return Vec::new() };
    let config = Config::load_or_last(&paths.config());
    // One deadline for all: the commands are the box's.
    let until = Instant::now() + DEADLINE;
    let mut all = Vec::new();
    for one in stops.into_iter().take(MOST_STOPS).filter(|one| is_id(&one.id)) {
        let entry = Entry {
            id: one.id.clone(),
            at: one.at.clamp(record.started_at, Timestamp::now()),
            host: Some(record.host),
            session: None,
            cwd: Some(record.copy.project.clone()),
            in_box: Some(run.id.clone()),
            event: judged_again(one, record.host, &config, until),
        };
        let _ = Log::at(paths.log()).add(&entry);
        all.push(entry);
    }
    all
}

/// What rv says about something that was stopped in a box. The words are the
/// box's, and the reason is worked out here.
pub(in crate::screens) fn judged_again(
    one: Stopped,
    host: Host,
    config: &Config,
    until: Instant,
) -> Event {
    let kind = match &*one.kind {
        "shell" => CallKind::Shell(one.what.clone()),
        "read" => CallKind::Read(one.what.clone().into()),
        _ => CallKind::Write(vec![one.what.clone().into()]),
    };
    let home = Path::new(rv_box::HOME_INSIDE);
    let around = Around {
        config: config.clone(),
        home: home.to_owned(),
        rv_root: home.join(".rv"),
        project: Some("/work".into()),
        far_databases: Vec::new(),
    };
    let call = ToolCall { host, session: None, cwd: one.cwd, kind, takes: Takes::default() };
    let judgement = match until.saturating_duration_since(Instant::now()) {
        Duration::ZERO => Judgement::run(),
        left => judge_in_time(&call, &around, left),
    };
    let stop = match judgement.verdict {
        Verdict::Stop(stop) => Some(stop),
        // It took more than the words to tell.
        Verdict::Run => None,
    };
    let is_known = ["shell", "read"].contains(&&*one.kind);
    Event::Judged {
        kind: if is_known { one.kind } else { "write".to_owned() },
        what: one.what,
        stopped: true,
        stop,
        unread: judgement.unread,
        kept: None,
        not_kept: None,
        micros: 0,
        call: None,
        changes: Vec::new(),
    }
}

impl Told<'_> {
    /// The lines that stay.
    fn receipt(&self) -> Vec<String> {
        let landed = self.landed;
        let head = format!("{} is done", command(self.host));
        let head = format!("{} {}  {}", Mark::Done, bold(&head), grey(&long(self.took)));
        let how = if self.closed.is_some() { "closed from another window" } else { "box stopped" };
        let mut lines = vec![beside(&head, &grey(how)), String::new()];
        if let Some(what) = self.closed.filter(|what| !what.is_empty()) {
            let what = look::cut(&plain(what), 48);
            lines.push(look::fact_line("Cut off", &format!("{what}{}", grey(", while it ran"))));
        }
        lines.push(look::fact_line("Changed", &self.changed()));
        lines.extend(self.stopped().map(|text| look::fact_line("Stopped", &text)));
        lines
            .extend(held(landed, self.home).map(|(what, place)| {
                look::fact_line("Held", &format!("{what}  {}", grey(&place)))
            }));
        if self.closed.is_some() {
            lines.push(look::fact_line("Chat", &chat(self.host)));
        }
        lines.extend(
            self.calls.of_box().map(|text| {
                look::fact_line("Key", &format!("{text}  {}", grey("never in the box")))
            }),
        );
        let news = news(self.host, landed);
        if !news.is_empty() {
            lines.push(String::new());
            lines.extend(news.iter().map(|line| format!("  {line}")));
        }
        let next = if landed.kept.is_some() {
            Some(look::way("Take it all back", "rv undo"))
        } else if !self.stops.is_empty() {
            Some(look::way("See why it was stopped", "rv why"))
        } else {
            None
        };
        let is_held = landed.held_in.is_some() && landed.held.iter().any(|one| one.runs.is_some());
        let held = is_held.then(|| look::way("Let it in after all", "rv held"));
        let ways: Vec<String> = next.into_iter().chain(held).collect();
        if !ways.is_empty() {
            lines.push(String::new());
            lines.extend(ways);
        }
        lines
    }

    /// `3 files +64 −12  src/cart.ts · src/api.ts · README.md`
    fn changed(&self) -> String {
        let landed = self.landed;
        let mut parts = Vec::new();
        if landed.files > 0 {
            let files = look::count(landed.files, "file", "files");
            parts.push(format!("{files}{}", signed(landed.lines)));
        }
        if landed.commits > 0 {
            parts.push(look::count(landed.commits, "commit", "commits"));
        }
        if parts.is_empty() {
            let yours = if landed.beside.is_empty() { "nothing" } else { "nothing of yours" };
            return yours.to_owned();
        }
        let mut names = self.names.join(" · ");
        if landed.files > self.names.len() && !names.is_empty() {
            names.push_str(" · …");
        }
        let names = if names.is_empty() { names } else { format!("  {}", grey(&names)) };
        format!("{}{names}", parts.join(&grey(" · ")))
    }

    /// `git push --force origin main  and 1 more`
    fn stopped(&self) -> Option<String> {
        let last = self.stops.last()?;
        let what = red(&look::cut(&log::says(&last.event, Path::new("/home/rv")), 48));
        Some(match self.stops.len() - 1 {
            0 => what,
            more => format!("{what}  {}", grey(&format!("and {more} more"))),
        })
    }
}

/// What a person should know about: both sides changed something, or it did
/// not come whole.
pub(super) fn news(host: Host, landed: &Landed) -> Vec<String> {
    let whose = format!("{}'s", host_command(host));
    let show = |path: &Path| plain(&path.display().to_string());
    let some =
        |path: String, what: String| format!("{} {}  {}", Mark::Partly, bold(&path), grey(&what));
    let mut lines = Vec::new();
    lines.extend(few(&landed.beside, |(path, beside)| {
        let beside = beside.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let why = if landed.stand_ins.contains(path) {
            "it changed around a key"
        } else {
            "you changed it too"
        };
        let what = format!("{why} · yours stays, {whose} is beside it: {}", plain(&beside));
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
    // The question told about the others.
    let quiet: Vec<_> = landed.held.iter().filter(|held| held.runs.is_none()).collect();
    lines.extend(few(&quiet, |held| some(show(&held.path), plain(&held.why))));
    let is_beside = |path: &Path| landed.beside.iter().any(|(of, _)| of == path);
    let stand_ins: Vec<_> = landed.stand_ins.iter().filter(|path| !is_beside(path)).collect();
    lines.extend(few(&stand_ins, |path| {
        some(show(path), "has a stand-in where a key would be".to_owned())
    }));
    lines
}

/// The first few, and how many more there are.
fn few<T>(all: &[T], line: impl Fn(&T) -> String) -> Vec<String> {
    let mut lines: Vec<String> = all.iter().take(MOST).map(line).collect();
    if let Some(more) = all.len().checked_sub(MOST).filter(|more| *more > 0) {
        lines.push(format!("  {}", grey(&format!("and {more} more like this"))));
    }
    lines
}

/// `.git/hooks/pre-commit`, and `in ~/.rv/held/38n…`
fn held(landed: &Landed, home: &Path) -> Option<(String, String)> {
    let first = landed.held.first()?;
    let what = match landed.held.len() {
        1 => plain(&first.path.display().to_string()),
        more => look::count(more, "file", "files"),
    };
    let place = landed.held_in.as_ref().map(|place| format!("in {}", look::place(place, home)));
    Some((what, place.unwrap_or_default()))
}

/// `kept · /resume in the next rv claude`: its chat stays in the agent's own
/// home, which outlives the box. Only the agents whose manuals name the
/// command get one.
fn chat(host: Host) -> String {
    let how = match host {
        Host::Claude | Host::Pi => Some("/resume"),
        Host::Opencode => Some("/sessions"),
        _ => None,
    };
    match how {
        Some(how) => format!(
            "kept{}{}",
            grey(&format!(" · {how} in the next ")),
            look::typed(&command(host))
        ),
        None => "kept".to_owned(),
    }
}

/// The same for a landing about which nobody was asked.
pub(super) fn held_and_why(landed: &Landed, home: &Path) -> Option<String> {
    let (what, place) = held(landed, home)?;
    let why = landed.held.first().filter(|_| landed.held.len() == 1);
    let why = why
        .map(|first| format!(" · {}", plain(&first.why).replace("this computer", THIS_COMPUTER)))
        .unwrap_or_default();
    Some(format!("{what} {place}{why}"))
}

/// ` +61 −12`
fn signed(lines: Lines) -> String {
    let mut text = String::new();
    if lines.added > 0 {
        text.push_str(&format!(" {}", green(&format!("+{}", lines.added))));
    }
    if lines.removed > 0 {
        text.push_str(&format!(" {}", red(&format!("−{}", lines.removed))));
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_question_names_everything_it_is_about() {
        let path = |name: &str| PathBuf::from(name);
        let mut waiting = vec![(path(".envrc"), "when you cd into the folder")];
        waiting.extend(
            ["a", "b", "c", "d"].map(|name| (path(".idea").join(name), "from your editor")),
        );
        waiting.push((path(".husky/pre-commit"), "at every commit"));
        let lines: Vec<String> = waiting_lines(&waiting)
            .iter()
            .map(|line| console::strip_ansi_codes(line).into_owned())
            .collect();
        let expected = [
            format!("  ▌ .envrc would run on {THIS_COMPUTER} when you cd into the folder."),
            format!("  ▌ 4 files in .idea would run on {THIS_COMPUTER} from your editor."),
            format!("  ▌ .husky/pre-commit would run on {THIS_COMPUTER} at every commit."),
        ];
        assert_eq!(lines, expected);
    }
}
