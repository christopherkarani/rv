//! The stop card: what happened, what to do instead. One wording for every
//! agent; codecs only wrap it.
//!
//! The recorded cards in `Tests/RVHooksTests/Fixtures/stop-shape` are the
//! acceptance list. `tests/cards.rs` checks the ones that already match.

use rv_core::Stop;

/// The card a person reads in the agent's window.
#[must_use]
pub fn for_person(stop: &Stop) -> String {
    let mut lines = opening(stop);
    lines.push(String::new());
    if let Some(instead) = &stop.instead {
        lines.push(format!("  Safer  {instead}"));
        if let Some(note) = &stop.instead_note {
            lines.push(format!("         {note}"));
        }
    }
    lines.push(if stop.yours_to_run {
        "  You    meant it? run it yourself, in your terminal".to_owned()
    } else {
        "  You    nothing to do".to_owned()
    });
    lines.join("\n")
}

/// The card the model reads. It ends with what to do next, so that it does
/// not try the same thing in other words.
#[must_use]
pub fn for_agent(stop: &Stop, person: Option<&str>) -> String {
    let who = person.unwrap_or("your user");
    let mut lines = opening(stop);
    if let Some(instead) = &stop.instead {
        lines.push(match &stop.instead_note {
            Some(note) => format!("  Safer  {instead}  ({note})"),
            None => format!("  Safer  {instead}"),
        });
    }
    let next = if stop.instead.is_some() {
        format!("Run the safer command, or tell {who} what you needed.")
    } else {
        format!("Tell {who} what you needed.")
    };
    let last = if stop.yours_to_run {
        format!("Only {who} can run the original, in their own terminal.")
    } else {
        format!("Don't ask {who} to run this.")
    };
    lines.push(format!("Don't retry it or reword it. {next} {last}"));
    lines.join("\n")
}

fn opening(stop: &Stop) -> Vec<String> {
    let mut lines = vec![format!("✕ Stopped · {}", stop.reason)];
    if !stop.excerpt.is_empty() {
        lines.push(format!("  {}", stop.excerpt));
    }
    if !stop.yours_to_run && stop.rule.is_some() {
        lines.push("  nothing brings it back".to_owned());
    }
    lines
}
