//! Files that hold keys: `.env`, `~/.ssh/id_ed25519`, `~/.aws/credentials`.
//!
//! The rows are `SecretPathCatalog.dayOne`'s, and the rule id is
//! `secrets/<row id>`. Naming a key file is fine (`ls`, `test -f`,
//! `git rm --cached`), and so is a program that uses a key without showing it
//! (`ssh -i`, `docker --env-file`). Reading, sending, replacing and deleting
//! one stops. Making a new `.env` or adding a line to one runs: it shows
//! nothing and loses nothing. So does reading a public key, which is there to
//! be given away, and adding a server to `known_hosts`.

mod dotenv;
mod left_out;
mod names;
mod own;
mod passed_on;

use std::path::{Path, PathBuf};

use rv_core::paths::COMMAND_NAME;
use rv_core::{CallKind, Stop, ToolCall};
use rv_shell::Run;

use crate::rules::Goes;
use crate::rules::folders::is_in_a_cache;
use crate::rules::rv_itself::spots::Name;
use crate::rules::rv_itself::touch::{How, Look, Touch, look};
use crate::rules::rv_itself::words;
use crate::{Around, places, rules};
use names::Kind;
use own::Shows;

/// A command that reads, copies, sends or overwrites a key file.
#[must_use]
pub(crate) fn on_run(
    seen: &[Look],
    made_up: &[PathBuf],
    call: &ToolCall,
    around: &Around,
) -> Vec<Stop> {
    let mut found = Vec::new();
    for Look { run, touches } in seen {
        if asks_the_keyring(run) {
            let harm = "reads a key from your keyring";
            found.push(with_list(rules::stop("secrets/secret-service", harm, &run.line())));
        }
        // A copy of a folder takes the logins in it along: `cp -r ~/.pi/agent`.
        // A search of one only shows the lines it asks for.
        let copies = matches!(run.program(), "cp" | "ditto" | "rsync" | "scp" | "tar" | "zip");
        let left_out = if copies { left_out::by(run) } else { Vec::new() };
        for touch in touches {
            let place = || places::of_word(&touch.text, run, call, around);
            // `rm -rf ~/.cache/x/.[!.]*` means whatever is there. The whole
            // folder may go too.
            let is_swept = touch.how == How::Removes
                && words::has_glob(&touch.text)
                && place().is_some_and(|place| {
                    is_in_a_cache(&place, &around.home) && places::real(&place) == place
                });
            if is_swept || place().is_some_and(|place| made_up.contains(&place)) {
                continue;
            }
            let takes_all = copies && touch.deep && touch.how.opens();
            let takes = if takes_all { Takes::AllBut(&left_out) } else { Takes::Named };
            // The list of computers may be read, and not given to one of them.
            let is_sent = matches!(run.program(), "scp" | "sftp" | "rsync" | "curl" | "tar")
                && touch.text.ends_with(".ssh/config");
            found.extend(judge(
                &touch.name,
                if is_sent { How::Unknown } else { touch.how },
                Depth { deep: touch.deep, takes },
                place,
                &touch.text,
                &run.line(),
            ));
        }
        if !found.is_empty() {
            break;
        }
    }
    found.truncate(1);
    found
}

/// `cat $(ls .env)`: a command that opens a `.env` file whose name another one
/// gave it.
#[must_use]
pub(crate) fn on_passed_name(
    at: usize,
    runs: &[Run],
    goes: Goes,
    made_up: &[PathBuf],
    call: &ToolCall,
    around: &Around,
) -> Vec<Stop> {
    let CallKind::Shell(text) = &call.kind else { return Vec::new() };
    let Some((run, names)) = passed_on::to(at, runs, text) else { return Vec::new() };
    let mut seen = look(&run, goes, call, around);
    for Look { touches, .. } in &mut seen {
        // `curl -d @.env` opens a part of its word.
        let is_passed = |touch: &Touch| names.iter().any(|name| name.ends_with(&touch.text));
        touches.retain(|touch| touch.how.opens() && is_passed(touch));
    }
    let mut stops = on_run(&seen, made_up, call, around);
    // The keyring and the like are judged with the command itself.
    stops.retain(|stop| {
        stop.rule.as_ref().is_some_and(|rule| rule.as_str().starts_with("secrets/env"))
    });
    stops
}

/// A read by the agent's own file tool.
#[must_use]
pub fn on_read(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    file(path, How::Reads, call, around)
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    file(path, How::Writes, call, around)
}

fn file(path: &Path, how: How, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let place = places::of_file(path, call, around);
    let name = Name::of_place(&place, around);
    let shown = path.display().to_string();
    let depth = Depth { deep: false, takes: Takes::Named };
    judge(&name, how, depth, || Some(place.clone()), &shown, &shown).into_iter().collect()
}

/// How much below a name a command opens.
#[derive(Clone, Copy)]
struct Depth<'a> {
    /// Everything below it, for rv's own folders.
    deep: bool,
    takes: Takes<'a>,
}

/// What a command keeps of a folder.
#[derive(Clone, Copy)]
enum Takes<'a> {
    /// Only what it names.
    Named,
    /// Everything below it, as a copy or an archive, but not what these
    /// patterns leave out.
    AllBut(&'a [&'a str]),
}

fn judge(
    name: &Name,
    how: How,
    Depth { deep, takes }: Depth<'_>,
    place: impl Fn() -> Option<PathBuf>,
    shown: &str,
    part: &str,
) -> Option<Stop> {
    if how == How::Looks {
        return None;
    }
    // Changes in rv's folders are `rv/own-files`.
    match how.opens().then(|| own::shows(name, deep)).flatten() {
        Some(Shows::Keys) => {
            let harm = "opens a file where rv keeps keys or logins";
            return Some(with_list(rules::stop("secrets/home-rv-config", harm, part)));
        }
        Some(Shows::Words) => {
            let harm = "opens rv's log, which holds what you asked your agents";
            let note = "shows what ran and what stopped, without your messages";
            return Some(Stop {
                instead: Some(format!("{COMMAND_NAME} log")),
                instead_note: Some(note.to_owned()),
                ..rules::stop("rv/log", harm, part)
            });
        }
        None => {}
    }
    let row = names::find(name, takes).filter(|row| !row.is_to_share(name, how))?;
    let file = words::base(shown);
    // Neither shows a key, and undo keeps the file that is fetched again.
    if matches!(how, How::Loads | How::Fetches) && row.is_dotenv() {
        return None;
    }
    if how == How::Names && row.is_dotenv() && place().is_some_and(|at| dotenv::is_plain(&at)) {
        return None;
    }
    if how.opens() && row.is_dotenv() {
        let names = place().map(|place| dotenv::names(&place)).unwrap_or_default();
        return Some(Stop { names, ..rules::stop(row.id, &format!("{file} holds keys"), part) });
    }
    let harm = match (how, row.kind) {
        (How::Names | How::Loads | How::Reads | How::Unknown, _) => {
            format!("opens {file}, which holds keys")
        }
        (How::Removes, _) => format!("takes away {file}, which holds keys"),
        (How::Writes | How::Fetches, Kind::Home) => format!("changes {file}, which holds keys"),
        (How::Writes | How::Fetches, _) if place().is_some_and(|place| place.exists()) => {
            format!("replaces {file}, which holds keys")
        }
        (How::Adds, Kind::Home) => format!("changes {file}, which holds keys"),
        _ => return None,
    };
    Some(rules::stop(row.id, &harm, part))
}

/// `secret-tool lookup …`, and on a Mac `security find-generic-password -w`:
/// the key is not in a file, but it is printed all the same.
fn asks_the_keyring(run: &Run) -> bool {
    let has = |wanted: &str| run.args().iter().any(|w| w.text == wanted);
    let shows = run.args().iter().any(|w| {
        w.text.starts_with('-') && !w.text.starts_with("--") && w.text.contains(['w', 'g'])
    });
    match run.program() {
        "secret-tool" => has("lookup") || has("search") || has("clear") || has("store"),
        "security" => {
            has("dump-keychain")
                || (has("find-generic-password") || has("find-internet-password")) && shows
        }
        _ => run.args().iter().any(|w| w.text.contains("org.freedesktop.secrets")),
    }
}

/// The keys that rv keeps are in its list, and so are their names.
fn with_list(stop: Stop) -> Stop {
    Stop {
        instead: Some(format!("{COMMAND_NAME} keys")),
        instead_note: Some("shows which keys there are, not what is in them".to_owned()),
        ..stop
    }
}
