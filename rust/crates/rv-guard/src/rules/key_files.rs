//! Files that hold keys: `.env`, `~/.ssh/id_ed25519`, `~/.aws/credentials`.
//!
//! The rows are `SecretPathCatalog.dayOne`'s, and the rule id is
//! `core.secrets:<row id>`. Naming a key file is fine (`ls`, `test -f`,
//! `git rm --cached`), and so is a program that uses a key without showing it
//! (`ssh -i`, `docker --env-file`). Reading, sending, replacing and deleting
//! one stops. Making a new `.env` or adding a line to one runs: it shows
//! nothing and loses nothing.

mod names;
mod own;

use std::path::Path;

use rv_core::paths::COMMAND_NAME;
use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::Run;

use crate::rules::rv_itself::spots::Name;
use crate::rules::rv_itself::touch::{How, touches};
use crate::rules::rv_itself::{inner, words};
use crate::{Around, judge::Found, places};
use names::Kind;

/// A command that reads, copies, sends or overwrites a key file.
#[must_use]
pub fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    let mut found = Vec::new();
    for run in inner::with_inner(run) {
        if asks_the_keyring(&run) {
            found.push(stop(
                "core.secrets:secret-service",
                "reads a key from your keyring",
                &run.line(),
            ));
        }
        for touch in touches(&run, call, around) {
            let name = Name::of_word(&touch.text, &run, call, around);
            let there =
                || places::of_word(&touch.text, &run, call, around).is_some_and(|p| p.exists());
            found.extend(judge(
                &name,
                touch.how,
                touch.deep,
                there,
                &touch.text,
                around,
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

/// A read by the agent's own file tool.
#[must_use]
pub fn on_read(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    file(path, How::Reads, call, around)
}

/// A write by the agent's own file tool.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    file(path, How::Writes, call, around)
}

fn file(path: &Path, how: How, call: &ToolCall, around: &Around) -> Vec<Found> {
    let place = places::of_file(path, call, around);
    let name = Name::of_place(&place);
    let shown = path.display().to_string();
    judge(&name, how, false, || place.exists(), &shown, around, &shown).into_iter().collect()
}

fn judge(
    name: &Name,
    how: How,
    deep: bool,
    there: impl Fn() -> bool,
    shown: &str,
    around: &Around,
    part: &str,
) -> Option<Found> {
    if how == How::Looks {
        return None;
    }
    // Changes in rv's folders are `rv:own-files`.
    if how.opens() && own::is_closed(name, deep, around) {
        return Some(stop(
            "core.secrets:home-rv-config",
            "opens a file where rv keeps keys or logins",
            part,
        ));
    }
    let row = names::find(name)?;
    let file = words::base(shown);
    let harm = match (how, row.kind) {
        (How::Reads | How::Unknown, _) => format!("opens {file}, which holds keys"),
        (How::Removes, _) => format!("takes away {file}, which holds keys"),
        (How::Writes, Kind::Home) => format!("changes {file}, which holds keys"),
        (How::Writes, _) if there() => format!("replaces {file}, which holds keys"),
        (How::Adds, Kind::Home) => format!("changes {file}, which holds keys"),
        _ => return None,
    };
    Some(stop(row.id, &harm, part))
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

fn stop(rule: &'static str, harm: &str, part: &str) -> Found {
    Found {
        hit: Hit {
            rule: RuleId::fixed(rule),
            severity: Severity::High,
            part: part.to_owned(),
            let_go: None,
        },
        harm: harm.to_owned(),
        instead: Some(format!("{COMMAND_NAME} keys")),
        instead_note: Some("shows which keys there are, not what is in them".to_owned()),
        yours_to_run: true,
    }
}
