//! The stop card: what happened, what to do instead. One wording for every
//! agent; codecs only wrap it.
//!
//! The recorded cards in `rv-testkit/fixtures/stop-shape` and
//! `self-protection` are the acceptance list; `tests/cards.rs` checks them.

use std::path::Path;

use rv_core::paths::COMMAND_NAME;
use rv_core::{Deed, Stop};

/// How many names of keys a person reads on a card, and how many an agent.
const NAMES_FOR_A_PERSON: usize = 5;
const NAMES_FOR_AN_AGENT: usize = 100;

/// What kind of stop it is, which decides how the card ends.
enum Shape<'a> {
    /// Something is wrong with rv, not with the command.
    Trouble { fix: &'a str, note: &'a str },
    /// A command that changes rv, typed plainly: the person can run it.
    OnRv { command: &'a str },
    /// The same, hidden in something else.
    OnRvHidden,
    /// Nobody should run it: it deletes a home folder or a disk.
    Nobody,
    /// Everything else.
    Ordinary,
}

fn shape(stop: &Stop) -> Shape<'_> {
    let rule = stop.rule.as_ref().map(rv_core::RuleId::as_str);
    match (&stop.instead, &stop.instead_note) {
        (Some(fix), Some(note)) if rule.is_none() && fix.ends_with(" doctor") => {
            Shape::Trouble { fix, note }
        }
        (Some(_), _) if rule == Some("rv/weakens") => Shape::OnRv { command: &stop.excerpt },
        (None, _) if rule == Some("rv/weakens") => Shape::OnRvHidden,
        _ if !stop.yours_to_run => Shape::Nobody,
        _ => Shape::Ordinary,
    }
}

/// The card a person reads in the agent's window.
#[must_use]
pub fn for_person(stop: &Stop) -> String {
    let mut lines = opening(stop, NAMES_FOR_A_PERSON);
    lines.push(String::new());
    if let (Some(instead), false) = (&stop.instead, matches!(shape(stop), Shape::Trouble { .. })) {
        lines.push(format!("  Safer  {instead}"));
        if let Some(note) = &stop.instead_note {
            lines.push(format!("         {note}"));
        }
    }
    lines.push(format!("  You    {}", next(stop)));
    if !matches!(shape(stop), Shape::Trouble { .. }) {
        lines.push(format!("  Why    {COMMAND_NAME} why"));
    }
    lines.join("\n")
}

/// The one quiet line when a command deletes files that rv kept, and `not`
/// what it could not keep.
#[must_use]
pub fn kept(files: u64, not: Option<&str>) -> String {
    let count = if files == 1 { "1 file".to_owned() } else { format!("{files} files") };
    match not {
        None => format!("rv kept {count} · {COMMAND_NAME} undo"),
        Some(not) if files == 0 => format!("rv could not keep {not} · {COMMAND_NAME} why"),
        Some(not) => format!("rv kept {count}, but not {not} · {COMMAND_NAME} undo"),
    }
}

/// What both read when the agent may not take up changed settings.
#[must_use]
pub fn kept_out(stop: &Stop, file: &Path) -> String {
    let file = file.display();
    let reason = &stop.reason;
    let is_file = stop.rule.as_ref().is_none_or(|rule| rule.as_str() == "rv/hooks-off");
    let (what, then) = if is_file && stop.instead.is_none() {
        (format!("{file} {reason}."), "The next session starts without rv otherwise.")
    } else {
        let what = format!("a command in {file} {reason}:\n  {}", stop.excerpt);
        (what, "The next session runs it without asking rv.")
    };
    format!("✕ rv kept a change out of this session: {what}\nTake it out of the file. {then}")
}

/// The one thing the person may want to do.
#[must_use]
pub fn next(stop: &Stop) -> String {
    match shape(stop) {
        Shape::Trouble { fix, note } => format!("{fix}  {note}"),
        Shape::OnRv { command } => format!("run it yourself:  {command}"),
        Shape::Nobody => "nothing to do".to_owned(),
        Shape::OnRvHidden | Shape::Ordinary => match stop.deed {
            Deed::Run => "meant it? run it yourself, in your terminal".to_owned(),
            Deed::Open => "meant it? open it yourself".to_owned(),
            Deed::Change => "meant it? change it yourself".to_owned(),
        },
    }
}

/// The card the model reads. It ends with what to do next, so that it does
/// not try the same thing in other words.
#[must_use]
pub fn for_agent(stop: &Stop, person: Option<&str>) -> String {
    let who = person.unwrap_or("your user");
    let mut lines = opening(stop, NAMES_FOR_AN_AGENT);
    let shape = shape(stop);
    if let (Some(instead), false) = (&stop.instead, matches!(shape, Shape::Trouble { .. })) {
        lines.push(match &stop.instead_note {
            Some(note) => format!("  Safer  {instead}  ({note})"),
            None => format!("  Safer  {instead}"),
        });
    }
    let again = "Don't retry it or reword it.";
    let theirs = match stop.deed {
        Deed::Run => format!("Only {who} can run it, in their own terminal."),
        Deed::Open => format!("Only {who} can open it."),
        Deed::Change => format!("Only {who} can change it."),
    };
    let is_trouble = matches!(shape, Shape::Trouble { .. });
    lines.push(match shape {
        Shape::Trouble { fix, .. } => format!("Don't retry it yet. Ask {who} to run  {fix}."),
        Shape::OnRv { command } => {
            format!("{again} Only {who} can run it: ask them to run  {command}.")
        }
        Shape::OnRvHidden => format!(
            "{again} Only {who} can run it, in their own terminal. Don't split it into steps either."
        ),
        Shape::Nobody if stop.instead.is_some() => format!(
            "{again} Do the safer thing, or tell {who} what you needed. \
             Don't ask {who} to run this."
        ),
        Shape::Nobody if deletes(stop) => format!(
            "{again} If you meant a folder in the project, name it, like  rm -rf ./build. \
             Don't ask {who} to run this."
        ),
        Shape::Nobody => {
            format!("{again} Tell {who} what you needed. Don't ask {who} to run this.")
        }
        Shape::Ordinary if !stop.names.is_empty() => {
            format!("{again} Go on with the names. If something needs the values, ask {who}. {theirs}")
        }
        Shape::Ordinary => match (&stop.rule, &stop.instead) {
            // The command itself is fine, and rv could not finish reading it.
            (None, Some(_)) => {
                format!(
                    "Don't retry it as it is. Do that instead, or ask {who} to run it, \
                     in their own terminal."
                )
            }
            (Some(_), Some(_)) => format!(
                "{again} Run the safer command, or tell {who} what you needed. \
                 Only {who} can run the original, in their own terminal."
            ),
            (Some(_), None) => format!("{again} Tell {who} what you needed. {theirs}"),
            (None, None) => format!("{again} {theirs}"),
        },
    });
    if !is_trouble {
        lines.push(format!("{COMMAND_NAME} why explains it."));
    }
    lines.join("\n")
}

/// Whether a folder was meant, so that naming one is the way out.
fn deletes(stop: &Stop) -> bool {
    stop.rule.as_ref().is_some_and(|rule| rule.pack() == "places")
}

fn opening(stop: &Stop, most_names: usize) -> Vec<String> {
    let mut lines = vec![format!("✕ rv stopped this · {}", stop.reason)];
    if let Some(sets) = stop.sets(most_names) {
        lines.push(format!("  {sets} rv doesn't show their values."));
    } else if !stop.excerpt.is_empty() {
        lines.push(format!("  {}", stop.excerpt));
    }
    if !stop.yours_to_run && stop.rule.is_some() {
        lines.push("  nothing brings it back".to_owned());
    }
    lines
}
