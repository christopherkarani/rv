//! `rv hear <agent>`: what an agent tells beside its calls, for the log.
//!
//! The guard is `rv hook`. This one can't stop, delay or say anything: it
//! prints nothing and ends well, whatever happens. A line that can't be
//! written is lost.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs::File;
use std::io::Read as _;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::process::ExitCode;

use jiff::Timestamp;
use rv_core::redact::PLACEHOLDER;
use rv_core::{Host, Paths, ToolCall, redact};
use rv_guard::{Around, places};
use rv_hooks::heard::{self, Aside, Heard, Written};
use rv_log::{Came, Entry, Event, Log, MOST_FILES, new_id};

use crate::hook::shown;
use crate::screens::boxed;

/// The most that is read. What a command printed comes along, and can be long.
const MOST_INPUT: u64 = 16 * 1024 * 1024;
/// How much of a message the log keeps, in bytes.
const MOST_WORDS: usize = 4 * 1024;
/// And how much of an answer: what came of the work is what a person reads.
pub(crate) const MOST_ANSWER: usize = 16 * 1024;
/// A larger file is not read to count its lines.
const MOST_COUNTED: u64 = 1024 * 1024;
/// How far back rv looks for the same message, in entries.
const NEAR: usize = 400;

pub(crate) fn listen(host: Option<&OsStr>) -> ExitCode {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let host = host.and_then(OsStr::to_str).and_then(Host::from_word)?;
        let mut input = Vec::new();
        std::io::stdin().lock().take(MOST_INPUT).read_to_end(&mut input).ok()?;
        let told = heard::hear(&input)?;
        let paths = Paths::installed().ok()?;
        let event = match told.heard {
            Heard::Asked(words) => Event::Asked { words: self::words(&words, MOST_WORDS) },
            Heard::Ended { call, command, failed, tests } => {
                let known = || newest_like(host, told.session.as_deref(), &command?, &paths);
                Event::Ended { call: call.or_else(known)?, failed, tests }
            }
            Heard::Waits(words) => Event::Waits { words: self::words(&words, MOST_WORDS) },
            Heard::Answered { words, busy, failed } => {
                Event::Answered { words: self::words(&words, MOST_ANSWER), busy, failed }
            }
        };
        write(host, told.session, told.cwd, event, &paths)
    }));
    ExitCode::SUCCESS
}

fn write(
    host: Host,
    session: Option<String>,
    cwd: Option<PathBuf>,
    event: Event,
    paths: &Paths,
) -> Option<()> {
    let at = Timestamp::now();
    let in_box = boxed::name_of_this(paths);
    let entry = Entry { id: new_id(at), at, host: Some(host), session, cwd, in_box, event };
    Log::at(paths.log()).add(&entry).ok()
}

/// The entry of the newest call that ran this command, for an agent that gives
/// its calls no name.
fn newest_like(host: Host, session: Option<&str>, command: &str, paths: &Paths) -> Option<String> {
    let command = shown(command);
    let near = Log::at(paths.log()).entries().ok()?.take(NEAR).flatten();
    let is_it = |entry: &Entry| {
        entry.host == Some(host)
            && entry.session.as_deref() == session
            && matches!(&entry.event, Event::Judged { kind, what, stopped: false, .. }
                if kind == "shell" && *what == command)
    };
    near.filter(is_it).map(|entry| entry.id).next()
}

/// A person's or an agent's words without keys, and without the end when they
/// are long. Nothing at all when rv can't look through them.
fn words(text: &str, most: usize) -> String {
    let text = text.trim();
    let is_long = text.len() > most;
    let start = text.get(..text.floor_char_boundary(most)).unwrap_or_default();
    // Not in the middle of a word: half a key is one that nothing knows.
    let start = match start.rsplit_once(char::is_whitespace) {
        Some((start, _)) if is_long => start,
        _ if is_long => "",
        _ => start,
    };
    let hidden = catch_unwind(|| hidden(start)).unwrap_or_default();
    if is_long && !hidden.is_empty() { format!("{hidden} …") } else { hidden }
}

fn hidden(text: &str) -> String {
    let mut places: Vec<_> = rv_known::keys(text).into_iter().map(|key| key.place).collect();
    places.sort_by_key(|place| place.start);
    let (mut out, mut from) = (String::with_capacity(text.len()), 0);
    for place in places {
        // A place that is no whole letter is not shown at all.
        if place.start >= from {
            out.push_str(text.get(from..place.start).unwrap_or_default());
            out.push_str(PLACEHOLDER);
        }
        from = from.max(place.end);
    }
    out.push_str(text.get(from..).unwrap_or_default());
    redact::command(&out)
}

/// The files that a call writes, and how many lines come and go. Asked before
/// the call runs, so that what stands in the file is what goes.
pub(crate) fn changes(aside: &Aside, call: &ToolCall, around: &Around) -> Vec<Came> {
    let one = |written: &Written| {
        let mut old = None;
        if written.is_whole {
            let path = places::of_file(&written.path, call, around);
            let is_small = |file: &File| {
                file.metadata().is_ok_and(|it| it.is_file() && it.len() <= MOST_COUNTED)
            };
            let mut text = String::new();
            // Opening a pipe would wait for its other end.
            let file = path.is_file().then(|| File::open(path).ok()).flatten().filter(is_small);
            file.and_then(|mut file| file.read_to_string(&mut text).ok());
            old = Some(text);
        }
        let of = |(gone, come): &(String, String)| lines(old.as_deref().unwrap_or(gone), come);
        let (added, removed) =
            written.edits.iter().map(of).fold((0, 0), |all, one| (all.0 + one.0, all.1 + one.1));
        let path = redact::command(&written.path.display().to_string());
        Came { path, added, removed }
    };
    aside.written.iter().take(MOST_FILES).map(one).collect()
}

/// How many lines are new, and how many are gone. A line that only moved
/// counts as neither.
fn lines(old: &str, new: &str) -> (usize, usize) {
    let mut left: HashMap<&str, usize> = HashMap::new();
    for line in old.lines() {
        *left.entry(line).or_default() += 1;
    }
    let mut added = 0;
    for line in new.lines() {
        match left.get_mut(line) {
            Some(many) if *many > 0 => *many -= 1,
            _ => added += 1,
        }
    }
    (added, left.values().sum())
}

/// Writes down the person's message, for an agent that sends it with every
/// call and has no moment for it. Once for each message.
pub(crate) fn asked(aside: &Aside, call: &ToolCall, paths: &Paths) -> Option<()> {
    let words = words(aside.asked.as_deref()?, MOST_WORDS);
    if words.is_empty() {
        return None;
    }
    let last = Log::at(paths.log()).entries().ok()?.take(NEAR).flatten().find_map(|entry| {
        let is_ours = entry.host == Some(call.host) && entry.session == call.session;
        match entry.event {
            Event::Asked { words } if is_ours => Some(words),
            _ => None,
        }
    });
    if last.as_ref() == Some(&words) {
        return None;
    }
    let event = Event::Asked { words };
    write(call.host, call.session.clone(), call.cwd.clone(), event, paths)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pasted_key_is_not_written_down() {
        let key = ["sk", "live", &"4eC39HqLyjWDarjtT1zdp7dc".repeat(2)].join("_");
        let github = format!("ghp_{}", "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0fG3iJ6");
        for text in [
            format!("use {key} for the checkout"),
            format!("my token is {github}, please push"),
            format!("STRIPE_KEY={key}"),
        ] {
            let said = words(&text, MOST_WORDS);
            assert!(said.contains(PLACEHOLDER), "{said}");
            assert!(!said.contains("4eC39") && !said.contains("aB3dE6"), "{said}");
        }
        let plain = "make the checkout faster on phones, it takes 4 seconds on mine";
        assert_eq!(words(plain, MOST_WORDS), plain);
    }

    #[test]
    fn long_words_are_cut_between_two_of_them() {
        let said = words(&"word ".repeat(5_000), MOST_WORDS);
        assert!(said.len() <= MOST_WORDS + 8 && said.ends_with("word …"), "{}", said.len());
        assert_eq!(words(&"x".repeat(50_000), MOST_WORDS), "");
        let answer = "# Done\n\n- one\n".repeat(1_000);
        assert_eq!(words(&answer, MOST_ANSWER), answer.trim());
    }

    #[test]
    fn lines_that_stay_do_not_count() {
        assert_eq!(lines("a\nb\nc\n", "a\nB\nc\nd\n"), (2, 1));
        assert_eq!(lines("", "a\nb\n"), (2, 0));
        assert_eq!(lines("a\na\n", "a\n"), (0, 1));
    }
}
