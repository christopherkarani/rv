//! The checks, in order.

use rv_core::{COMMAND_BYTE_CAP, CallKind, Judgement, Stop, ToolCall, Verdict};
use rv_packs::{CHOICES, Choices};
use rv_shell::{Limits, Reading, Unread};

use crate::{Around, rules};

/// The answer for one call.
///
/// Runs unless a rule matches, or the command is too long or too tangled to
/// finish reading. This function does not time itself; the hook calls
/// [`crate::judge_in_time`].
pub fn judge(call: &ToolCall, around: &Around) -> Judgement {
    judge_by(call, around, CHOICES)
}

/// [`judge`], as if the owner had chosen this.
pub fn judge_by(call: &ToolCall, around: &Around, choices: Choices) -> Judgement {
    let stops = match &call.kind {
        CallKind::Shell(text) => return shell(text, call, around, choices),
        CallKind::Read(path) => rules::on_read(path, call, around),
        CallKind::Write(paths) => {
            paths.iter().flat_map(|path| rules::on_write(path, None, call, around)).collect()
        }
        CallKind::WriteText { paths, text } => {
            paths.iter().flat_map(|path| rules::on_write(path, Some(text), call, around)).collect()
        }
        CallKind::Other(_) => Vec::new(),
    };
    settle(stops, Vec::new())
}

/// What the guard sees in a command.
pub fn read(text: &str) -> Reading {
    rv_shell::read(text, &Limits { known: rv_packs::knows, ..Limits::default() })
}

fn shell(text: &str, call: &ToolCall, around: &Around, choices: Choices) -> Judgement {
    // 1. Length.
    if text.len() > COMMAND_BYTE_CAP {
        return unfinished("is too long for rv to read", "write it to a file and run the file");
    }
    // 2. Reading. Text that does not parse is still read piece by piece.
    let reading = read(text);
    if reading.gave_up {
        return unfinished("is too tangled for rv to read", "split it into smaller commands");
    }
    // 3. Each command on its own, and 4. how they hang together.
    let mut stops = Vec::new();
    for at in 0..reading.runs.len() {
        stops.extend(rules::on_run(at, &reading.runs, call, around, choices));
    }
    stops.extend(rules::on_reading(&reading, text));
    settle(stops, reading.unread)
}

/// Turns the matches into an answer. A command that nobody should run is
/// shown first, and otherwise the first match.
fn settle(stops: Vec<Stop>, unread: Vec<Unread>) -> Judgement {
    let rules = stops.iter().filter_map(|stop| stop.rule.clone()).collect();
    let worst = stops.iter().position(|stop| !stop.yours_to_run).unwrap_or(0);
    let shown = stops.into_iter().nth(worst);
    let verdict = shown.map_or(Verdict::Run, |stop| Verdict::Stop(Box::new(stop)));
    Judgement { verdict, rules, unread }
}

/// The stop for a command the guard could not finish. Running it instead
/// would let a command be padded or knotted until rv gives up.
pub(crate) fn unfinished(reason: &str, instead: &str) -> Judgement {
    let stop = Stop {
        rule: None,
        reason: reason.to_owned(),
        instead: Some(instead.to_owned()),
        instead_note: None,
        yours_to_run: true,
        excerpt: String::new(),
    };
    Judgement { verdict: Verdict::Stop(Box::new(stop)), rules: Vec::new(), unread: Vec::new() }
}
