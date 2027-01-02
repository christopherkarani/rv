//! `rv log` and `rv why`.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

use jiff::Timestamp;
use rv_core::{Deed, Error, Paths, Result, Stop, Unread};
use rv_log::{Entry, Event, Log, NotKept};
use rv_undo::{Copy, Keeper};

use super::{doctor, off, undo};
use crate::hook::project;
use crate::look::{
    self, Header, Key, List, Mark, Row, Tone, agent, ago, beside, blue, grey, pad, plain, short_id,
};
use crate::person;

/// How far back a screen looks at most, in entries.
pub(super) const MOST_READ: usize = 5_000;

/// What to show.
#[derive(Debug, Clone, Copy)]
pub(super) struct Wanted {
    /// How many lines.
    pub(super) most: usize,
    /// Only what was stopped.
    pub(super) stopped: bool,
    /// Quiet commands too, each on its own line.
    pub(super) all: bool,
    pub(super) json: bool,
}

/// The newest lines of the log.
pub(super) fn show(wanted: Wanted, paths: &Paths) -> Result<ExitCode> {
    let log = Log::at(paths.log());
    // That a box ended says what it brought home, on a line of its own.
    let is_an_end = |entry: &Entry| matches!(entry.event, Event::BoxEnded { .. });
    // The words of a person are for `rv term`, where no agent looks.
    let is_told = |entry: &Entry| !is_an_end(entry) && !entry.event.is_talk();
    let is_wanted =
        |entry: &Entry| if wanted.stopped { was_stopped(entry) } else { is_told(entry) };
    if wanted.json {
        for entry in log.newest(wanted.most, is_wanted)? {
            look::data(&escaped(&entry));
        }
        return Ok(ExitCode::SUCCESS);
    }
    let now = Timestamp::now();
    let right =
        if wanted.stopped { "only the stops".to_owned() } else { Today::read(paths, now)?.says() };
    look::header("log", &right);
    for off in off::here(&std::env::current_dir().unwrap_or_default(), paths) {
        let why = format!("What it runs here is not in the log. {}.", off.then);
        look::bar(Tone::Red, &off.says(), "", &why);
        look::blank();
    }
    let entries = read(&log, wanted, is_wanted)?;
    if entries.is_empty() {
        let nothing = if wanted.stopped { "Nothing was stopped" } else { "Nothing yet" };
        look::result(Mark::Off, nothing, "");
        match wanted.stopped {
            true => look::next("Everything agents did", "rv log"),
            false if doctor::is_not_set_up(paths) => {
                look::next("Set rv up for your agents", "rv setup");
            }
            false => look::next("See who is guarded", "rv"),
        }
        return Ok(ExitCode::SUCCESS);
    }
    let copies = undo::copies(&Keeper::at(paths.undo())).unwrap_or_default();
    let projects = projects(&entries);
    let screen = Screen { copies, now, paths, stopped: wanted.stopped, projects };
    if person::is_here() {
        screen.open(&entries, wanted.all)
    } else {
        screen.print(&entries, wanted)
    }
}

/// As many entries as fill the lines.
fn read(log: &Log, wanted: Wanted, is_wanted: impl Fn(&Entry) -> bool) -> Result<Vec<Entry>> {
    let mut entries: Vec<Entry> = Vec::new();
    let mut lines = 0;
    for entry in log.entries()?.take(MOST_READ) {
        let entry = entry?;
        if !is_wanted(&entry) {
            continue;
        }
        let goes_on = !wanted.all && is_quiet(&entry) && entries.last().is_some_and(is_quiet);
        lines += usize::from(!goes_on);
        if lines > wanted.most {
            break;
        }
        entries.push(entry);
    }
    // What a box stopped is written down when the box ends.
    entries.sort_by_key(|entry| std::cmp::Reverse(entry.at));
    Ok(entries)
}

/// How far behind its time an entry can stand: as long as a box may run.
const LATE: i64 = 7 * 24;

/// What happened since midnight.
#[derive(Debug, Default)]
pub(super) struct Today {
    pub(super) ran: usize,
    pub(super) stopped: usize,
    /// How many of its copies can still come back.
    pub(super) back: usize,
    /// Also when it was yesterday.
    pub(super) last_stop: Option<Entry>,
}

impl Today {
    pub(super) fn read(paths: &Paths, now: Timestamp) -> Result<Self> {
        let is_today = |at: Timestamp| look::day(at, now) == "Today";
        let mut today = Self::default();
        for entry in Log::at(paths.log()).entries()? {
            let entry = entry?;
            // Entries stand in the order of their time, but for those of a box.
            match now.duration_since(entry.at).as_hours() {
                ..24 => {}
                24..LATE => continue,
                _ => break,
            }
            let is_today = is_today(entry.at);
            if was_stopped(&entry) {
                today.stopped += usize::from(is_today);
                if today.last_stop.as_ref().is_none_or(|last| last.at < entry.at) {
                    today.last_stop = Some(entry);
                }
            } else if matches!(entry.event, Event::Judged { .. }) {
                today.ran += usize::from(is_today);
            }
        }
        let copies = undo::copies(&Keeper::at(paths.undo())).unwrap_or_default();
        today.back = undo::waiting(&copies).filter(|copy| is_today(copy.at)).count();
        Ok(today)
    }

    /// `214 ran · 3 stopped · 5 can come back`
    fn says(&self) -> String {
        let parts = [(self.ran, "ran"), (self.stopped, "stopped"), (self.back, "can come back")];
        let parts = parts.iter().filter(|(count, _)| *count > 0);
        let parts: Vec<String> =
            parts.map(|(count, what)| look::count(*count, what, what)).collect();
        if parts.is_empty() { "nothing today".to_owned() } else { parts.join(" · ") }
    }
}

pub(super) const fn was_stopped(entry: &Entry) -> bool {
    matches!(entry.event, Event::Judged { stopped: true, .. })
}

/// Whether it was let through and there is nothing to say about a copy.
const fn is_quiet(entry: &Entry) -> bool {
    match &entry.event {
        Event::Judged { stopped, kept, not_kept, .. } => {
            !*stopped && kept.is_none() && not_kept.is_none()
        }
        Event::KeyUsed { .. } | Event::Reached { .. } => true,
        Event::Served { failed, .. } => !*failed,
        Event::BroughtHome { .. } => false,
        Event::Unchecked { .. }
        | Event::BoxEnded { .. }
        | Event::Asked { .. }
        | Event::Ended { .. }
        | Event::Waits { .. }
        | Event::Answered { .. } => true,
    }
}

/// One line. What a terminal acts on is escaped, as JSON allows.
pub(super) fn escaped(what: &impl serde::Serialize) -> String {
    let text = serde_json::to_string(what).unwrap_or_default();
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '\u{7f}'..='\u{9f}' => out.push_str(&format!("\\u{:04x}", u32::from(c))),
            c => out.push(c),
        }
    }
    out
}

struct Screen<'a> {
    copies: Vec<Copy>,
    now: Timestamp,
    paths: &'a Paths,
    stopped: bool,
    /// The name of each folder's project. Empty when all are from one.
    projects: HashMap<PathBuf, String>,
}

/// Each folder in these entries, with the name of the project it is in, when
/// that is not the same for all.
fn projects(entries: &[Entry]) -> HashMap<PathBuf, String> {
    let mut all: HashMap<PathBuf, String> = HashMap::new();
    let mut tops: HashSet<PathBuf> = HashSet::new();
    for cwd in entries.iter().filter_map(|entry| entry.cwd.as_ref()) {
        if all.contains_key(cwd) {
            continue;
        }
        // A folder that is gone still has those above it.
        let top = project(cwd).unwrap_or_else(|| cwd.clone());
        let name = top.file_name().unwrap_or(top.as_os_str());
        all.insert(cwd.clone(), plain(&name.to_string_lossy()));
        tops.insert(top);
    }
    if tops.len() < 2 { HashMap::new() } else { all }
}

/// One line of the log: an entry, or the quiet ones between two others.
type Line<'a> = &'a [Entry];

/// Puts neighbours of one day that are quiet into one line.
fn folded<'a>(entries: &'a [Entry], all: bool, now: Timestamp) -> Vec<Line<'a>> {
    let day = |entry: &Entry| look::day(entry.at, now);
    entries.chunk_by(|a, b| !all && is_quiet(a) && is_quiet(b) && day(a) == day(b)).collect()
}

impl Screen<'_> {
    /// Stays open. Enter explains a line, `u` puts one back, `a` unfolds.
    fn open(&self, entries: &[Entry], mut all: bool) -> Result<ExitCode> {
        const KEYS: [Key; 3] = [Key::Enter, Key::Letter('u'), Key::Letter('a')];
        let foot = |all: bool| format!("↑↓ move   ⏎ why   a {}   esc", fold(all));
        let rows = |lines: &[Line<'_>], all: bool| {
            let mut rows = self.rows(lines, false);
            for (row, line) in rows.iter_mut().zip(lines) {
                row.foot = match line {
                    [entry] if self.back(entry).is_some() => {
                        format!("↑↓ move   ⏎ why   u put it back   a {}   esc", fold(all))
                    }
                    [_] => String::new(),
                    _ => "↑↓ move   ⏎ show all   esc".to_owned(),
                };
            }
            rows
        };
        let mut lines = folded(entries, all, self.now);
        let mut list = List::new(rows(&lines, all), &foot(all));
        loop {
            let (at, key) = list.wait(&KEYS, &|_| Vec::new());
            let line = lines.get(at).copied().unwrap_or(&[]);
            match (key, line) {
                (Key::Letter('u'), [entry]) => {
                    if let Some(copy) = self.back(entry) {
                        list.leave();
                        look::blank();
                        return undo::put_one_back(&copy.id, self.paths);
                    }
                }
                (Key::Enter, [entry]) => {
                    let copy = self.back(entry);
                    let (foot, keys): (_, &[Key]) = match copy {
                        Some(_) => ("u put it back   esc back to the log", &[Key::Letter('u')]),
                        None => ("esc back to the log", &[]),
                    };
                    let key = look::view(|| explain(entry, true, self.paths), foot, keys);
                    if let Some(copy) = copy.filter(|_| key != Key::Leave) {
                        list.leave();
                        look::blank();
                        return undo::put_one_back(&copy.id, self.paths);
                    }
                }
                (Key::Letter('a') | Key::Enter, _) => {
                    all = !all;
                    // The same entry stays under the cursor.
                    let before: usize = lines.iter().take(at).map(|line| line.len()).sum();
                    lines = folded(entries, all, self.now);
                    let mut seen = 0;
                    let at = lines.iter().position(|line| {
                        seen += line.len();
                        seen > before
                    });
                    list.clear();
                    list = List::new(rows(&lines, all), &foot(all));
                    list.pick(at.unwrap_or(0));
                }
                (Key::Leave, _) => {
                    list.leave();
                    match self.stopped {
                        true => look::next("Everything agents did", "rv log"),
                        false => look::next("Only the stops", "rv log --stopped"),
                    }
                    return Ok(ExitCode::SUCCESS);
                }
                _ => {}
            }
        }
    }

    /// Once, with the ids that `rv why` and `rv undo` take.
    fn print(&self, entries: &[Entry], wanted: Wanted) -> Result<ExitCode> {
        for row in self.rows(&folded(entries, wanted.all, self.now), true) {
            if !row.top.is_empty() {
                look::detail(&row.top);
            }
            look::say(&row.text);
        }
        let stopped = entries.iter().find(|entry| was_stopped(entry));
        let kept = entries.iter().find(|entry| self.copy(entry).is_some_and(undo::is_waiting));
        if let Some(entry) = stopped {
            look::next("Why it was stopped", &format!("rv why {}", short_id(&entry.id)));
        } else if let Some(entry) = kept {
            look::next("Put it back", &format!("rv undo {}", short_id(&entry.id)));
        } else if !wanted.all {
            look::next("Every command", "rv log --all");
        }
        Ok(ExitCode::SUCCESS)
    }

    fn rows(&self, lines: &[Line<'_>], has_id: bool) -> Vec<Row> {
        let firsts = lines.iter().filter_map(|line| line.first());
        let who = firsts.map(|entry| who(entry).chars().count()).max().unwrap_or(0).max(6);
        let widest = self.projects.values().map(|name| look::width(name)).max().unwrap_or(0);
        let place = widest.min(14);
        let mut day = String::new();
        let mut rows = Vec::new();
        for line in lines {
            let Some(first) = line.first() else { continue };
            let its_day = look::day(first.at, self.now);
            let top = if its_day == day { String::new() } else { its_day.clone() };
            day = its_day;
            let text = match line {
                [entry] => self.row(entry, who, place, has_id),
                many => {
                    let place = if place > 0 { place + 2 } else { 0 };
                    quiet(many, who + place, has_id)
                }
            };
            rows.push(Row { top, ..Row::new(text) });
        }
        rows
    }

    /// `  14:32  Claude  ✕ git push --force origin main`
    fn row(&self, entry: &Entry, who: usize, place: usize, has_id: bool) -> String {
        let is_home = matches!(entry.event, Event::BroughtHome { .. });
        let (mark, right) = match &entry.event {
            Event::Judged { stopped: true, .. } => (Mark::Stopped, String::new()),
            Event::Judged { kept: Some(_), .. } | Event::BroughtHome { kept: Some(_), .. } => {
                match self.copy(entry) {
                    Some(copy) if copy.put_back.is_some() && copy.missing.is_empty() => {
                        let says = if is_home { "undone" } else { "put back" };
                        (Mark::Done, says.to_owned())
                    }
                    Some(copy) if copy.put_back.is_some() => {
                        (Mark::Partly, "partly put back".to_owned())
                    }
                    // Kept in case, and nothing of it is gone.
                    Some(copy) if undo::is_idle(copy) => match &entry.event {
                        Event::Judged { not_kept: Some(_), .. } => {
                            (Mark::Partly, "no copy".to_owned())
                        }
                        _ => (Mark::Nothing, String::new()),
                    },
                    Some(copy) if !copy.missing.is_empty() => {
                        (Mark::Partly, "not all of it kept".to_owned())
                    }
                    // How many files came home stands in the row already.
                    Some(_) if matches!(entry.event, Event::BroughtHome { .. }) => {
                        (Mark::Kept, "can be undone".to_owned())
                    }
                    Some(copy) => (Mark::Kept, format!("{} kept", undo::how_much(copy))),
                    None => (Mark::Nothing, "copy gone".to_owned()),
                }
            }
            Event::Judged { not_kept: Some(_), .. } => (Mark::Partly, "no copy".to_owned()),
            _ => (Mark::Nothing, String::new()),
        };
        let id = if has_id { format!("{}  ", short_id(&entry.id)) } else { String::new() };
        let is_yours = self.copy(entry).is_some_and(undo::is_yours);
        let name = pad(if is_yours { "You" } else { self::who(entry) }, who);
        let mut ahead = format!("{id}{}  {name}", look::clock(entry.at));
        if place > 0 {
            let its = entry.cwd.as_ref().and_then(|cwd| self.projects.get(cwd));
            ahead = format!("{ahead}  {}", pad(its.map_or("", String::as_str), place));
        }
        let says = if is_yours {
            "let in a file that a box brought".to_owned()
        } else {
            says(&entry.event, self.paths.home())
        };
        beside(&format!("  {}  {mark} {says}", grey(&ahead)), &grey(&right))
    }

    /// What `u` puts back.
    fn back(&self, entry: &Entry) -> Option<&Copy> {
        self.copy(entry).filter(|copy| undo::is_waiting(copy))
    }

    fn copy(&self, entry: &Entry) -> Option<&Copy> {
        let (Event::Judged { kept: Some(id), .. } | Event::BroughtHome { kept: Some(id), .. }) =
            &entry.event
        else {
            return None;
        };
        self.copies.iter().find(|copy| copy.id == *id)
    }
}

/// What `a` does.
const fn fold(all: bool) -> &'static str {
    if all { "fold" } else { "show all" }
}

/// `                   41 more ran`
fn quiet(entries: &[Entry], who: usize, has_id: bool) -> String {
    let calls = |entry: &Entry| match entry.event {
        Event::KeyUsed { times, .. } => Some(usize::try_from(times).unwrap_or(usize::MAX)),
        _ => None,
    };
    let keys: usize = entries.iter().filter_map(calls).sum();
    let used = entries.iter().filter_map(calls).count();
    let is_server = |entry: &&Entry| matches!(entry.event, Event::Served { .. });
    let servers = entries.iter().filter(is_server).count();
    let ran = entries.len() - used - servers;
    let mut parts = Vec::new();
    if ran > 0 {
        parts.push(look::count(ran, "more ran", "more ran"));
    }
    if keys > 0 {
        parts.push(look::count(keys, "call with a key", "calls with a key"));
    }
    if servers > 0 {
        parts.push(look::count(servers, "call to a server", "calls to servers"));
    }
    let before = 2 + if has_id { 8 } else { 0 } + 7 + who + 4;
    format!("{:before$}{}", "", grey(&parts.join(" · ")))
}

/// The agent, or the app that is no agent rv guards.
pub(super) fn who(entry: &Entry) -> &'static str {
    match (entry.host, &entry.event) {
        (Some(host), _) => agent(host),
        (None, Event::Served { app, .. }) => app.name(),
        (None, _) => "",
    }
}

/// An entry on one line.
pub(super) fn says(event: &Event, home: &Path) -> String {
    match event {
        Event::Judged { kind, what, .. } if kind == "shell" => plain(what),
        Event::Judged { kind, what, .. } => {
            format!("{} {}", plain(kind), look::place(Path::new(what), home))
        }
        Event::KeyUsed { key, to, .. } => format!("used {} at {}", plain(key), plain(to)),
        Event::Reached { to, times: 1 } => format!("reached {}", plain(to)),
        Event::Reached { to, times } => format!("reached {} {times} times", plain(to)),
        Event::Served { server, tool, failed, .. } => {
            let end = if *failed { ", and it failed" } else { "" };
            format!("used {} in {}{end}", plain(tool), plain(server))
        }
        Event::BroughtHome { files, .. } => {
            format!("{} came home from the box", look::count(*files, "file", "files"))
        }
        Event::Unchecked { tool } => format!("used {}, which rv doesn't know", plain(tool)),
        Event::BoxEnded { .. } => "the box ended".to_owned(),
        // Never shown with their words here: an agent can read this.
        Event::Asked { .. } => "a message to the agent".to_owned(),
        Event::Ended { .. } => "a command ended".to_owned(),
        Event::Waits { .. } => "the agent waits".to_owned(),
        Event::Answered { .. } => "the agent answered".to_owned(),
    }
}

/// `Overwrites commits on the remote that others may have built on.`
pub(super) fn reason(stop: &Stop) -> String {
    let text = look::sentence(&plain(&stop.reason));
    if text.ends_with(['.', '!', '?']) { text } else { format!("{text}.") }
}

/// One line of it, explained. The last stop when no id is given.
pub(super) fn why(id: Option<&str>, json: bool, paths: &Paths) -> Result<ExitCode> {
    let log = Log::at(paths.log());
    let entry = match id {
        Some(id) => log.find(id)?,
        None => {
            let Some(last) = log.newest(1, was_stopped)?.pop() else {
                if json {
                    return Ok(ExitCode::SUCCESS);
                }
                look::header("why", "");
                look::result(Mark::Off, "Nothing was stopped", "");
                look::next("Look something up", "rv log");
                return Ok(ExitCode::SUCCESS);
            };
            last
        }
    };
    // An id leads to a call. Of a message only `rv term` shows the words.
    if entry.event.is_talk() {
        return Err(Error::NotFound {
            what: format!("{} is no call of an agent.", plain(&entry.id)),
            try_this: Some("rv log"),
        });
    }
    if json {
        look::data(&escaped(&entry));
    } else {
        explain(&entry, false, paths);
    }
    Ok(ExitCode::SUCCESS)
}

/// `is_open` when it stands over the log, whose keys say how to go on.
fn explain(entry: &Entry, is_open: bool, paths: &Paths) {
    let next = |say: &str, command: &str| {
        if !is_open {
            look::next(say, command);
        }
    };
    let now = Timestamp::now();
    let mut right = format!("{} · {}", who(entry), ago(entry.at, now));
    if let Some(cwd) = &entry.cwd {
        right = format!("{right} · {}", look::place(cwd, paths.home()));
    }
    let head = Header::new("why", &right);
    let says = says(&entry.event, paths.home());
    match &entry.event {
        Event::Judged { kind, what, stopped: true, stop, .. } => {
            head.verdict(Tone::Red, "STOPPED").print();
            let what = if kind == "shell" { what } else { &says };
            look::bar(
                Tone::Red,
                what,
                "",
                &stop.as_ref().map(|stop| reason(stop)).unwrap_or_default(),
            );
            look::blank();
            if let Some(stop) = stop {
                stopped_because(stop, what);
            }
            next("Every stop", "rv log --stopped");
        }
        Event::Judged { kind, what, unread, kept, not_kept, .. } => {
            head.verdict(Tone::Green, "RAN").print();
            let what = if kind == "shell" { what } else { &says };
            look::command(what).iter().for_each(|line| look::point(&look::bold(line)));
            look::blank();
            ran_because(unread);
            match not_kept {
                Some(why @ NotKept::Unnamed) => {
                    look::told("Kept", no_copy(*why), Some(Tone::Amber));
                    next("Everything agents did", "rv log");
                }
                Some(why @ NotKept::Failed) => {
                    look::told("Kept", no_copy(*why), Some(Tone::Amber));
                    next("Find out why", "rv doctor");
                }
                // Kept in case.
                Some(NotKept::Elsewhere) | None => kept_copy(kept.as_deref(), &next, paths),
            }
        }
        Event::KeyUsed { request, status, .. } => {
            head.verdict(Tone::Green, "KEY USED").print();
            look::point(&look::bold(&look::sentence(&says)));
            look::blank();
            look::fact("Request", &plain(request));
            let answer = status.map_or("none".to_owned(), |status| status.to_string());
            look::fact("Answer", &answer);
            next("Your keys", "rv keys");
        }
        Event::Served { failed, millis, .. } => {
            let (tone, word) =
                if *failed { (Tone::Amber, "FAILED") } else { (Tone::Green, "USED") };
            head.verdict(tone, word).print();
            look::point(&look::bold(&look::sentence(&says)));
            look::blank();
            look::fact("Took", &look::short(Duration::from_millis(*millis)));
            next("Your servers", "rv mcp");
        }
        Event::BroughtHome { kept, .. } => {
            head.verdict(Tone::Green, "CAME HOME").print();
            look::point(&look::bold(&says));
            look::blank();
            kept_copy(kept.as_deref(), &next, paths);
        }
        Event::Unchecked { .. } => {
            head.verdict(Tone::Amber, "RAN UNCHECKED").print();
            look::point(&look::bold(&look::sentence(&says)));
            look::blank();
            look::told("Why", "Agents rename their tools, and rv goes by the names.", None);
            next("What to do", "rv doctor");
        }
        Event::Reached { .. } => {
            head.verdict(Tone::Green, "REACHED").print();
            look::point(&look::bold(&look::sentence(&says)));
            next("Everything agents did", "rv log");
        }
        Event::BoxEnded { .. }
        | Event::Asked { .. }
        | Event::Ended { .. }
        | Event::Waits { .. }
        | Event::Answered { .. } => {
            head.verdict(Tone::Green, "ENDED").print();
            look::point(&look::bold(&look::sentence(&says)));
            next("Everything agents did", "rv log");
        }
    }
}

pub(super) fn stopped_because(stop: &Stop, what: &str) {
    let part = plain(&stop.excerpt);
    if !part.is_empty() && part != plain(what) {
        look::told("Part", &part, None);
    }
    names(stop);
    safer(stop);
    if stop.yours_to_run {
        look::fact("Meant it?", theirs_to_do(stop.deed, crate::person::marked().is_some()));
    } else if stop.rule.is_some() {
        look::told("Meant it?", "No. Once it runs, nothing brings it back.", None);
    }
    rule(stop);
}

/// Who does it after all, and how.
const fn theirs_to_do(deed: Deed, is_agent: bool) -> &'static str {
    match (deed, is_agent) {
        (Deed::Run, false) => "Run it yourself, in your terminal.",
        (Deed::Open, false) => "Open it yourself.",
        (Deed::Change, false) => "Change it yourself.",
        (Deed::Run, true) => "Ask your user to run it, in their own terminal.",
        (Deed::Open, true) => "Ask your user to open it.",
        (Deed::Change, true) => "Ask your user to change it.",
    }
}

/// What a file with keys calls them.
pub(super) fn names(stop: &Stop) {
    if !stop.names.is_empty() {
        look::told("It sets", &plain(&stop.names.join(", ")), None);
        look::told("", "rv doesn't show their values.", Some(Tone::Grey));
    }
}

/// The safer command, ready to copy, and why it is.
pub(super) fn safer(stop: &Stop) {
    if let Some(instead) = &stop.instead {
        look::fact("Safer", &blue(&plain(instead)));
        if let Some(note) = &stop.instead_note {
            look::told("", &plain(note), Some(Tone::Grey));
        }
    }
}

pub(super) fn rule(stop: &Stop) {
    if let Some(rule) = &stop.rule {
        look::fact("Rule", &grey(rule.as_str()));
    }
}

fn ran_because(unread: &[Unread]) {
    if unread.is_empty() {
        look::fact("Why", "Nothing in it is on the list of what rv stops.");
    }
    for (at, unread) in unread.iter().enumerate() {
        look::told(if at == 0 { "Not read" } else { "" }, not_read(*unread), None);
    }
}

const fn not_read(unread: Unread) -> &'static str {
    match unread {
        Unread::BadSyntax => "The shell text is broken, so rv judged it piece by piece.",
        Unread::ProgramName => "A program's name is only known once it runs.",
        Unread::Program => "It runs a script, and rv does not look into scripts.",
    }
}

/// Why there is no copy of what a command deleted.
pub(super) const fn no_copy(why: NotKept) -> &'static str {
    match why {
        NotKept::Unnamed => {
            "No copy. The name of what it deletes was only known once the command ran."
        }
        NotKept::Elsewhere => {
            "No copy. If it deleted anything, that was outside this project, or your tools make it again."
        }
        NotKept::Failed => "No copy. rv could not write one.",
    }
}

/// Says what was kept, and how it comes back when it can.
fn kept_copy(id: Option<&str>, next: &dyn Fn(&str, &str), paths: &Paths) {
    let every = || next("Everything agents did", "rv log");
    let Some(id) = id else { return every() };
    let keeper = Keeper::at(paths.undo());
    let copy = match keeper.find(id) {
        Ok(copy) => undo::by_now(&keeper, copy),
        Err(Error::NotFound { .. }) => {
            look::fact("Kept", &format!("Gone. Copies stay for {} days.", Keeper::MOST_DAYS));
            return every();
        }
        Err(_) => {
            look::fact("Kept", "rv can't read the copy.");
            return every();
        }
    };
    if undo::is_idle(&copy) {
        look::told("Kept", "The project, in case. Nothing of it is gone since then.", None);
        return every();
    }
    look::told("Kept", &undo::holds(&copy, paths.home()), None);
    for sentence in &copy.missing {
        look::told("", &plain(sentence), Some(Tone::Amber));
    }
    if let Some(at) = copy.put_back {
        look::fact("Put back", &ago(at, Timestamp::now()));
        return every();
    }
    if copy.brings_back() {
        next("Put it back", &format!("rv undo {}", short_id(&copy.id)));
    } else {
        every();
    }
}
