//! `rv log` and `rv why`.

use std::path::Path;
use std::process::ExitCode;

use jiff::Timestamp;
use rv_core::{Error, Paths, Result, Stop, Unread, verdict::Cut};
use rv_log::{Entry, Event, Log, Matched};
use rv_undo::{Copy, Keeper};

use crate::look::{self, Item, Mark, agent, ago, plain, short_id};

/// The newest lines of the log.
pub(super) fn show(most: usize, stopped: bool, json: bool, paths: &Paths) -> Result<ExitCode> {
    let entries = Log::at(paths.log()).newest(most, |entry| !stopped || was_stopped(entry))?;
    if json {
        for entry in &entries {
            anstream::println!("{}", as_json(entry));
        }
        return Ok(ExitCode::SUCCESS);
    }
    look::header("log");
    if entries.is_empty() {
        look::result(Mark::Off, if stopped { "Nothing was stopped" } else { "Nothing yet" });
        match stopped {
            true => look::next("Everything agents did:", "rv log"),
            false => look::next("Set rv up for your agents:", "rv setup"),
        }
        return Ok(ExitCode::SUCCESS);
    }
    let now = Timestamp::now();
    let copies = Keeper::at(paths.undo()).list().unwrap_or_default();
    let items: Vec<Item> =
        entries.iter().map(|entry| item(entry, &copies, now, paths.home())).collect();
    look::list(&items);
    if let Some(entry) = entries.iter().find(|entry| was_stopped(entry)) {
        look::next("Why it was stopped:", &format!("rv why {}", short_id(&entry.id)));
    } else if let Some(entry) = entries.first() {
        look::next("More about one:", &format!("rv why {}", short_id(&entry.id)));
    }
    Ok(ExitCode::SUCCESS)
}

pub(super) const fn was_stopped(entry: &Entry) -> bool {
    matches!(entry.event, Event::Judged { stopped: true, .. })
}

/// One line. What a terminal acts on is escaped, as JSON allows.
fn as_json(entry: &Entry) -> String {
    let text = serde_json::to_string(entry).unwrap_or_default();
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '\u{7f}'..='\u{9f}' => out.push_str(&format!("\\u{:04x}", u32::from(c))),
            c => out.push(c),
        }
    }
    out
}

fn item(entry: &Entry, copies: &[Copy], now: Timestamp, home: &Path) -> Item {
    let (mark, under) = match &entry.event {
        Event::Judged { stopped: true, stop, .. } => {
            (Mark::Stopped, stop.as_ref().map(|stop| look::sentence(&plain(&stop.reason))))
        }
        Event::Judged { kept: Some(id), .. } | Event::BroughtHome { kept: Some(id), .. } => {
            let lost = copies.iter().find(|copy| copy.id == *id).filter(|c| !c.missing.is_empty());
            match lost {
                Some(_) => (Mark::Partly, Some("Not everything was kept for undo".to_owned())),
                None => (Mark::Kept, None),
            }
        }
        _ => (Mark::Nothing, None),
    };
    Item {
        mark,
        id: short_id(&entry.id).to_owned(),
        when: ago(entry.at, now),
        who: agent(entry.host),
        text: says(&entry.event, home),
        under,
        quiet: !matches!(mark, Mark::Stopped | Mark::Partly),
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
        Event::BroughtHome { files, .. } => {
            format!("{} came home from the box", look::count(*files, "file", "files"))
        }
    }
}

/// One line of it, explained. The last stop when no id is given.
pub(super) fn why(id: Option<&str>, paths: &Paths) -> Result<ExitCode> {
    let log = Log::at(paths.log());
    let entry = match id {
        Some(id) => log.find(id)?,
        None => {
            let Some(last) = log.newest(1, was_stopped)?.pop() else {
                look::header("why");
                look::result(Mark::Off, "Nothing was stopped");
                look::next("Look one up:", "rv log");
                return Ok(ExitCode::SUCCESS);
            };
            last
        }
    };
    look::header("why");
    let copy = match &entry.event {
        Event::Judged { kind, what, stopped, stop, rules, unread, kept, .. } => {
            match (stopped, stop) {
                (true, Some(stop)) => {
                    look::stopped(&format!("Stopped · {}", plain(&stop.reason)));
                }
                (true, None) => look::stopped("Stopped"),
                (false, _) => look::done("Ran"),
            }
            anstream::println!();
            match kind.as_str() {
                "shell" => look::command(what),
                _ => look::point(&says(&entry.event, paths.home())),
            }
            anstream::println!();
            match stop {
                Some(stop) => stopped_because(stop, what),
                None => ran_because(rules, unread),
            }
            kept.as_deref().and_then(|id| kept_copy(id, paths))
        }
        Event::KeyUsed { request, status, .. } => {
            look::done(&look::sentence(&says(&entry.event, paths.home())));
            look::row("Request", &plain(request));
            let answer = status.map_or("none".to_owned(), |status| status.to_string());
            look::row("Answer", &answer);
            None
        }
        Event::BroughtHome { kept, .. } => {
            look::done(&look::sentence(&says(&entry.event, paths.home())));
            kept.as_deref().and_then(|id| kept_copy(id, paths))
        }
    };
    look::row("Agent", &format!("{}, {}", agent(entry.host), ago(entry.at, Timestamp::now())));
    if let Some(cwd) = &entry.cwd {
        look::row("Folder", &look::place(cwd, paths.home()));
    }
    match (&entry.event, copy) {
        (Event::Judged { stop: Some(stop), .. }, _) => match (&stop.instead, &stop.instead_note) {
            (Some(instead), Some(note)) => {
                look::next_with("Safer:", &plain(instead), &plain(note));
            }
            (Some(instead), None) => look::next("Safer:", &plain(instead)),
            (None, _) => {}
        },
        (_, Some(id)) => look::next("Put it back:", &format!("rv undo {}", short_id(&id))),
        (_, None) => {}
    }
    Ok(ExitCode::SUCCESS)
}

fn stopped_because(stop: &Stop, what: &str) {
    let part = plain(&stop.excerpt);
    if !part.is_empty() && part != plain(what) {
        look::row("Part", &part);
    }
    if let Some(rule) = &stop.rule {
        look::row("Rule", rule.as_str());
    }
    if stop.yours_to_run {
        look::row("You", "Meant it? Run it yourself, in your terminal");
    } else if stop.rule.is_some() {
        look::row("You", "Nothing to do. Once it runs, nothing brings it back");
    }
}

fn ran_because(rules: &[Matched], unread: &[Unread]) {
    if rules.is_empty() && unread.is_empty() {
        look::row("Why", "Nothing in it is on the list of what rv stops");
    }
    for matched in rules {
        look::row("Rule", &format!("{}, but {}", plain(matched.rule.as_str()), let_go(matched)));
    }
    for unread in unread {
        look::row("Unread", not_read(*unread));
    }
}

/// Why a rule that matched did not stop the command.
const fn let_go(matched: &Matched) -> &'static str {
    match matched.let_go {
        Some(Cut::Minor) => "that is a small thing",
        Some(Cut::PlainPush) => "a push without force only adds",
        Some(Cut::InsideProject) => "it stays inside the project",
        Some(Cut::Temporary) => "only temporary files are touched",
        Some(Cut::HarmlessDisk) => "nothing you would miss changes",
        Some(Cut::ElsewhereInHome) => "no settings and no keys are touched",
        Some(Cut::UnknownTarget) => "rv can't tell which file it writes to",
        Some(Cut::CopiedFirst) => "rv keeps a copy first",
        None => "it was let go",
    }
}

const fn not_read(unread: Unread) -> &'static str {
    match unread {
        Unread::BadSyntax => "The shell text is broken, so rv judged it piece by piece",
        Unread::ProgramName => "A program's name is only known once it runs",
        Unread::Program => "It runs a script, and rv does not look into scripts",
    }
}

/// Says what was kept, and gives the id when it can come back.
fn kept_copy(id: &str, paths: &Paths) -> Option<String> {
    let copy = match Keeper::at(paths.undo()).find(id) {
        Ok(copy) => copy,
        Err(Error::NotFound { .. }) => {
            look::row("Copy", &format!("Gone. Copies stay for {} days", Keeper::MOST_DAYS));
            return None;
        }
        Err(_) => {
            look::row("Copy", "rv can't read it");
            return None;
        }
    };
    look::row("Copy", &super::undo::holds(&copy, paths.home()));
    for sentence in &copy.missing {
        look::row("", &plain(sentence));
    }
    if let Some(at) = copy.put_back {
        look::row("", &format!("Put back {}", ago(at, Timestamp::now())));
        return None;
    }
    copy.brings_back().then_some(copy.id)
}
